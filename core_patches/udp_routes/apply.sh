#!/bin/sh
# UDP: у каждого адреса сокета свой маршрут. Апстрим проверяет правила на
# первом пакете сокета, и все следующие адреса идут туда же: сокет, который
# начал с адреса DIRECT, показывает настоящий IP и тем, кто должен идти через
# прокси, и проходит мимо REJECT (MetaCubeX/mihomo#3667). Теперь правила
# проверяются для каждого нового адреса; адреса одного прокси или одной
# группы идут общим потоком (full cone остаётся), остальные — своим.
#
# Код — в tunnel/udp_routes.go, в апстриме меняются:
#   - tunnel/tunnel.go: handleUDPConn отдаёт пакет в sendUDP; найденный
#     процесс сокета второй раз не ищется;
#   - tunnel/connection.go: handleUDPToLocal не трогает таблицу NAT, запись
#     живёт до последнего потока сокета;
#   - constant/metadata.go: поле UDPRoute;
#   - adapter/outbound/vless.go, vmess.go: GlobalID XUDP считается и по
#     маршруту, иначе два потока сокета на одном сервере отбирают сессию
#     друг у друга.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
dir=$(dirname "$0")
t=tunnel/tunnel.go
c=tunnel/connection.go
m=constant/metadata.go
one() { # file anchor name
  n=$(grep -Fxc "$2" "$1" || true)
  [ "$n" = "1" ] || { echo "udp_routes: anchor $3 found $n times in $1, expected 1" >&2; exit 1; }
}

one "$t" '	sender, loaded := natTable.GetOrCreate(key, func() C.PacketSender {' getOrCreate
one "$t" '	sender.Send(packet) // nonblocking' send
one "$t" '		attemptProcessLookup = metadata.Type != C.INNER' processLookup
one "$c" 'func handleUDPToLocal(writeBack C.WriteBack, pc C.PacketConn, sender C.PacketSender, key string, oAddrPort netip.AddrPort) {' toLocal
one "$c" '		closeAllLocalCoon(key)' closeLocal
one "$c" '		natTable.Delete(key)' delete
one "$m" '	RawDstAddr net.Addr `json:"-"`' rawDst

# от key := packet.Key() до sender.Send(packet) — в udp_routes.go
[ "$(grep -A1 -Fx '	key := packet.Key()' "$t" | tail -n1)" = '	sender, loaded := natTable.GetOrCreate(key, func() C.PacketSender {' ] \
  || { echo "udp_routes: handleUDPConn changed upstream ($t)" >&2; exit 1; }
sed -i '/^	key := packet\.Key()$/,/^	sender\.Send(packet) \/\/ nonblocking$/c\
	sendUDP(packet) // nonblocking (mihomo-proxy-ros core_patches/udp_routes)' "$t"
sed -i 's|^		attemptProcessLookup = metadata.Type != C.INNER$|& \&\& metadata.ProcessPath == ""|' "$t"
sed -i \
  -e 's|sender C.PacketSender, key string, oAddrPort netip.AddrPort) {$|sender C.PacketSender, oAddrPort netip.AddrPort) {|' \
  -e '/^		closeAllLocalCoon(key)$/d' \
  -e '/^		natTable\.Delete(key)$/d' "$c"
sed -i 's|^	RawDstAddr net.Addr `json:"-"`$|&\n	// UDPRoute is the outbound or group a UDP flow was matched to: one client\n	// socket has a flow for each.\n	UDPRoute string `json:"-"`|' "$m"

for f in adapter/outbound/vless.go adapter/outbound/vmess.go; do
  n=$(grep -Fc 'utils.GlobalID(metadata.SourceAddress())' "$f" || true)
  [ "$n" = "1" ] || { echo "udp_routes: GlobalID found $n times in $f, expected 1" >&2; exit 1; }
  sed -i 's/utils\.GlobalID(metadata\.SourceAddress())/utils.GlobalID(metadata.SourceAddress() + " " + metadata.UDPRoute)/' "$f"
done
# у grep в Alpine нет --include
if find . -name '*.go' -exec grep -n 'GlobalID(metadata\.SourceAddress())' {} + | grep . ; then
  echo "udp_routes: a GlobalID without the route" >&2; exit 1
fi

cp "$dir"/udp_routes.go "$dir"/udp_routes_test.go tunnel/
gofmt -l tunnel constant/metadata.go | { ! grep .; } || { echo "udp_routes: not formatted" >&2; exit 1; }
echo "UDP: every destination of a socket goes by its own route"
