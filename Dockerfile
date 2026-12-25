# Overlay image of OnlyOffice Document Server: the official image + static files
# built from the fork sources (web-apps, sdkjs, sdkjs-forms).
#
# The binary parts (x2t/core, server, fonts, dictionaries) are taken from the base image as
# is: JavaScript static files are rebuilt and startup resources are generated in the final image.
# The brotli_static module from Ubuntu is added to the base's nginx. The base image has no plugins, only the
# "Plugin Manager"; the image disables their loading at startup (ENV PLUGINS_ENABLED below).
# The build context is prepared by overlay/prepare.sh and the build is run by overlay/build.sh.
#
# There are no pins here at all: the base image arrives as an argument from versions.env.
# BASE_IMAGE intentionally has no default value: a direct build without the argument must
# fail right away rather than silently take a stale base.
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

# Overlay on top of the existing directories: the contents of the base image are NOT deleted.
# This keeps in place the files that are not in the JS build, while sdkjs-plugins, fonts,
# core-fonts, dictionaries, server, npm, document-formats, document-templates stay untouched alongside.
# The snapshots sdkjs/*/sdk-all.bin of the base are also kept here and replaced by the next step.
# The owner and modes (directories 0555, files 0444) are set in the context
# by prepare.sh and preserved by COPY.
COPY --chown=ds:ds context/sdkjs/    /var/www/onlyoffice/documentserver/sdkjs/
COPY --chown=ds:ds context/web-apps/ /var/www/onlyoffice/documentserver/web-apps/

# Snapshots of the x2t engine from the overlaid SDK. sdkjs/<editor>/sdk-all.bin is not a cache but a
# V8 heap snapshot of the whole editor SDK: when the file exists, the converter (x2t, docbuilder) loads the
# editor from it and does not read sdk-all-min.js and sdk-all.js at all (DesktopEditor/doctrenderer/editors.cpp
# in core v9.4.0.129). The snapshots of the base hold the SDK of the base, so without this step every
# server-side conversion and every save that replays the change history runs the upstream SDK instead of
# the overlaid one. The step rebuilds all five (word, cell, slide, visio, pdf; the pdf one is made of the word SDK)
# with the converter's own mode x2t -create-js-snapshots, which upstream also runs when packaging
# Document Server. It runs after both COPY steps: the snapshot also includes
# web-apps/vendor/xregexp (DoctRenderer.config). AllFonts.js is not part of a snapshot: the converter runs
# it after loading the snapshot, so the fonts generated at container start are picked up as before.
#
# The converter ignores errors of the SDK script while making a snapshot and always exits with 0, so a broken
# SDK would silently give a broken snapshot. The step therefore checks the result and fails the build:
#   - each of the five snapshots exists, is larger than 1 MB and differs from the snapshot of the base;
#   - the converter loads the new snapshots: x2t turns the empty document, spreadsheet and presentation
#     templates of the image into PDF (word, cell, slide).
#   - nothing but the five snapshots is left in the image by the step.
# The conversions need AllFonts.js and font_selection.bin; the base has none (they are generated at container
# start), so the step makes them next to the converter and removes them together with the font log, and refuses
# if they already exist, so as not to delete files of the base. Everything else the checks write goes to the
# step's tmpfs.
# The snapshot depends on the CPU architecture, so it is made on the architecture of the image, and it is not
# reproducible byte for byte: its sha256 differs from build to build. The snapshots of the base remain in
# the base layer; this layer adds about 41 MB.
RUN --mount=type=tmpfs,target=/tmp \
    set -eu; \
    ds=/var/www/onlyoffice/documentserver; \
    bin="$ds/server/FileConverter/bin"; \
    templates="$ds/document-templates/new/en-US"; \
    editors='word cell slide visio pdf'; \
    for e in $editors; do test -f "$ds/sdkjs/$e/sdk-all.bin"; done; \
    for e in $editors; do sha256sum "$ds/sdkjs/$e/sdk-all.bin"; done > /tmp/base.sha256; \
    for f in AllFonts.js font_selection.bin fonts.log; do test ! -e "$bin/$f"; done; \
    touch /tmp/step-start; \
    for e in $editors; do chmod u+w "$ds/sdkjs/$e"; rm -f "$ds/sdkjs/$e/sdk-all.bin"; done; \
    (cd "$bin" && LD_LIBRARY_PATH="$bin" ./x2t -create-js-snapshots); \
    for e in $editors; do \
        f="$ds/sdkjs/$e/sdk-all.bin"; \
        test "$(stat -c %s "$f")" -gt 1048576; \
        if grep -q "^$(sha256sum "$f" | cut -d' ' -f1) " /tmp/base.sha256; then \
            echo "snapshot $f was not rebuilt" >&2; exit 1; \
        fi; \
    done; \
    LD_LIBRARY_PATH="$bin" "$ds/server/tools/allfontsgen" --input="$ds/core-fonts" --use-system=true \
        --allfonts="$bin/AllFonts.js" --selection="$bin/font_selection.bin" --allfonts-web=/tmp/AllFonts.js; \
    for t in docx xlsx pptx; do \
        (cd "$bin" && LD_LIBRARY_PATH="$bin" ./x2t "$templates/new.$t" "/tmp/smoke.$t.pdf"); \
        test -s "/tmp/smoke.$t.pdf"; \
    done; \
    rm -f "$bin/AllFonts.js" "$bin/font_selection.bin" "$bin/fonts.log"; \
    for e in $editors; do \
        chown ds:ds "$ds/sdkjs/$e/sdk-all.bin"; \
        chmod 0444 "$ds/sdkjs/$e/sdk-all.bin"; \
        chmod 0555 "$ds/sdkjs/$e"; \
    done; \
    find / -xdev -newer /tmp/step-start \( -type f -o -type l \) ! -name sdk-all.bin -print > /tmp/stray; \
    if [ -s /tmp/stray ]; then echo "the step left files in the image:" >&2; cat /tmp/stray >&2; exit 1; fi

# Remove the pre-compressed copies under the overlaid trees so nginx cannot serve
# .gz files belonging to the old static files. The build-resources.sh image build
# step below recreates them with gzip -kf9 from compress.list. At startup only the
# upstream fallback recreates them with documentserver-static-gzip.sh.
# The 9.4.0.1 base image has no such files (the gz are created only at startup);
# the command is a safeguard in case of a different base image.
# The failure is not suppressed: deleting a file requires write permission on its directory, and the directories from the
# context have mode 0555, so under an unprivileged user (rootless docker,
# a base with a set USER) the deletion would return "Permission denied". This must not be suppressed, or the
# .gz files of the base image would remain in the image while the build passed green, that is, the step
# would do nothing in exactly the case it was introduced for. The absence of files is not
# a failure by construction: find -delete with no matches exits with zero.
RUN find /var/www/onlyoffice/documentserver/sdkjs \
         /var/www/onlyoffice/documentserver/web-apps \
         -name '*.gz' -type f -delete

# Remove the upstream analytics script of the base image. The fork no longer has
# web-apps/apps/common/Analytics.js: its editors take the no-op analytics stub from Gateway.js and
# do not request the file, because ad blockers drop that path (the EasyPrivacy rule
# /common/analytics.js) and an editor waiting for it never starts. The overlay does not delete base
# files, so without this step the base file with the Google Analytics loader would stay in the image
# and be served. The step runs before the compression layer, so no .br copy of it is made; it
# also deletes compressed copies in case a different base ships them.
# It refuses while any shipped page or script still references the module: deleting a file the
# editors still load would leave them on the loading screen instead of failing the build.
# Deletion goes on only when grep exits with 1 (searched everything, no match): a read error
# must not pass for the absence of references.
RUN --network=none set -eu; \
    apps=/var/www/onlyoffice/documentserver/web-apps/apps; \
    found=0; grep -rl --include='*.js' --include='*.html' 'common/Analytics' "$apps" || found=$?; \
    if [ "$found" -eq 0 ]; then \
        echo "the static files above still load common/Analytics.js" >&2; exit 1; \
    elif [ "$found" -ne 1 ]; then \
        echo "searching the static files for common/Analytics failed" >&2; exit 1; \
    fi; \
    for f in Analytics.js Analytics.js.gz Analytics.js.br; do \
        rm -f "$apps/common/$f"; test ! -e "$apps/common/$f"; \
    done

# Pre-compressed brotli copies of the static files. For a client with br in Accept-Encoding, nginx
# serves <file>.br, and the rest get .gz as before: brotli -q 11 on these static files is noticeably smaller than
# gzip -9 (sdk-all-min.js is smaller by a quarter), and a cold open of the editor transfers less.
#
# nginx serves .br without checking it against the source file, while the image scripts recreate
# only .gz at startup. Therefore .br is made only for files that do not change after the build: the same
# selection by which the image's documentserver-static-gzip.sh compresses files into .gz, but only in sdkjs, web-apps
# and dictionaries and without the files written by startup: AllFonts.js, sdkjs/common/Images (font
# and theme previews), sdkjs/slide/themes, the x2t snapshots sdk-all.bin, and api.js (the image script renders it from
# api.js.tpl on every call of the version wrapper below). sdkjs-plugins is not included:
# with PLUGINS_ENABLED=true the plugin manager rewrites the directory; fonts is not either, since the fonts are
# generated by the later resource step. The base image has no .br; a base that has them stops the step:
# their composition would have to be verified anew.
#
# The module is the Ubuntu package libnginx-mod-http-brotli-static from the base image's release. The package
# depends on nginx-abi-<version> of the nginx binary, so apt installs only the build compatible with it,
# and the last command of the step loads the module into this nginx. The brotli utility is needed only
# for compression and stays until resource generation; its version is the version of the already installed libbrotli1, otherwise apt
# would update the base image's library. The set of packages after the step is compared with the original:
# only brotli and the module are added, nothing is updated or removed. The apt lists and cache live in the
# step's temporary file system and do not end up in the image. An unavailable apt source stops
# the step: by default apt-get update treats a network failure of a source as a warning, and with
# security.ubuntu.com unavailable the step would install packages without seeing security updates.
#
# The brotli_static directive goes on a separate line after gzip_static in the three static locations of
# ds-docservice.conf: the service worker, *.json from web-apps, and the common location of web-apps, sdkjs,
# dictionaries, and other static directories. Startup enables gzip_static by replacing the line through to its
# end (sed in documentserver-static-gzip.sh) and would wipe out a directive standing on the same line.
# The api.js location does not have it.
RUN --mount=type=tmpfs,target=/var/lib/apt/lists \
    --mount=type=tmpfs,target=/var/cache/apt \
    --mount=type=tmpfs,target=/tmp \
    set -eu; \
    cd /var/www/onlyoffice/documentserver; \
    test -z "$(find sdkjs web-apps sdkjs-plugins fonts dictionaries -name '*.br' -print -quit)"; \
    dpkg-query -W -f='${Package}=${Version}\n' | sort > /tmp/packages.before; \
    apt-get -o APT::Update::Error-Mode=any update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        libnginx-mod-http-brotli-static "brotli=$(dpkg-query -W -f='${Version}' libbrotli1)"; \
    find sdkjs web-apps dictionaries -type f \
        \( -name '*.js' -o -name '*.json' -o -name '*.htm' -o -name '*.html' \
           -o -name '*.css' -o -name '*.bin' -o -name '*.wasm' -o -name '*.dic' \
           -o -name '*.aff' -o -name '*.svg' \) \
        ! -name sdk-all.bin ! -path sdkjs/common/AllFonts.js ! -path 'sdkjs/common/Images/*' \
        ! -path 'sdkjs/slide/themes/*' ! -path web-apps/apps/api/documents/api.js \
        -print0 > /tmp/brotli.list; \
    xargs -0 -r -P "$(nproc)" -n 64 brotli -q 11 -- < /tmp/brotli.list; \
    dpkg-query -W -f='${Package}=${Version}\n' | sort > /tmp/packages.after; \
    test -z "$(comm -23 /tmp/packages.before /tmp/packages.after)"; \
    test "$(comm -13 /tmp/packages.before /tmp/packages.after | cut -d= -f1)" \
        = "$(printf '%s\n' brotli libnginx-mod-http-brotli-static)"; \
    test "$(dpkg-query -W -f='${Version}' brotli)" = "$(dpkg-query -W -f='${Version}' libbrotli1)"; \
    conf=/etc/onlyoffice/documentserver/nginx/includes/ds-docservice.conf; \
    sed -i \
        -e '/(document_editor_service_worker/,/^}/{/gzip_static/a\  brotli_static on;' -e '}' \
        -e '/(web-apps)(/,/^}/{/gzip_static/a\  brotli_static on;' -e '}' \
        -e '/(web-apps|sdkjs|/,/^}/{/gzip_static/a\  brotli_static on;' -e '}' \
        "$conf"; \
    test "$(grep -c '^  brotli_static on;$' "$conf")" = 3; \
    printf '%s\n' 'include /etc/nginx/modules-enabled/*.conf;' 'events {}' \
        'http { server { location / { brotli_static on; } } }' > /tmp/nginx-brotli.conf; \
    nginx -q -t -c /tmp/nginx-brotli.conf

# Error responses for versioned static assets must not outlive the failure.
# Replace add_header with headers-more (loaded via /etc/nginx/modules-enabled/)
# so late status transitions such as 416 Range Not Satisfiable replace the
# header with a single no-store instead of duplicating immutable.
# Keep immutable caching only for 200, 206, and 304 responses, and validate the
# actual nginx includes with a temporary cache tag normally supplied at startup.
RUN --network=none --mount=type=tmpfs,target=/tmp --mount=type=tmpfs,target=/var/log/onlyoffice set -eu; \
    conf=/etc/onlyoffice/documentserver/nginx/includes/ds-docservice.conf; \
    expected='  add_header Cache-Control "public, max-age=31536000, immutable" always;'; \
    no_store='  more_set_headers "Cache-Control: no-store";'; \
    immutable='  more_set_headers -s "200 206 304" "Cache-Control: public, max-age=31536000, immutable";'; \
    test "$(grep -Fxc "$expected" "$conf")" = 5; \
    sed -i 's/^  add_header Cache-Control "public, max-age=31536000, immutable" always;$/  more_set_headers "Cache-Control: no-store";\n  more_set_headers -s "200 206 304" "Cache-Control: public, max-age=31536000, immutable";/' "$conf"; \
    test "$(grep -Fxc "$expected" "$conf")" = 0; \
    test "$(grep -Fxc "$no_store" "$conf")" = 5; \
    test "$(grep -Fxc "$immutable" "$conf")" = 5; \
    awk '{ print } /^[[:space:]]*http[[:space:]]*\{$/ { \
        print "    map \"\" $cache_tag { default \"\"; }"; \
        found++ \
    } END { if (found != 1) exit 1 }' /etc/nginx/nginx.conf > /tmp/nginx-static-cache.conf; \
    mkdir -p /var/log/onlyoffice/documentserver; \
    nginx -q -t -c /tmp/nginx-static-cache.conf

# Static version by content instead of start time: a wrapper over the image's
# documentserver-flush-cache.sh (why and how is in the wrapper itself). /usr/local/bin
# comes earlier in PATH than /usr/bin, so startup and font regeneration call the wrapper,
# while the image script stays untouched. Mode 0755 is set here rather than taken from the working
# copy: without the execute bit the shell silently skips the wrapper and calls the image script.
COPY --chmod=0755 documentserver-flush-cache.sh /usr/local/bin/documentserver-flush-cache.sh

# Sweeper of the document cache. Document Server CE keeps its document records only in the memory of
# docservice, so after a restart the cache folders of the previous run are never removed and the
# data volume only grows. ds-cache-sweep.sh removes such folders (the rules are in its header and in the
# README) and runs as the supervisord program ds-cache-sweeper: the base image includes
# /etc/supervisor/conf.d/*.conf, so the program starts with the others and sleeps until docservice has
# been running for the first delay. Mode 0755 is set here for the same reason as above. Its settings
# are NOT the container environment (supervisord does not pass it on reliably and an orchestrator may
# replace the entrypoint): they are read from the optional file
# /etc/onlyoffice/documentserver/ds-cache-sweep.env, and without it the defaults apply (enabled).
COPY --chmod=0755 ds-cache-sweep.sh /usr/local/bin/ds-cache-sweep.sh
COPY supervisor/ds-cache-sweeper.conf /etc/supervisor/conf.d/ds-cache-sweeper.conf

# Generate in the final stage: copying whole trees from another stage would duplicate
# unchanged files and could change their metadata. All inputs and tools are already
# present; disabling the network keeps generation independent of external services.
COPY --chmod=0755 startup/resources.py startup/startup-resources.sh startup/patch-upstream.py startup/build-resources.sh /usr/local/lib/onlyoffice/startup/
COPY --chmod=0755 startup/generate-allfonts.sh /usr/local/bin/documentserver-generate-allfonts.sh
COPY --chmod=0644 startup/ds-startup-resources.conf /etc/onlyoffice/documentserver/nginx/includes/ds-startup-resources.conf
RUN --network=none --mount=type=tmpfs,target=/tmp /usr/local/lib/onlyoffice/startup/build-resources.sh

# Plugin loading at startup is disabled. The base image's startup script, with
# PLUGINS_ENABLED=true (its default), downloads in the background the latest plugin release from the list
# sdkjs-plugins/plugin-list-default.json at onlyoffice.github.io, without pinning a version.
# This image has no such download, and there are no plugins on the node. To turn it back on, set
# PLUGINS_ENABLED=true in the container environment: it overrides the image ENV. The "Plugin Manager"
# (sdkjs-plugins/marketplace) remains from the base image, and which plugins are shown in the editor
# is set by the integrator with the customization.plugins parameter.
ENV PLUGINS_ENABLED=false

# Metadata goes last: changing the tag or revision must not invalidate the cache of the two overlay
# layers of 953 MB. ARG after FROM is declared anew, otherwise the value in LABEL is not
# substituted.
ARG BASE_IMAGE
# The base digest as a separate label: otherwise it would have to be picked out of the reference by eye, and when building
# with a BASE_IMAGE without a digest the label will honestly say unknown. The value is supplied by build.sh.
ARG BASE_DIGEST=unknown
ARG IMAGE_VERSION=unknown
ARG IMAGE_REF=unknown
ARG OVERLAY_REVISION=unknown
ARG CREATED=unknown
# Context provenance: the values come from the readiness stamp (context/.overlay-stamp),
# which prepare.sh writes. It shows what code the static files in the image were built from.
ARG SOURCE_TAG=unknown
ARG WEB_APPS_REV=unknown
ARG SDKJS_REV=unknown
ARG SDKJS_FORMS_REV=unknown
ARG BUILD_TOOLS_REV=unknown
ARG API_TPL_SHA256=unknown
ARG SDK_MINIFY=unknown
ARG SDK_MINIFY_TERSER=unknown

LABEL org.opencontainers.image.base.name="${BASE_IMAGE}" \
      org.opencontainers.image.base.digest="${BASE_DIGEST}" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.ref.name="${IMAGE_REF}" \
      org.opencontainers.image.revision="${OVERLAY_REVISION}" \
      org.opencontainers.image.created="${CREATED}" \
      org.opencontainers.image.licenses="AGPL-3.0-only" \
      org.opencontainers.image.title="Document Server overlay" \
      org.opencontainers.image.description="onlyoffice/documentserver с пересобранной из исходников форка JS-статикой (web-apps, sdkjs)" \
      overlay.source-tag="${SOURCE_TAG}" \
      overlay.web-apps.revision="${WEB_APPS_REV}" \
      overlay.sdkjs.revision="${SDKJS_REV}" \
      overlay.sdkjs-forms.revision="${SDKJS_FORMS_REV}" \
      overlay.build-tools.revision="${BUILD_TOOLS_REV}" \
      overlay.api-tpl.sha256="${API_TPL_SHA256}" \
      overlay.sdk-minify.mode="${SDK_MINIFY}" \
      overlay.sdk-minify.terser="${SDK_MINIFY_TERSER}"
