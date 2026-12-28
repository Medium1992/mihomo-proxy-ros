#!/bin/sh
# Гонки данных mihomo, которые показывает go test -race на сквозных тестах
# listener/inbound: Vision и AnyTLS.
#
# 1. Vision. Чтение и запись идут разом и смотрят на поля друг друга: где
#    кончился паддинг, перешла ли сторона на прямую передачу и что известно о
#    внутреннем TLS — его разбирают оба направления. Флаги становятся
#    атомарными, разбор уходит под замок (vision_shared.go), а запись решает по
#    снимку, взятому один раз на каждый write.
# 2. AnyTLS. Причину конца потока пишет чтение сессии, а читают Read и Write
#    потока (anytls_stream_err.go).
#
# Новое обращение апстрима к этим полям не соберётся: типы у них другие.
# Ставится после vision_records, но и без него. Запуск из корня исходников
# mihomo.
set -eu
dir=$(dirname "$0")
v=transport/vless/vision
c=$v/conn.go
s=transport/anytls/session/stream.go

count() { # n file anchor
  n=$(grep -Fc "$3" "$2" || true)
  [ "$n" = "$1" ] || { echo "data_races: \"$3\" found $n times in $2, expected $1" >&2; exit 1; }
}

count 1 "$v/filter.go" 'func (vc *Conn) FilterTLS(buffer []byte) (index int) {'
count 1 "$c" '		vc.FilterTLS(readBuffer.Bytes())'
count 1 "$c" '		vc.FilterTLS(buffer.Bytes())'
count 2 "$c" 'ApplyPadding(buffer, '
count 2 "$c" 'vc.writeOnceUserUUID != nil'
count 1 "$v/vision.go" '	var t reflect.Type'
count 2 "$s" 's.dieErr = '
for f in packetsToFilter isTLS isTLS12orAbove enableXTLS cipher remainingServerHello readProcess readFilterUUID readLastCommand writeFilterApplicationData writeDirect; do
  n=$(grep -Ec "^	$f +(int|bool|byte|uint16)\$" "$c" || true)
  [ "$n" = 1 ] || { echo "data_races: field $f found $n times in $c, expected 1" >&2; exit 1; }
done
for f in packetsToFilter readProcess readFilterUUID writeFilterApplicationData; do
  n=$(grep -Ec "^		$f: +(8|true),\$" "$v/vision.go" || true)
  [ "$n" = 1 ] || { echo "data_races: $f is set $n times in $v/vision.go, expected 1" >&2; exit 1; }
done

cp "$dir"/vision_shared*.go "$v/"
cp "$dir"/anytls_stream_err*.go transport/anytls/session/

sed -i 's|^func (vc \*Conn) FilterTLS(buffer \[\]byte) (index int) {$|func (vc *innerTLS) filterTLS(buffer []byte) (index int) {|' "$v/filter.go"
sed -E -i \
  -e '/^	(isTLS|isTLS12orAbove|enableXTLS|cipher|remainingServerHello) +(bool|uint16)$/d' \
  -e 's/^	packetsToFilter +int$/	filter   tlsFilter   \/\/ of both directions, see vision_shared.go\n	innerTLS             \/\/ what the last write knew of it\n	uuidSent atomic.Bool \/\/ writeOnceUserUUID is nil/' \
  -e 's/^	(readProcess|readFilterUUID|writeFilterApplicationData|writeDirect) +bool$/	\1 atomic.Bool/' \
  -e 's/^	readLastCommand +byte$/	readLastCommand sharedCommand/' \
  -e 's/vc\.(readProcess|readFilterUUID|writeFilterApplicationData|writeDirect|readLastCommand) = (.*)$/vc.\1.Store(\2)/' \
  -e 's/vc\.(readProcess|readFilterUUID|writeFilterApplicationData|writeDirect|readLastCommand)([^.A-Za-z])/vc.\1.Load()\2/g' \
  -e 's/vc\.(readProcess|readFilterUUID|writeFilterApplicationData|writeDirect|readLastCommand)$/vc.\1.Load()/' \
  -e 's/^		vc\.FilterTLS\(readBuffer\.Bytes\(\)\)$/		vc.filter.learn(readBuffer.Bytes())/' \
  -e 's/^		vc\.FilterTLS\(buffer\.Bytes\(\)\)$/		vc.innerTLS = vc.filter.learn(buffer.Bytes())/' \
  -e 's/^(	+)ApplyPadding\(buffer, .*$/&\n\1vc.uuidSent.Store(true)/' \
  -e 's/vc\.writeOnceUserUUID != nil/!vc.uuidSent.Load()/' \
  -e 's/^	"net"$/&\n	"sync\/atomic"/' \
  "$c"
sed -E -i \
  -e '/^		(packetsToFilter|readProcess|readFilterUUID|writeFilterApplicationData): +(8|true),$/d' \
  -e 's/^	var t reflect\.Type$/	c.start()\n&/' "$v/vision.go"
sed -E -i \
  -e 's/^	dieErr +error$/	dieErr  streamErr/' \
  -e 's/s\.dieErr = (.*)$/s.dieErr.Store(\1)/' \
  -e 's/s\.dieErr([^.A-Za-z])/s.dieErr.Load()\1/g' \
  -e 's/s\.dieErr$/s.dieErr.Load()/' "$s"

count 1 "$c" 'vc.innerTLS = vc.filter.learn(buffer.Bytes())'
count 1 "$c" 'vc.filter.learn(readBuffer.Bytes())'
count 2 "$c" 'vc.uuidSent.Store(true)'
count 2 "$c" '!vc.uuidSent.Load()'
count 2 "$s" 's.dieErr.Store('
echo "Data races of Vision and AnyTLS: fixed"
