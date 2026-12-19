ARG BASE_IMAGE
FROM ${BASE_IMAGE} AS builder

ARG PRODUCT_VERSION
ARG BUILD_NUMBER

RUN test "$(dpkg --print-architecture)" = amd64 \
    && test "$(dpkg-query -W -f='${Version}' onlyoffice-documentserver)" = "$PRODUCT_VERSION-$BUILD_NUMBER" \
    && sed -i 's|http://|https://|g' /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends build-essential git libboost1.83-dev pkg-config qt5-qmake

WORKDIR /build
RUN git init core \
    && git -C core fetch --depth=1 https://github.com/ONLYOFFICE/core.git a016fc2868b9f99f59dd30aa2088e68bbe5104af \
    && git -C core checkout --detach FETCH_HEAD \
    && git init core/Common/3dParty/brotli/brotli \
    && git -C core/Common/3dParty/brotli/brotli fetch --depth=1 https://github.com/google/brotli.git a47d7475063eb223c87632eed806c0070e70da29 \
    && git -C core/Common/3dParty/brotli/brotli checkout --detach FETCH_HEAD

COPY pdf-popup-save.patch /build/
RUN git -C core apply --check /build/pdf-popup-save.patch \
    && git -C core apply /build/pdf-popup-save.patch

ENV DESTDIR_BUILD_OVERRIDE=/build/out
RUN set -eu; \
    stock=/var/www/onlyoffice/documentserver/server/FileConverter/bin; \
    mkdir -p "$DESTDIR_BUILD_OVERRIDE" /build/cryptopp /build/pdf; \
    for library in graphics kernel UnicodeConverter kernel_network; do \
      ln -s "$stock/lib$library.so" "$DESTDIR_BUILD_OVERRIDE/lib$library.so"; \
    done; \
    cd /build/cryptopp; \
    /usr/lib/qt5/bin/qmake -spec linux-g++ /build/core/Common/3dParty/cryptopp/project/cryptopp.pro 'CONFIG+=release'; \
    make -j 4; \
    cd /build/pdf; \
    /usr/lib/qt5/bin/qmake -spec linux-g++ /build/core/PdfFile/PdfFile.pro 'CONFIG+=release'; \
    make -j 4; \
    LD_LIBRARY_PATH="$stock" ldd -r "$DESTDIR_BUILD_OVERRIDE/libPdfFile.so" > /build/linkage.log 2>&1; \
    cat /build/linkage.log; \
    if grep -Eq 'not found|undefined symbol' /build/linkage.log; then exit 1; fi

FROM ${BASE_IMAGE}
COPY --from=builder /build/out/libPdfFile.so /var/www/onlyoffice/documentserver/server/FileConverter/bin/libPdfFile.so
