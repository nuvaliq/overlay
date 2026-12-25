#!/usr/bin/env python3
"""Patch only the audited upstream scripts, before any service is started."""

import argparse
import hashlib
import os
from pathlib import Path
import stat
import sys
import tempfile


LIB = Path('usr/local/lib/onlyoffice/startup')
RUN = Path('app/ds/run-document-server.sh')
GEN = Path('usr/bin/documentserver-generate-allfonts.sh')
GZIP = Path('usr/bin/documentserver-static-gzip.sh')
EXPECTED = {
    RUN: 'af598412e94e54832769cd388a91b4149c7b30f9b352774c3eb8cfd2aea6e8c3',
    GEN: '4017d64d33d568c4cdb1bbbf40f9093305cdfd17a80a46c35d7241a53936215d',
    GZIP: '02542a745c134c6577f70fd75f845ecd9517ec7292016778cd510a04f9fa1df1',
}


def replace_once(text, before, after):
    if text.count(before) != 1:
        raise ValueError('expected exactly one upstream block: ' + before.splitlines()[0])
    return text.replace(before, after, 1)


def read_regular(path):
    for parent in (path, *path.parents):
        if parent.is_symlink():
            raise ValueError('symbolic link in patch path: ' + str(parent))
    if not stat.S_ISREG(path.stat().st_mode):
        raise ValueError('patch input is not a regular file: ' + str(path))
    return path.read_bytes()


def patch_upstream(root):
    root = Path(root).absolute()
    originals = {}
    original_modes = {}
    for relative, digest in EXPECTED.items():
        content = read_regular(root / relative)
        if hashlib.sha256(content).hexdigest() != digest:
            raise ValueError('unsupported upstream script: ' + str(relative))
        originals[relative] = content
        original_modes[relative] = stat.S_IMODE((root / relative).stat().st_mode)
    results = {
        RUN: patch_run(originals[RUN].decode()).encode(),
        GEN: patch_generator(originals[GEN].decode()).encode(),
        GZIP: patch_gzip(originals[GZIP].decode()).encode(),
    }
    # Validate everything, then stage every output on its destination filesystem.
    staged = {}
    backups = {}
    replaced = []
    temporary_paths = []

    def stage(relative, content, mode):
        fd, name = tempfile.mkstemp(prefix='.startup-patch-', dir=(root / relative).parent)
        temporary_paths.append(Path(name))
        with os.fdopen(fd, 'wb') as stream:
            stream.write(content)
            os.fchmod(stream.fileno(), mode)
            os.fsync(stream.fileno())
        return Path(name)

    try:
        for relative, content in results.items():
            staged[relative] = stage(relative, content, 0o755)
            if relative in originals:
                backups[relative] = stage(relative, originals[relative], original_modes[relative])
        try:
            for relative, temporary in staged.items():
                os.replace(temporary, root / relative)
                replaced.append(relative)
        except OSError:
            for relative in reversed(replaced):
                target = root / relative
                if relative in originals:
                    os.replace(backups[relative], target)
                else:
                    target.unlink()
            raise
    finally:
        for temporary in temporary_paths:
            if temporary.exists():
                temporary.unlink()


RUN_TAIL = r"""# Fix to resolve the `unknown "cache_tag" variable` error
start_process documentserver-flush-cache.sh -r false

# nginx used as a proxy, and as data container status service.
# it run in all cases.
service nginx start

if [ "${LETS_ENCRYPT_DOMAIN}" != "" -a "${LETS_ENCRYPT_MAIL}" != "" ]; then
  if [ ! -f "${SSL_CERTIFICATE_PATH}" -a ! -f "${SSL_KEY_PATH}" ]; then
    start_process documentserver-letsencrypt.sh ${LETS_ENCRYPT_MAIL} ${LETS_ENCRYPT_DOMAIN}
  fi
fi

# Regenerate the fonts list and the fonts thumbnails
if [ "${GENERATE_FONTS}" == "true" ]; then
  start_process documentserver-generate-allfonts.sh ${ONLYOFFICE_DATA_CONTAINER}
fi

start_process documentserver-static-gzip.sh ${ONLYOFFICE_DATA_CONTAINER}
"""


GZIP_COMMANDS = r"""cd ${DIR}
# Make gziped scripts
find ./sdkjs ./web-apps ./sdkjs-plugins ./dictionaries -type f \( -name *.js -o -name *.json -o -name *.htm -o -name *.html -o -name *.css -o -name *.bin -o -name *.wasm -o -name *.dic -o -name *.aff -o -name *.svg \) -exec gzip -kf9 {} \;

# Make gziped fonts
find ./fonts -type f ! -name "*.*" -exec gzip -kf9 {} \;

"""

GENERATION_BLOCK = '''# Regenerate the fonts list and the fonts thumbnails
if [ "${GENERATE_FONTS}" == "true" ]; then
  start_process documentserver-generate-allfonts.sh ${ONLYOFFICE_DATA_CONTAINER}
fi

'''


def patch_run(text):
    text = replace_once(text, '''start_process() {
  "$@" &
  CHILD=$!; wait "$CHILD"; CHILD="";
}''', '''start_process() {
  local rc=0
  "$@" &
  CHILD=$!
  wait "$CHILD" || rc=$?
  CHILD=""
  return "$rc"
}''')
    fast = replace_once(RUN_TAIL, GENERATION_BLOCK, '')
    fast = replace_once(fast, 'start_process documentserver-static-gzip.sh ${ONLYOFFICE_DATA_CONTAINER}\n', '')
    fast = replace_once(fast, 'start_process documentserver-flush-cache.sh -r false\n',
                        'start_process documentserver-flush-cache.sh -r false || exit $?\n'
                        'overlay_resources_fast_prepare || exit $?\n')
    fast = replace_once(fast, 'service nginx start\n',
        'service nginx start || { rc=$?; overlay_resources_ready pending; exit "$rc"; }\n')
    upstream = RUN_TAIL
    for command in [
        'start_process documentserver-flush-cache.sh -r false',
        'service nginx start',
        'start_process documentserver-static-gzip.sh ${ONLYOFFICE_DATA_CONTAINER}',
    ]:
        upstream = replace_once(upstream, command+'\n', command+' || exit $?\n')
    upstream = replace_once(upstream,
        'start_process documentserver-generate-allfonts.sh ${ONLYOFFICE_DATA_CONTAINER}\n',
        'OVERLAY_STARTUP_CALL=1 start_process documentserver-generate-allfonts.sh ${ONLYOFFICE_DATA_CONTAINER} || exit $?\n')
    upstream += 'overlay_resources_check_outputs || exit $?\noverlay_resources_ready final || exit $?\n'
    # nginx must not inherit the preparation lock when it daemonizes.
    fast = replace_once(fast, 'service nginx start', 'service nginx start 9>&-')
    upstream = replace_once(upstream, 'service nginx start', 'service nginx start 9>&-')
    return replace_once(text, RUN_TAIL,
        '. "${OVERLAY_STARTUP_ROOT:-}/usr/local/lib/onlyoffice/startup/startup-resources.sh" || exit $?\n'
        'overlay_resources_lock || exit $?\n'
        'overlay_resources_select || exit $?\n'
        'if [ "$OVERLAY_RESOURCES_PATH" = fast ]; then\n'+fast+'else\n'+upstream+'fi\noverlay_resources_unlock || exit $?\n')


def patch_generator(text):
    # Each command must report failure even when the caller uses a conditional.
    for ending in [
        '  --use-system-user-fonts="false"',
        '  --output="$DIR/sdkjs/common/Images"\n\n',
        *['  --postfix="'+platform+'"\\\n  --params="280,224"' for platform in ('ios', 'android')],
        '"$DIR/server/FileConverter/bin/x2t" -create-js-cache',
        '  chown -R ds:ds "$DIR/sdkjs"',
        '  chown -R ds:ds "$DIR/server/FileConverter/bin"',
        '  chown -R ds:ds "$DIR/fonts"',
        '  $DIR/sdkjs/slide/themes/themes.js.gz',
        '    systemctl restart ds-docservice',
        '    systemctl restart ds-converter',
        '    supervisorctl restart ds:docservice',
        '    supervisorctl restart ds:converter',
        '  documentserver-flush-cache.sh',
    ]:
        checked = ending.rstrip('\n')
        if checked.lstrip().startswith(('systemctl ', 'supervisorctl ')):
            checked += ' 9>&-'
        checked += ' || exit $?'
        if ending.endswith('\n\n'):
            checked += '\n\n'
        text = replace_once(text, ending, checked)
    return text


GZIP_CHECKED = r'''cd "$DIR" || exit $?
# Collect names first: find -exec does not propagate a gzip failure.
list=$(mktemp) || exit $?
trap 'rm -f -- "$list"' EXIT
find ./sdkjs ./web-apps ./dictionaries -type f \
  \( -name '*.js' -o -name '*.json' -o -name '*.htm' -o -name '*.html' \
     -o -name '*.css' -o -name '*.bin' -o -name '*.wasm' -o -name '*.dic' \
     -o -name '*.aff' -o -name '*.svg' \) -print0 > "$list" || exit $?
find ./fonts -type f ! -name '*.*' -print0 >> "$list" || exit $?
find ./sdkjs-plugins -type f \
  \( -name '*.js' -o -name '*.json' -o -name '*.htm' -o -name '*.html' \
     -o -name '*.css' -o -name '*.bin' -o -name '*.wasm' -o -name '*.dic' \
     -o -name '*.aff' -o -name '*.svg' \) -print0 >> "$list" || {
  rc=$?
  echo "startup resources: warning: plugin listing failed ($rc)" >&2
}
while IFS= read -r -d '' file; do
  gzip -kf9 -- "$file" || {
    rc=$?
    # Plugin compression is optional; regenerated resources must stay strict.
    case "$file" in
      ./sdkjs-plugins/*) echo "startup resources: warning: plugin gzip failed ($rc): $file" >&2 ;;
      *) exit "$rc" ;;
    esac
  }
done < "$list"

'''


def patch_gzip(text):
    text = replace_once(text, GZIP_COMMANDS, GZIP_CHECKED)
    text = replace_once(text,
        '  -i ${NGINX_ONLYOFFICE_PATH}/includes/ds-docservice.conf\n',
        '  -i ${NGINX_ONLYOFFICE_PATH}/includes/ds-docservice.conf || exit $?\n')
    return replace_once(text,
        '[ $(pgrep -x ""systemd"" | wc -l) -gt 0 ] && systemctl reload nginx || service nginx reload',
        '''if pgrep -x systemd >/dev/null; then
  systemctl reload nginx 9>&- || exit $?
else
  service nginx reload 9>&- || exit $?
fi''')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path('/'))
    args = parser.parse_args()
    try:
        patch_upstream(args.root)
    except (OSError, ValueError) as error:
        print('upstream patch refused: '+str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
