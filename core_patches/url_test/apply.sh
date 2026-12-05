#!/bin/sh
# Замер задержки (URLTest) без двух ошибок апстрима:
#   - с unified-delay второй HEAD, который не ответил, оставлял замеру
#     начало первого: задержка считалась до конца неудачной второй попытки,
#     вплоть до таймаута, хотя первый ответ пришёл быстро. Теперь второй
#     ответ меняет замер только если пришёл, иначе остаётся время первого;
#   - ручной замер узла через API (/proxies/{name}/delay) отвечал 504
#     Timeout, если общий таймаут истёк уже после ответа, пока закрывалось
#     соединение или ждал второй HEAD, хотя замер прошёл и узел отмечен
#     живым. Теперь 504 — только если сам замер не удался.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
dir=$(dirname "$0")
one() { # file anchor name
  n=$(grep -Fxc "$2" "$1" || true)
  [ "$n" = "1" ] || { echo "url_test: anchor $3 found $n times in $1, expected 1" >&2; exit 1; }
}
adapter=adapter/adapter.go
api=hub/route/proxies.go
one "$adapter" '	if unifiedDelay {' unifiedDelay
one "$adapter" '			start = second' startSecond
one "$adapter" '	t = uint16(time.Since(start) / time.Millisecond)' delay
one "$api" '	if ctx.Err() != nil {' apiTimeout

sed -i \
  -e 's|^\tif unifiedDelay {$|\t// the first answer'"'"'s delay, which a second that does not come leaves\n\t// (mihomo-proxy-ros core_patches/url_test)\n\telapsed := time.Since(start)\n&|' \
  -e 's|^\t\t\tstart = second$|\t\t\telapsed = time.Since(second)|' \
  -e 's|^\tt = uint16(time.Since(start) / time.Millisecond)$|\tt = uint16(elapsed / time.Millisecond)|' \
  "$adapter"
sed -i 's|^\tif ctx.Err() != nil {$|\t// a test that came through is not a timeout for what followed it\n\tif (err != nil \|\| delay == 0) \&\& ctx.Err() != nil {|' "$api"

grep -Fxq '	elapsed := time.Since(start)' "$adapter" && grep -Fxq '			elapsed = time.Since(second)' "$adapter" \
  && grep -Fxq '	t = uint16(elapsed / time.Millisecond)' "$adapter" \
  || { echo "url_test: unified delay did not apply ($adapter)" >&2; exit 1; }
grep -Fxq '	if (err != nil || delay == 0) && ctx.Err() != nil {' "$api" \
  || { echo "url_test: API timeout did not apply ($api)" >&2; exit 1; }
cp "$dir"/url_test_patch_test.go adapter/
echo "URLTest: unified delay and API timeout fixed"
