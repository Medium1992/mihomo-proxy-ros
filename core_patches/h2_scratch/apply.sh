#!/bin/sh
# Скретч-буфер записи HTTP/2 в форке github.com/metacubex/http: min(SETTINGS
# пира, 512 КиБ) на каждый поток выгрузки. XHTTP с REALITY (auto ->
# stream-one / stream-up) и gun держат тело запроса открытым всю жизнь
# соединения, так что буфер занят всё это время. Размер диктует пир (сервер
# или edge CDN), поэтому лечится только на клиенте. Upstream proposal
# golang/go#79831 предлагает ровно 32 КиБ.
#
# sh apply.sh KB, из корня исходников mihomo: модуль копируется в /mhttp
# (MHTTP_DIR меняет путь), правится там и подключается через replace.
set -eu
kb=${1:?size in KiB}
dst=${MHTTP_DIR:-/mhttp}
printf '%s' "$kb" | grep -Eq '^[1-9][0-9]*$' \
  || { echo "h2_scratch: $kb is not a positive number" >&2; exit 1; }
go mod download github.com/metacubex/http
src=$(go list -m -f '{{.Dir}}' github.com/metacubex/http)
rm -rf "$dst"
cp -r "$src" "$dst"
chmod -R u+w "$dst"
files=$(grep -rlF 'const max = 512 << 10' "$dst" || true)
[ -n "$files" ] \
  || { echo "h2_scratch: frameScratchBufferLen no longer has the shape this patch expects" >&2; exit 1; }
for f in $files; do sed -i "s|const max = 512 << 10|const max = ${kb} << 10|" "$f"; done
! grep -rqF 'const max = 512 << 10' "$dst" \
  || { echo "h2_scratch: did not apply" >&2; exit 1; }
go mod edit -replace github.com/metacubex/http="$dst"
go list -m github.com/metacubex/http | grep -Fq "=> $dst" \
  || { echo "h2_scratch: metacubex/http override did not apply" >&2; exit 1; }
echo "HTTP/2 uplink scratch buffer capped at ${kb} KiB in:" $files
