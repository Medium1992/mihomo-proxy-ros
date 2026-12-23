#!/bin/sh
# Прямые UDP-потоки на общих локальных портах, как в Linux conntrack: порт
# занимает не поток, а пара «порт — адрес получателя», ответ принимается
# только от того, кому поток сам писал, а запоздалый ответ не попадает в
# чужой поток. По умолчанию выключено (свой порт у каждого потока, full
# cone); включает переменная окружения UDP_NAT=portRestricted или auto.
#
# Код — в component/udpnat и adapter/outbound/direct_udp_nat.go, в апстриме
# добавляется вызов в ListenPacketContext файла adapter/outbound/direct.go.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
dir=$(dirname "$0")
f=adapter/outbound/direct.go
a='	packetDialer := dialer.NewDialer(d.DialOptions()...)'
n=$(grep -Fxc "$a" "$f" || true)
[ "$n" = "1" ] || { echo "udp_nat: anchor found $n times in $f, expected 1" >&2; exit 1; }
sed -i 's|^\tpacketDialer := dialer\.NewDialer(d\.DialOptions()\.\.\.)$|\t// mihomo-proxy-ros core_patches/udp_nat\n\tif pc, err := d.sharedPacketConn(ctx, metadata); pc != nil \|\| err != nil {\n\t\treturn pc, err\n\t}\n&|' "$f"
grep -Fq 'd.sharedPacketConn(ctx, metadata)' "$f" || { echo "udp_nat: did not apply ($f)" >&2; exit 1; }
mkdir -p component/udpnat
cp "$dir"/udpnat.go "$dir"/readbuffer_*.go "$dir"/udpnat_test.go component/udpnat/
cp "$dir"/direct_udp_nat.go "$dir"/direct_udp_nat_test.go adapter/outbound/
echo "UDP: direct flows can share local ports (UDP_NAT)"
