#!/bin/sh
# Правки HTTP/2-клиента в github.com/metacubex/http: библиотека копируется в
# каталог из первого аргумента, и go.mod получает replace на неё.
#
# 1. Запрос, сброшенный сервером с PROTOCOL_ERROR, не повторяется. v0.1.8
#    повторяет его, считая отказом по лимиту потоков (golang/go#47635),
#    v0.2.1 — нет. PROTOCOL_ERROR не обещает, что запрос не обработан
#    (RFC 9113, 8.7), и данные туннеля приходили серверу дважды, будь они в
#    теле, в заголовке или в cookie. Отказы, которые это обещают
#    (REFUSED_STREAM и GOAWAY), повторяются.
# 2. Скретч-буфер записи тела: min(SETTINGS пира, 512 КиБ) на каждый поток
#    выгрузки. XHTTP с REALITY (auto -> stream-one / stream-up) и gun держат
#    тело запроса открытым всю жизнь соединения, так что буфер занят всё это
#    время, а размер диктует пир (сервер или edge CDN). H2_SCRATCH_KB — потолок
#    в КиБ; upstream proposal golang/go#79831 предлагает ровно 32. Пустое
#    значение оставляет как в библиотеке.
# 3. Повторный Close тела ответа не возвращает серверу кредит соединения ещё
#    раз (body_credit.go).
# 4. Таймер PING кончается вместе с соединением. Он взводился ещё раз на
#    последнем чтении и держал закрытое соединение со всеми его буферами до
#    45 секунд.
#
# Раскладок библиотеки две: h2_bundle.go (v0.1.x) и internal/http2 (v0.2.x).
#
# Запуск из корня исходников mihomo: sh apply.sh /mhttp. Вызывает apply_all.sh.
set -eu
dir=$(dirname "$0")
out=${1:?directory for the copy of the library}
kb=${H2_SCRATCH_KB-32}
[ ! -e "$out" ] || { echo "h2_lib: $out already exists" >&2; exit 1; }
if [ -n "$kb" ]; then
  printf '%s' "$kb" | grep -Eq '^[1-9][0-9]*$' \
    || { echo "h2_lib: H2_SCRATCH_KB is not a positive number: $kb" >&2; exit 1; }
fi

go mod download github.com/metacubex/http
src=$(go list -m -f '{{.Dir}}' github.com/metacubex/http)
ver=$(go list -m -f '{{.Version}}' github.com/metacubex/http)
[ -n "$src" ] || { echo "h2_lib: no sources of github.com/metacubex/http" >&2; exit 1; }
cp -r "$src" "$out"
chmod -R u+w "$out"

errors=$out/internal/http2/errors.go
if [ -f "$errors" ]; then
  only='		if e.Code == ErrCodeRefusedStream {'
  n=$(grep -Fxc "$only" "$errors" || true)
  [ "$n" = "1" ] || { echo "h2_lib: the retry rule found $n times in $errors, expected 1" >&2; exit 1; }
  retry="as in the library"
else
  # Прежняя раскладка: условие с тремя строками под ним и скобкой.
  rule='		if se.Code == http2ErrCodeProtocol && se.Cause == http2errFromPeer {'
  n=$(grep -Fxc "$rule" "$out/h2_bundle.go" || true)
  [ "$n" = "1" ] || { echo "h2_lib: the retry rule found $n times in the library $ver, expected 1" >&2; exit 1; }
  sed -i '/^\t\tif se\.Code == http2ErrCodeProtocol && se\.Cause == http2errFromPeer {$/,/^\t\t}$/d' "$out/h2_bundle.go"
  ! grep -Fxq "$rule" "$out/h2_bundle.go" && grep -Fxq '		return se.Code == http2ErrCodeRefusedStream' "$out/h2_bundle.go" \
    || { echo "h2_lib: the retry rule did not apply" >&2; exit 1; }
  retry="taken out"
fi

if [ -n "$kb" ]; then
  files=$(grep -rlF 'const max = 512 << 10' "$out" || true) # у grep в Alpine нет --include
  [ -n "$files" ] || { echo "h2_lib: frameScratchBufferLen has another shape in the library $ver" >&2; exit 1; }
  for f in $files; do sed -i "s|const max = 512 << 10|const max = $kb << 10|" "$f"; done
  ! grep -rqF 'const max = 512 << 10' "$out" \
    || { echo "h2_lib: the scratch buffer did not apply" >&2; exit 1; }
  scratch="$kb KiB"
else
  scratch="as in the library"
fi

count() { # n file anchor
  n=$(grep -Fc "$3" "$2" || true)
  [ "$n" = "$1" ] || { echo "h2_lib: \"$3\" found $n times in $2, expected $1 (library $ver)" >&2; exit 1; }
}
if [ -f "$errors" ]; then
  t=$out/internal/http2/transport.go package=http2 prefix= pipe=$out/internal/http2/pipe.go
else
  t=$out/h2_bundle.go package=http prefix=http2 pipe=$out/h2_bundle.go
fi
count 1 "$t" "type ${prefix}transportResponseBody struct {"
count 1 "$t" '	unread := cs.bufPipe.Len()'
count 1 "$t" '		t = time.AfterFunc(readIdleTimeout, cc.healthCheck)'
grep -Fq '			p.unread += p.b.Len()' "$pipe" \
  || { echo "h2_lib: a closed pipe counts what is unread another way (library $ver)" >&2; exit 1; }
sed "s/^package PACKAGE$/package $package/; s/PREFIX/$prefix/g" "$dir/body_credit.go" > "$(dirname "$t")/body_credit.go"
sed -i \
  -e 's/^\tunread := cs\.bufPipe\.Len()$/\tunread := b.takeUnread()/' \
  -e 's/^\t\tt = time\.AfterFunc(readIdleTimeout, cc\.healthCheck)$/&\n\t\tdefer t.Stop()/' "$t"
count 1 "$t" '	unread := b.takeUnread()'
grep -A1 -F '		t = time.AfterFunc(readIdleTimeout, cc.healthCheck)' "$t" | grep -Fxq '		defer t.Stop()' \
  || { echo "h2_lib: the idle timer's stop did not apply (library $ver)" >&2; exit 1; }
cp "$dir"/*_test.go transport/xhttp/

go mod edit -replace github.com/metacubex/http="$out"
[ "$(go list -m -f '{{.Dir}}' github.com/metacubex/http)" = "$out" ] \
  || { echo "h2_lib: the replacement did not apply" >&2; exit 1; }
echo "HTTP/2 library $ver: retry after PROTOCOL_ERROR $retry, uplink scratch buffer $scratch, a body's credit returned once, a closed connection let go"
