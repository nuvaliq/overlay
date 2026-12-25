#!/bin/bash
# Build the image set without starting services or accessing the network.
set -euo pipefail
export LC_ALL=C
umask 022

lib=/usr/local/lib/onlyoffice/startup
ds=/var/www/onlyoffice/documentserver
custom=/var/www/onlyoffice/Data/custom-fonts
image_set=$lib/image-set
export PYTHONDONTWRITEBYTECODE=1

python3 "$lib/patch-upstream.py"
python3 "$lib/resources.py" snapshot --out /tmp/before.tsv
cd "$lib"
python3 - <<'PY'
import json
import os
from pathlib import Path
from resources import SNAPSHOT_ROOTS

directories = []
for name in SNAPSHOT_ROOTS:
    for directory, _, _ in os.walk('/' + name, followlinks=False):
        directories.append(directory)
Path('/tmp/directories.json').write_text(json.dumps(directories))
PY

created_custom=0
if [ ! -e "$custom" ]; then
  mkdir "$custom"
  created_custom=1
fi
# Only remove the empty directory made here, including on a failed generator.
trap 'if [ "$created_custom" = 1 ]; then rmdir -- "$custom"; fi' EXIT
# The patched upstream script checks each generator command. -e also protects
# the shell glue; true true skips service restarts, flush and recursive chown.
/bin/sh -e /usr/bin/documentserver-generate-allfonts.sh true true
if [ "$created_custom" = 1 ]; then
  rmdir -- "$custom"
  created_custom=0
fi

. "$lib/startup-resources.sh"
overlay_resources_check_outputs

# Reject changed or removed originals before touching any compressed copy. This
# also proves that the brotli files from the earlier layer still match their inputs.
python3 "$lib/resources.py" manifest --before /tmp/before.tsv --out /tmp/generated.tsv
python3 - <<'PY'
from collections import Counter
import json
from pathlib import Path
import re
import stat

root = Path('/var/www/onlyoffice/documentserver')
# The pinned generator's output groups. Minor font-package differences may
# change counts, but a missing group or a large drift requires auditing the set.
expected = {
    'fonts': 218, 'web-font-list': 1, 'converter-font-list': 1,
    'font-selection': 1, 'font-log': 1, 'previews': 31,
    'theme-bin': 36, 'theme-png': 533, 'theme-jpg': 37, 'theme-svg': 5,
    'theme-list': 1, 'theme-temporary': 13, 'js-cache': 5,
}
single = {
    'sdkjs/common/AllFonts.js': 'web-font-list',
    'server/FileConverter/bin/AllFonts.js': 'converter-font-list',
    'server/FileConverter/bin/font_selection.bin': 'font-selection',
    'server/FileConverter/bin/fonts.log': 'font-log',
    'sdkjs/slide/themes/themes.js': 'theme-list',
}
counts = Counter()
with Path('/tmp/generated.tsv').open(newline='\n') as stream:
    for line in stream:
        kind, name = line.removesuffix('\n').split('\t')
        path = Path('/') / name
        relative = path.relative_to(root).as_posix()
        group = single.get(relative)
        if relative.startswith('fonts/'):
            group = 'fonts'
        elif relative.startswith('sdkjs/common/Images/'):
            group = 'previews'
        elif relative.startswith('sdkjs/slide/themes/') and group is None:
            group = 'theme-temporary' if path.name.startswith('Image__') else 'theme-' + path.suffix[1:]
        elif re.fullmatch(r'sdkjs/(cell|pdf|slide|visio|word)/sdk-all\.cache', relative):
            group = 'js-cache'
        if kind != 'new' or group not in expected:
            raise ValueError('unexpected generated resource: ' + relative)
        info = path.stat()
        mode = 0o600 if group == 'theme-temporary' else 0o644
        if info.st_size == 0 or stat.S_IMODE(info.st_mode) != mode:
            raise ValueError('empty generated resource or unexpected mode: ' + relative)
        counts[group] += 1
for group, count in expected.items():
    if abs(counts[group] - count) * 10 > count:
        raise ValueError('generated resource count changed: ' + group + ': ' + str(counts[group]))
print('startup resources: generated groups:', json.dumps(dict(sorted(counts.items()))))

web = (root / 'sdkjs/common/AllFonts.js').read_text()
match = re.search(r'window\["__fonts_files"\]\s*=\s*(\[.*?\]);', web, re.S)
if match is None:
    raise ValueError('missing generated font file list')
names = json.loads(match.group(1))
if not names or len(names) != len(set(names)):
    raise ValueError('empty or duplicate generated font file list')
actual = {p.name for p in (root / 'fonts').iterdir() if p.is_file() and '.' not in p.name}
if set(names) != actual:
    raise ValueError('AllFonts.js does not match generated font files')
for name in names:
    if Path(name).name != name or not (root / 'fonts' / name).stat().st_size:
        raise ValueError('invalid or empty generated font: ' + name)
print('startup resources: generated fonts:', len(names))
PY

cd "$ds"
find sdkjs web-apps dictionaries -type f \
  \( -name '*.js' -o -name '*.json' -o -name '*.htm' -o -name '*.html' \
     -o -name '*.css' -o -name '*.bin' -o -name '*.wasm' -o -name '*.dic' \
     -o -name '*.aff' -o -name '*.svg' \) \
  ! -path web-apps/apps/api/documents/api.js -print0 > /tmp/compress.list
find fonts -type f ! -name '*.*' -print0 >> /tmp/compress.list
xargs -0 -r -P "$(nproc)" -n 64 gzip -kf9 -- < /tmp/compress.list

# Keep existing brotli only after the unchanged-input check above. The cache
# binaries and the rendered API are excluded just as in the earlier layer.
while IFS= read -r -d '' file; do
  if [ "${file##*/}" != sdk-all.bin ] && [ ! -e "$file.br" ]; then
    printf '%s\0' "$file"
  fi
done < /tmp/compress.list > /tmp/brotli-new.list
xargs -0 -r -P "$(nproc)" -n 64 brotli -q 11 -- < /tmp/brotli-new.list

# Compare streams rather than loading large SDK bundles into memory. A failed
# decompressor or cmp must fail the build, including within xargs workers.
xargs -0 -r -P "$(nproc)" -n 64 bash -c '
  set -euo pipefail
  for file do
    gzip -dc -- "$file.gz" | cmp - "$file"
    if [ "${file##*/}" != sdk-all.bin ]; then
      brotli -dc -- "$file.br" | cmp - "$file"
    fi
  done
' _ < /tmp/compress.list
test -z "$(find sdkjs-plugins \( -name '*.gz' -o -name '*.br' \) -print -quit)"

python3 "$lib/resources.py" manifest --before /tmp/before.tsv --out "$image_set/manifest.tsv"
cd "$lib"
python3 - <<'PY'
import grp
import json
import os
from pathlib import Path
import pwd
from resources import SNAPSHOT_ROOTS

uid, gid = pwd.getpwnam('ds').pw_uid, grp.getgrnam('ds').gr_gid
with Path('image-set/manifest.tsv').open(newline='\n') as stream:
    for line in stream:
        kind, name = line.removesuffix('\n').split('\t')
        if kind != 'new':
            raise ValueError('unexpected manifest entry: ' + kind)
        os.chown('/' + name, uid, gid, follow_symlinks=False)
        info = os.stat('/' + name, follow_symlinks=False)
        if (info.st_uid, info.st_gid) != (uid, gid):
            raise ValueError('unexpected resource owner: ' + name)
# Preserve the modes set by the generators, including private theme images.
# Only newly created directories need ownership changes; existing trees stay
# untouched so a chown does not copy their contents into this image layer.
before = set(json.loads(Path('/tmp/directories.json').read_text()))
for name in SNAPSHOT_ROOTS:
    for directory, _, _ in os.walk('/' + name, followlinks=False):
        if directory not in before:
            os.chown(directory, uid, gid, follow_symlinks=False)
PY
python3 "$lib/resources.py" fingerprint --write

conf=/etc/onlyoffice/documentserver/nginx/includes/ds-docservice.conf
sed 's/#*\s*\(gzip_static\).*/\1 on;/g' -i "$conf"
test "$(grep -c '^[[:space:]]*gzip_static on;$' "$conf")" = 6
test "$(grep -c '^[[:space:]]*brotli_static on;$' "$conf")" = 3
ln -s /etc/onlyoffice/documentserver/nginx/includes/ds-startup-resources.conf \
  /etc/nginx/includes/ds-startup-resources.conf
printf '%s\n' 'include /etc/nginx/modules-enabled/*.conf;' 'events {}' \
  'http { server { include /etc/nginx/includes/ds-startup-resources.conf; } }' \
  > /tmp/nginx-startup-resources.conf
nginx -q -t -c /tmp/nginx-startup-resources.conf

touch "$image_set/intact"
dpkg-query -W -f='${Package}=${Version}\n' | sort > /tmp/packages.before
DEBIAN_FRONTEND=noninteractive apt-get purge -y brotli
dpkg-query -W -f='${Package}=${Version}\n' | sort > /tmp/packages.after
test -z "$(comm -13 /tmp/packages.before /tmp/packages.after)"
test "$(comm -23 /tmp/packages.before /tmp/packages.after | cut -d= -f1)" = brotli
