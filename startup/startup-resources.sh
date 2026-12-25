#!/bin/bash
# Sourced by the entrypoint and the manual font generator.
OVERLAY_RESOURCES_LIB="${OVERLAY_STARTUP_ROOT:-}/usr/local/lib/onlyoffice/startup"
OVERLAY_RESOURCES_DS="${OVERLAY_STARTUP_ROOT:-}/var/www/onlyoffice/documentserver"
OVERLAY_RESOURCES_READY="${OVERLAY_STARTUP_ROOT:-}/run/overlay-startup/resources.json"

# Descriptor 9 belongs to this preparation; do not pass it to service processes.
overlay_resources_lock() {
  mkdir -p -- "${OVERLAY_RESOURCES_READY%/*}" || return $?
  exec 9>"${OVERLAY_RESOURCES_READY%/*}/prepare.lock" || return $?
  if ! flock -n 9; then
    echo 'startup resources: preparation already in progress' >&2
    exec 9>&-
    return 1
  fi
  trap 'overlay_resources_unlock' EXIT
}

overlay_resources_unlock() {
  # Workers retain their inherited lock if the calling shell exits early.
  exec 9>&-
  trap - EXIT
}

overlay_resources_ready() {
  python3 - "$OVERLAY_RESOURCES_READY" "$1" "$OVERLAY_RESOURCES_PATH" "$OVERLAY_RESOURCES_REASON" <<'PY'
import json
import os
from pathlib import Path
import sys
import tempfile

path = Path(sys.argv[1])
temporary = None
try:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
    path.parent.chmod(0o755)
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, prefix='.resources-', delete=False) as output:
        temporary = Path(output.name)
        json.dump(dict(zip(('state', 'path', 'reason'), sys.argv[2:])), output)
        output.write('\n')
        output.flush()
        os.fchmod(output.fileno(), 0o644)
    os.replace(temporary, path)
finally:
    if temporary is not None:
        temporary.unlink(missing_ok=True)
PY
}

overlay_resources_remove_set() {
  rm -f -- "$OVERLAY_RESOURCES_LIB/image-set/intact" || return $?
  python3 - "${OVERLAY_STARTUP_ROOT:-/}" "$OVERLAY_RESOURCES_LIB/image-set/manifest.tsv" <<'PY'
from pathlib import Path, PurePosixPath
import shutil
import sys

root = Path(sys.argv[1])
base = 'var/www/onlyoffice/documentserver/'
roots = tuple(base + name + '/' for name in (
    'fonts', 'sdkjs', 'web-apps', 'sdkjs-plugins', 'dictionaries', 'server/FileConverter/bin'))

def safe_path(name):
    relative = PurePosixPath(name)
    if relative.is_absolute() or '..' in relative.parts or str(relative) != name:
        raise ValueError('invalid resource path: '+name)
    path = root / name
    for parent in path.parents:
        if parent == root:
            break
        if parent.is_symlink():
            raise ValueError('symbolic link in resource path: '+name)
    return path

paths = []
for line in Path(sys.argv[2]).read_text().splitlines():
    fields = line.split('\t')
    if len(fields) != 2 or fields[0] != 'new' or not fields[1].startswith(roots):
        raise ValueError('invalid resource manifest row')
    paths.append(safe_path(fields[1]))
fonts = safe_path(base+'fonts')
if fonts.is_symlink():
    raise ValueError('fonts directory is a symbolic link')
for path in paths:
    path.unlink(missing_ok=True)
if fonts.exists():
    for path in fonts.iterdir():
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            path.unlink(missing_ok=True)
PY
}

overlay_resources_select() {
  local selection
  OVERLAY_RESOURCES_PATH=upstream
  if [ "${GENERATE_FONTS:-true}" != true ]; then
    OVERLAY_RESOURCES_PATH=error
  fi
  OVERLAY_RESOURCES_REASON='selection failed'
  if selection=$(python3 "$OVERLAY_RESOURCES_LIB/resources.py" select --root "${OVERLAY_STARTUP_ROOT:-/}"); then
    if [[ "$selection" == *$'\t'* && "$selection" != *$'\n'* ]]; then
      local path=${selection%%$'\t'*} reason=${selection#*$'\t'}
      if [[ "$path" = fast || "$path" = upstream || "$path" = error ]] &&
         [[ -n "$reason" && "$reason" != *$'\t'* && "$reason" != *$'\r'* ]]; then
        OVERLAY_RESOURCES_PATH=$path
        OVERLAY_RESOURCES_REASON=$reason
      fi
    fi
  fi
  export OVERLAY_RESOURCES_PATH OVERLAY_RESOURCES_REASON
  echo "startup resources: $OVERLAY_RESOURCES_PATH: $OVERLAY_RESOURCES_REASON"
  overlay_resources_ready pending || return $?
  if [ "$OVERLAY_RESOURCES_PATH" = upstream ] && [ "${GENERATE_FONTS:-true}" = true ]; then
    overlay_resources_remove_set || return $?
  fi
  [ "$OVERLAY_RESOURCES_PATH" != error ]
}

overlay_resources_check_outputs() {
  python3 - "$OVERLAY_RESOURCES_DS" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
required = [
    'sdkjs/common/AllFonts.js', 'server/FileConverter/bin/AllFonts.js',
    'server/FileConverter/bin/font_selection.bin', 'sdkjs/slide/themes/themes.js',
    *['sdkjs/'+editor+'/sdk-all.cache' for editor in ('word', 'cell', 'slide', 'pdf', 'visio')],
]
for name in required:
    path = root / name
    if not path.is_file() or path.stat().st_size == 0:
        raise ValueError('missing or empty generated resource: '+name)
for name, pattern in [('fonts', '*'), ('sdkjs/common/Images', '*'), ('sdkjs/slide/themes', '*/*.png')]:
    if not any(path.is_file() and path.stat().st_size > 0 and path.suffix not in ('.gz', '.br')
               and (name != 'fonts' or '.' not in path.name)
               for path in (root/name).glob(pattern)):
        raise ValueError('missing generated resource group: '+name)
PY
}

overlay_resources_fast_prepare() {
  overlay_resources_check_outputs || return $?
  gzip -kf9 "$OVERLAY_RESOURCES_DS/web-apps/apps/api/documents/api.js" || return $?
  overlay_resources_ready final
}
