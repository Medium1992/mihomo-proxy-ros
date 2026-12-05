#!/bin/sh
# Версия клиента в session ID REALITY — 26.3.27 вместо 1.8.2 апстрима
# mihomo: сервер Xray с minClientVer отклоняет старую версию.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
target=component/tls/reality.go
one() { # anchor name
  n=$(grep -Fc "$1" "$target" || true)
  [ "$n" = "1" ] || { echo "reality_version: anchor $2 found $n times in $target, expected 1" >&2; exit 1; }
}
one 'hello.SessionId[0] = 1' v0
one 'hello.SessionId[1] = 8' v1
one 'hello.SessionId[2] = 2' v2
sed -i \
  -e 's/hello\.SessionId\[0\] = 1$/hello.SessionId[0] = 26/' \
  -e 's/hello\.SessionId\[1\] = 8$/hello.SessionId[1] = 3/' \
  -e 's/hello\.SessionId\[2\] = 2$/hello.SessionId[2] = 27/' \
  "$target"
grep -Fq 'hello.SessionId[0] = 26' "$target" && grep -Fq 'hello.SessionId[1] = 3' "$target" \
  && grep -Fq 'hello.SessionId[2] = 27' "$target" \
  || { echo "reality_version: did not apply ($target)" >&2; exit 1; }
echo "REALITY: client version 26.3.27"
