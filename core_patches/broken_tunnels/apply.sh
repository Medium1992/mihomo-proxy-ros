#!/bin/sh
# Туннель переживает отказ сервера, а потерянный — сразу кончается.
#
# 1. Выгрузка XHTTP (packet-up и stream-up) — отдельный запрос, и об её сбое
#    узнавала только следующая запись: приложение, пославшее запрос и ждущее
#    ответа, висело до своего тайм-аута. Теперь чтения кончаются с
#    ошибкой выгрузки, дочитав то, что уже пришло (upload_fail.go). Статус
#    ошибки действует сразу, не дожидаясь конца тела ответа.
#    Запись, которая не удалась, закрывала туннель любого транспорта вместе с
#    ответом, ещё не отданным приложению: сервер, чья цель ответила и ушла,
#    остаток выгрузки не берёт. Теперь ответ дочитывается (relay_tunnel.go).
# 2. Тело stream-one, stream-up и gRPC — поток, net/http его не перематывает.
#    Запрос, который сервер отверг не обслужив (GOAWAY после keepalive_requests
#    или простоя, REFUSED_STREAM), терялся вместе с туннелем. Теперь до начала
#    ответа держится начало тела, не больше 128 КиБ на туннель и 4 МиБ на всё
#    ядро, и net/http шлёт запрос снова на другом соединении (replay.go).
# 3. VLESS encryption: сервер, забывший билет 0-RTT (перезапуск, срок), ничего
#    из запроса не обработал, и тот терялся. Теперь он идёт ещё раз, с полным
#    рукопожатием, по образцу XTLS/Xray-core#7693 (encryption_replay.go).
# 4. Приложение, которое всё отправило и закрыло свою сторону, ждёт ответа. У
#    gRPC, XHTTP stream-one и stream-up и VLESS encryption не было CloseWrite,
#    и копирование закрывало туннель целиком вместе с ответом. Теперь
#    кончается только отправка (half_close.go, *_half_close.go). В packet-up
#    сказать серверу, что данных больше нет, нечем, там всё по-старому.
#
# Ставится после xhttp_dial и vless_ticket. Запуск из корня исходников mihomo.
set -eu
dir=$(dirname "$0")

count() { # n file anchor
  n=$(grep -Fc "$3" "$2" || true)
  [ "$n" = "$1" ] || { echo "broken_tunnels: \"$3\" found $n times in $2, expected $1" >&2; exit 1; }
}

xc=transport/xhttp/client.go
gun=transport/gun/gun.go
client=transport/vless/encryption/client.go
common=transport/vless/encryption/common.go
vless=adapter/outbound/vless.go
relay=tunnel/connection.go

count 1 "$xc" '	flushErr             error'
count 1 "$xc" '		c.flushErr = err'
count 3 "$xc" '	conn.reader = wrc'
count 3 "$xc" '	wrc := NewWaitReadCloser()'
count 1 "$xc" '		resp, err := transport.RoundTrip(req)'
count 1 "$xc" '		resp, err := uploadTransport.RoundTrip(uploadReq)'
count 1 "$xc" '			_ = pw.CloseWithError(err)'
count 1 "$xc" '			_ = pw.CloseWithError(fmt.Errorf("xhttp stream-up upload bad status: %s", resp.Status))'
count 2 "$xc" '	_, _ = io.Copy(io.Discard, resp.Body)'
count 1 "$gun" 'response, err := t.transport.RoundTrip(request)'
count 1 "$relay" '	N.Relay(inbound, outbound)'
count 1 common/net/sing.go 'func closeWrite(writer io.Closer) error {'
count 1 "$client" 'func (i *ClientInstance) Handshake(conn net.Conn) (*CommonConn, error) {'
count 1 "$client" '	if i.Seconds > 0 {'
count 1 "$common" 'func (c *CommonConn) Write(b []byte) (int, error) {'
count 1 "$common" '	PeerPadding []byte'
count 1 "$common" 'if xorConn, ok := c.Conn.(*XorConn); ok {'
count 1 "$common" '			return 0, errors.New("new handshake needed")'
count 1 "$common" '	c.Client = nil'
count 1 "$vless" 'c, err = v.encryption.Handshake(c)'
count 1 "$vless" 'func (v *Vless) streamConnContext(ctx context.Context, c net.Conn, metadata *C.Metadata) (conn net.Conn, err error) {'

mkdir -p common/replay
cp "$dir"/replay*.go common/replay/
cp "$dir"/upload_fail*.go transport/xhttp/
cp "$dir"/relay_tunnel*.go common/net/
sed -i 's|^\tN\.Relay(inbound, outbound)$|\tN.RelayTunnel(inbound, outbound)|' "$relay"
count 1 "$relay" '	N.RelayTunnel(inbound, outbound)'
cp "$dir"/encryption_*.go transport/vless/encryption/
cp "$dir"/vless_redial*.go adapter/outbound/
cp "$dir"/inbound_stale_ticket_test.go listener/inbound/
cp "$dir"/gun_*.go transport/gun/
cp "$dir"/half_close*.go transport/xhttp/

# Сбой выгрузки: packet-up и stream-up.
sed -i \
  -e 's|^\tflushErr             error$|&\n\tonFail               func(error) // the download hears of it, see upload_fail.go|' \
  -e 's|^\t\tc\.flushErr = err$|&\n\t\tif c.onFail != nil {\n\t\t\tc.onFail(err)\n\t\t}|' \
  -e '/^func (c \*PacketUpWriter) write(/,/^}$/s|^\t_, _ = io\.Copy(io\.Discard, resp\.Body)$|\tdrainAccepted(resp, http.StatusOK)|' \
  -e '/^func (c \*Client) DialStreamUp(/,/^}$/{
        s|^\t\t_, _ = io\.Copy(io\.Discard, resp\.Body)$|\t\tdrainAccepted(resp, 299)|
        s|^\twrc := NewWaitReadCloser()$|&\n\twatch := newUploadWatch(wrc)|
        s|^\t\t\t_ = pw\.CloseWithError(err)$|&\n\t\t\twatch.fail(err)|
        s|^\t\t\t_ = pw\.CloseWithError(\(fmt\.Errorf("xhttp stream-up upload bad status: %s", resp\.Status)\))$|\t\t\terr = \1\n\t\t\t_ = pw.CloseWithError(err)\n\t\t\twatch.fail(err)|
        s|^\tconn\.reader = wrc$|\tconn.reader = watch|
      }' \
  -e '/^func (c \*Client) DialPacketUp(/,/^}$/{
        s|^\twrc := NewWaitReadCloser()$|&\n\twatch := newUploadWatch(wrc)\n\twriter.onFail = watch.fail|
        s|^\tconn\.reader = wrc$|\tconn.reader = watch|
      }' "$xc"
# Повтор начала выгрузки: stream-one, stream-up, gRPC.
sed -i \
  -e 's|^\t\tresp, err := transport\.RoundTrip(req)$|\t\tresp, err := replay.RoundTrip(transport, req)|' \
  -e 's|^\t\tresp, err := uploadTransport\.RoundTrip(uploadReq)$|\t\tresp, err := replay.RoundTrip(uploadTransport, uploadReq)|' \
  -e 's|^\t"github.com/metacubex/mihomo/common/httputils"$|&\n\t"github.com/metacubex/mihomo/common/replay"|' "$xc"
sed -i \
  -e 's|response, err := t\.transport\.RoundTrip(request)|response, err := replay.RoundTrip(t.transport, request)|' \
  -e 's|^\t"github.com/metacubex/mihomo/common/pool"$|&\n\t"github.com/metacubex/mihomo/common/replay"|' "$gun"
count 2 "$xc" 'watch.fail(err)'
count 1 "$xc" 'writer.onFail = watch.fail'
count 1 "$xc" 'c.onFail(err)'
count 1 "$xc" '	drainAccepted(resp, http.StatusOK)'
count 1 "$xc" '		drainAccepted(resp, 299)'
count 2 "$xc" '	conn.reader = watch'
count 1 "$xc" 'replay.RoundTrip(transport, req)'
count 1 "$xc" 'replay.RoundTrip(uploadTransport, uploadReq)'
count 1 "$gun" 'replay.RoundTrip(t.transport, request)'

# Пакет packet-up — готовые байты, и отвергнутый net/http шлёт снова сам, если
# тело можно перемотать. Ту же строку ставит xhttp_dial, когда он включён.
cfg=transport/xhttp/config.go
getbody='request.GetBody = func() (io.ReadCloser, error) { return io.NopCloser(bytes.NewReader(data)), nil }'
if ! grep -Fq "$getbody" "$cfg"; then
  count 1 "$cfg" 'request.ContentLength = int64(len(data))'
  sed -i "s|^\(\t*\)request\.ContentLength = int64(len(data))\$|&\n\1$getbody|" "$cfg"
fi
count 1 "$cfg" "$getbody"

# Билет 0-RTT, которого сервер не знает.
sed -i \
  -e 's|^func (i \*ClientInstance) Handshake(conn net\.Conn) (\*CommonConn, error) {$|func (i *ClientInstance) handshake(conn net.Conn, full bool) (*CommonConn, error) {|' \
  -e 's|^\tif i\.Seconds > 0 {$|\tif i.Seconds > 0 \&\& !full {|' "$client"
sed -i \
  -e 's|^func (c \*CommonConn) Write(b \[\]byte) (int, error) {$|func (c *CommonConn) write(b []byte) (int, error) {|' \
  -e 's|^\tPeerPadding \[\]byte$|&\n\tzero        *zeroRTT // see encryption_replay.go|' \
  -e 's|if xorConn, ok := c\.Conn\.(\*XorConn); ok {|if xorConn, ok := c.xorConn(); ok {|' \
  -e 's|^\t\t\treturn 0, errors\.New("new handshake needed")$|\t\t\tif c.zero != nil \&\& c.zero.again(c, c.Client) {\n\t\t\t\treturn c.Read(b)\n\t\t\t}\n&|' \
  -e 's|^\tc\.Client = nil$|&\n\tif c.zero != nil {\n\t\tc.zero.accepted()\n\t}|' "$common"
sed -i \
  -e 's|c, err = v\.encryption\.Handshake(c)|c, err = v.encryption.HandshakeRedial(c, v.redialTransport)|' \
  -e 's|^func (v \*Vless) streamConnContext(.*{$|&\n\tif metadata == nil { // the transport alone, see vless_redial.go\n\t\treturn c, nil\n\t}|' "$vless"
count 1 "$client" 'func (i *ClientInstance) handshake(conn net.Conn, full bool) (*CommonConn, error) {'
count 1 "$client" 'if i.Seconds > 0 && !full {'
count 1 "$common" 'func (c *CommonConn) write(b []byte) (int, error) {'
count 1 "$common" 'zero        *zeroRTT'
count 1 "$common" 'c.xorConn(); ok {'
count 1 "$common" 'c.zero.again(c, c.Client)'
count 1 "$common" 'c.zero.accepted()'
count 1 "$vless" 'v.encryption.HandshakeRedial(c, v.redialTransport)'
count 1 "$vless" 'if metadata == nil { // the transport alone'
echo "Broken tunnels: a refused upload goes again, a failed one ends the tunnel, a stale 0-RTT ticket costs no request"
