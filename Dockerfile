# syntax=docker/dockerfile:1.7
FROM --platform=$BUILDPLATFORM alpine:latest AS package
ARG TARGETOS
ARG TARGETARCH
ARG TARGETVARIANT
ARG AMD64VERSION
ARG MIHOMO_RELEASE_TAG=latest
# gvisor — взять сборку ядра с gVisor (нужна только Tailscale). Такие ассеты
# лежат в релизе под префиксом mihomo-gvisor-linux-*, отдельным от обычного
# mihomo-linux-*: иначе глоб выбора ниже цеплял бы оба варианта, а первым по
# алфавиту шёл бы как раз gvisor.
ARG MIHOMO_FLAVOR=
RUN apk add --no-cache curl jq gzip tar unzip
# gh_api — запросы к api.github.com: без токена лимит 60/час на общий IP раннера.
# dl — скачивание ассета: без -f curl пишет тело ошибки прямо в файл бинарника.
RUN cat > /gh.sh <<'SH'
gh_api() {
  _a="-fsSL --retry 5 --retry-all-errors --retry-delay 3"
  if [ -s /run/secrets/gh_token ]; then
    curl $_a -H "Authorization: Bearer $(cat /run/secrets/gh_token)" "$@"
  else
    curl $_a "$@"
  fi
}
dl() { curl -fL --retry 5 --retry-all-errors --retry-delay 3 -o "$(basename "$1")" "$1"; }
SH
RUN mkdir -p /final

RUN --mount=type=secret,id=gh_token set -eu; . /gh.sh; \
    P="${MIHOMO_FLAVOR:+mihomo-${MIHOMO_FLAVOR}-linux}"; P="${P:-mihomo-linux}"; \
    if [ "$MIHOMO_RELEASE_TAG" = "latest" ]; then \
      U="https://api.github.com/repos/medium1992/mihomo-proxy-ros/releases/latest"; \
    else \
      U="https://api.github.com/repos/medium1992/mihomo-proxy-ros/releases/tags/${MIHOMO_RELEASE_TAG}"; \
    fi; \
    urls="$(gh_api "$U" | jq -r '.assets[].browser_download_url' | grep -E "${P}-(amd64|arm64|armv7|armv5)")" || true; \
    [ -n "$urls" ] || { echo "mihomo: no matching assets at $U" >&2; exit 1; }; \
    for u in $urls; do dl "$u"; done

RUN --mount=type=secret,id=gh_token set -eu; . /gh.sh; \
    urls="$(gh_api https://api.github.com/repos/heiher/hev-socks5-tunnel/releases/latest \
      | jq -r '.assets[].browser_download_url' | grep -E 'arm32|arm32v7|arm64|x86_64')" || true;\
    [ -n "$urls" ] || { echo "hev-socks5-tunnel: no matching assets in the release" >&2; exit 1; };\
    for u in $urls; do dl "$u"; done

RUN --mount=type=secret,id=gh_token set -eu; . /gh.sh; \
    urls="$(gh_api https://api.github.com/repos/hufrea/byedpi/releases/latest \
      | jq -r '.assets[].browser_download_url' | grep -E 'armv6|armv7l|aarch64|x86_64')" || true;\
    [ -n "$urls" ] || { echo "byedpi: no matching assets in the release" >&2; exit 1; };\
    for u in $urls; do dl "$u"; done

RUN set -e; for f in *.tar.gz; do [ -e "$f" ] || continue; tar -xzf "$f"; done
RUN set -e; for f in *.gz;     do [ -e "$f" ] || continue; gunzip "$f"; done

RUN --mount=type=secret,id=gh_token set -eu; . /gh.sh; \
    u="$(gh_api https://api.github.com/repos/bol-van/zapret/releases/latest \
      | jq -r '.assets[].browser_download_url | select(endswith(".tar.gz") and (contains("openwrt-embedded") | not))' \
      | head -1)";\
    [ -n "$u" ] || { echo "zapret: no suitable asset found" >&2; exit 1; };\
    curl -fL --retry 5 --retry-all-errors --retry-delay 3 "$u" -o zapret.tar.gz;\
    mkdir /zapret;\
    tar -xzf zapret.tar.gz -C /zapret --strip-components=1 && \
    rm zapret.tar.gz

RUN --mount=type=secret,id=gh_token set -eu; . /gh.sh; \
    u="$(gh_api https://api.github.com/repos/bol-van/zapret2/releases/latest \
      | jq -r '.assets[].browser_download_url | select(endswith(".tar.gz") and (contains("openwrt-embedded") | not))' \
      | head -1)";\
    [ -n "$u" ] || { echo "zapret2: no suitable asset found" >&2; exit 1; };\
    curl -fL --retry 5 --retry-all-errors --retry-delay 3 "$u" -o zapret2.tar.gz;\
    mkdir /zapret2;\
    tar -xzf zapret2.tar.gz -C /zapret2 --strip-components=1 && \
    rm zapret2.tar.gz

RUN --mount=type=secret,id=gh_token . /gh.sh && \
    ZDY_TAG="$(gh_api https://api.github.com/repos/Flowseal/zapret-discord-youtube/tags?per_page=1 | jq -r '.[0].name')" && \
    [ -n "$ZDY_TAG" ] && [ "$ZDY_TAG" != "null" ] && \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 "https://github.com/Flowseal/zapret-discord-youtube/archive/refs/tags/${ZDY_TAG}.zip" \
        -o zapret-discord-youtube.zip && \
    mkdir -p /tmp/zapret-discord-youtube /zapret-discord-youtube && \
    unzip zapret-discord-youtube.zip -d /tmp/zapret-discord-youtube && \
    mv /tmp/zapret-discord-youtube/zapret-discord-youtube-*/* /zapret-discord-youtube/ && \
    rm -rf zapret-discord-youtube.zip /tmp/zapret-discord-youtube

RUN curl -fL --retry 5 --retry-all-errors --retry-delay 3 https://github.com/IndeecFOX/zapret4rocket/archive/refs/heads/master.zip \
        -o zapret4rocket.zip && \
    mkdir -p /zapret4rocket && \
    unzip zapret4rocket.zip -d /zapret4rocket && \
    rm zapret4rocket.zip

RUN mkdir -p /final /final/usr/local/bin

RUN P="${MIHOMO_FLAVOR:+mihomo-${MIHOMO_FLAVOR}-linux}"; P="${P:-mihomo-linux}"; \
    if [ "$TARGETARCH" = "amd64" ]; then \
      SRC="$(ls ${P}-amd64-${AMD64VERSION} ${P}-amd64-${AMD64VERSION}-* 2>/dev/null | grep -vE '\.(deb|rpm|pkg\.tar\.zst|gz)$' | head -n1)"; \
    elif [ "$TARGETARCH" = "arm64" ]; then \
      SRC="$(ls ${P}-arm64 ${P}-arm64-* 2>/dev/null | grep -vE '\.(deb|rpm|pkg\.tar\.zst|gz)$' | head -n1)"; \
    elif [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v7" ]; then \
      SRC="$(ls ${P}-armv7 ${P}-armv7-* 2>/dev/null | grep -vE '\.(deb|rpm|pkg\.tar\.zst|gz)$' | head -n1)"; \
    else \
      SRC="$(ls ${P}-armv5 ${P}-armv5-* 2>/dev/null | grep -vE '\.(deb|rpm|pkg\.tar\.zst|gz)$' | head -n1)"; \
    fi && \
    [ -n "$SRC" ] && mv "$SRC" /final/usr/local/bin/mihomo

# MIHOMO_UPX=1 — образы с суффиксом -upx: ядро сжато UPX и занимает на диске
# роутера ~12 МиБ вместо ~50. Взамен оно распаковывается в память при каждом
# запуске: старт дольше, а распакованный код ядро ОС уже не может вытеснить.
# Аргумент объявлен здесь, а не наверху, чтобы слои выше брались из кеша.
ARG MIHOMO_UPX=0
RUN if [ "$MIHOMO_UPX" = "1" ]; then \
      apk add --no-cache upx && \
      chmod +x /final/usr/local/bin/mihomo && \
      upx --lzma --best -q /final/usr/local/bin/mihomo && \
      upx -t -q /final/usr/local/bin/mihomo; \
    fi

RUN if [ "$TARGETARCH" = "amd64" ]; then mv hev-socks5-tunnel-linux-x86_64 /final/usr/local/bin/hs5t; \
    elif [ "$TARGETARCH" = "arm64" ]; then mv hev-socks5-tunnel-linux-arm64 /final/usr/local/bin/hs5t; \
    elif [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v7" ]; then mv hev-socks5-tunnel-linux-arm32v7 /final/usr/local/bin/hs5t; \
    else mv hev-socks5-tunnel-linux-arm32 /final/usr/local/bin/hs5t; fi

RUN if [ "$TARGETARCH" = "amd64" ]; then mv ciadpi-x86_64 /final/usr/local/bin/byedpi; \
    elif [ "$TARGETARCH" = "arm64" ]; then mv ciadpi-aarch64 /final/usr/local/bin/byedpi; \
    elif [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v7" ]; then mv ciadpi-armv7l /final/usr/local/bin/byedpi; \
    else mv ciadpi-armv6 /final/usr/local/bin/byedpi; fi

RUN if [ "$TARGETARCH" = "amd64" ]; then mv zapret/binaries/linux-x86_64/nfqws /final/usr/local/bin/nfqws; \
    elif [ "$TARGETARCH" = "arm64" ]; then mv zapret/binaries/linux-arm64/nfqws /final/usr/local/bin/nfqws; fi

RUN if [ "$TARGETARCH" = "amd64" ]; then mv zapret2/binaries/linux-x86_64/nfqws2 /final/usr/local/bin/nfqws2; \
    elif [ "$TARGETARCH" = "arm64" ]; then mv zapret2/binaries/linux-arm64/nfqws2 /final/usr/local/bin/nfqws2; fi

RUN if [ "$TARGETARCH" = "amd64" ] || [ "$TARGETARCH" = "arm64" ]; then \
    mkdir -p /final/lua /final/zapret-fakebin /final/zapret-lists; \
    if [ -d zapret2/lua ] && ls zapret2/lua/*.lua >/dev/null 2>&1; then \
        cp zapret2/lua/*.lua /final/lua/; \
    fi; \
    Z4R=zapret4rocket/zapret4rocket-master; \
    if [ -d "$Z4R/fake" ] && ls "$Z4R"/fake/*.bin >/dev/null 2>&1; then \
        cp "$Z4R"/fake/*.bin /final/zapret-fakebin/; \
    fi; \
    if [ -d zapret-discord-youtube/bin ] && ls zapret-discord-youtube/bin/*.bin >/dev/null 2>&1; then \
        cp zapret-discord-youtube/bin/*.bin /final/zapret-fakebin/; \
    fi; \
    if [ -d zapret2/files/fake ] && ls zapret2/files/fake/*.bin >/dev/null 2>&1; then \
        cp zapret2/files/fake/*.bin /final/zapret-fakebin/; \
    fi; \
    if [ -d "$Z4R/lists" ] && ls "$Z4R"/lists/*.txt >/dev/null 2>&1; then \
        cp "$Z4R"/lists/*.txt /final/zapret-lists/; \
    fi; \
    if [ -d zapret-discord-youtube/lists ] && ls zapret-discord-youtube/lists/*.txt >/dev/null 2>&1; then \
        cp zapret-discord-youtube/lists/*.txt /final/zapret-lists/; \
    fi; \
    for d in /final/lua:lua /final/zapret-fakebin:bin /final/zapret-lists:txt; do \
      dir="${d%:*}"; ext="${d#*:}"; \
      ls "$dir"/*."$ext" >/dev/null 2>&1 \
        || { echo "$dir is empty: no *.$ext copied, did upstream move?" >&2; exit 1; }; \
    done; \
fi

COPY entrypoint.sh entrypoint_armv5.sh /final/
COPY www/ /final/www/
RUN --mount=type=secret,id=awg,target=/tmp/awg \
    install -m 0444 /tmp/awg /final/usr/local/bin/awg
RUN --mount=type=secret,id=happ1,target=/tmp/happ1 \
    --mount=type=secret,id=happ2,target=/tmp/happ2 \
    --mount=type=secret,id=happ3,target=/tmp/happ3 \
    --mount=type=secret,id=happ4,target=/tmp/happ4 \
    cat /tmp/happ1 /tmp/happ2 /tmp/happ3 /tmp/happ4 | base64 -d | gunzip > /final/www/assets/happ.js && \
    chmod 0444 /final/www/assets/happ.js

RUN if [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v5" ]; then \
        mv /final/entrypoint_armv5.sh /final/entrypoint.sh; \
    else \
        rm -f /final/entrypoint_armv5.sh; \
    fi && \
    if [ "$TARGETARCH" = "amd64" ] || [ "$TARGETARCH" = "arm64" ]; then \
    chmod +x /final/entrypoint.sh /final/www/cgi-bin/index.sh /final/www/cgi-bin/show_config.sh /final/usr/local/bin/mihomo /final/usr/local/bin/byedpi /final/usr/local/bin/hs5t /final/usr/local/bin/nfqws /final/usr/local/bin/nfqws2; \
    else \
    chmod +x /final/entrypoint.sh /final/www/cgi-bin/index.sh /final/www/cgi-bin/show_config.sh /final/usr/local/bin/mihomo /final/usr/local/bin/byedpi /final/usr/local/bin/hs5t; \
    fi

FROM --platform=linux/amd64 alpine:latest AS linux-amd64
FROM --platform=linux/arm64 alpine:latest AS linux-arm64
FROM --platform=linux/arm/v7 alpine:latest AS linux-armv7
FROM --platform=linux/arm/v5 scratch AS linux-armv5
ADD rootfs.tar /

FROM ${TARGETOS}-${TARGETARCH}${TARGETVARIANT}
ARG TARGETARCH
ARG TARGETVARIANT

COPY --from=package /final /

RUN if [ "$TARGETARCH" = "arm64" ] || [ "$TARGETARCH" = "amd64" ]; then \
        apk add --no-cache ca-certificates busybox-extras openssl tzdata iproute2 nftables jq; \
    elif [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v7" ]; then \
        apk add --no-cache ca-certificates busybox-extras openssl tzdata iproute2 iptables iptables-legacy jq; \
    fi && \
    if ! ( [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v5" ] ); then \
    rm -f /usr/sbin/iptables /usr/sbin/iptables-save /usr/sbin/iptables-restore && \
    ln -s /usr/sbin/iptables-legacy /usr/sbin/iptables && \
    ln -s /usr/sbin/iptables-legacy-save /usr/sbin/iptables-save && \
    ln -s /usr/sbin/iptables-legacy-restore /usr/sbin/iptables-restore; \
    fi

ENTRYPOINT ["/entrypoint.sh"]
