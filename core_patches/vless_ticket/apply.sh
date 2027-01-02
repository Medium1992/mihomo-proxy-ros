#!/bin/sh
# Срок билета 0-RTT в VLESS encryption считается по обычным часам, а не по
# монотонным: XTLS/Xray-core#7692 (d19d06ff, v26.12.22). Пока устройство спит,
# монотонные часы стоят, и клиент потом предъявлял билет, который сервер уже
# забыл. В Alpha с 31.12.2026 это есть и так (MetaCubeX/mihomo#3722), патч
# остаётся для релизов до неё. Запуск из корня исходников mihomo.
set -eu
client=transport/vless/encryption/client.go
common=transport/vless/encryption/common.go
one() { # file anchor
  n=$(grep -Fc "$2" "$1" || true)
  [ "$n" = "1" ] || { echo "vless_ticket: \"$2\" found $n times in $1, expected 1" >&2; exit 1; }
}
if grep -Fq 'if time.Now().Round(0).Before(i.Expire) {' "$client" &&
   grep -Fq 'i.Expire = time.Now().Round(0).Add(time.Duration(seconds) * time.Second)' "$client" &&
   grep -Fq 'c.Client.Expire = time.Time{} // expired' "$common"; then
  echo "VLESS encryption: the ticket expires by the wall clock, in mihomo itself"
  exit 0
fi
one "$client" 'if time.Now().Before(i.Expire) {'
one "$client" 'i.Expire = time.Now().Add(time.Duration(seconds) * time.Second)'
one "$common" 'c.Client.Expire = time.Now() // expired'
sed -i \
  -e 's|if time.Now().Before(i.Expire) {|if time.Now().Round(0).Before(i.Expire) {|' \
  -e 's|i.Expire = time.Now().Add(|i.Expire = time.Now().Round(0).Add(|' "$client"
sed -i 's|c.Client.Expire = time.Now() // expired|c.Client.Expire = time.Now().Round(0) // expired|' "$common"
one "$client" 'if time.Now().Round(0).Before(i.Expire) {'
one "$client" 'i.Expire = time.Now().Round(0).Add(time.Duration(seconds) * time.Second)'
one "$common" 'c.Client.Expire = time.Now().Round(0) // expired'
echo "VLESS encryption: the ticket expires by the wall clock"
