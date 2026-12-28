#!/bin/sh
# Соединение uTLS после hello ведёт себя как у браузера, чей отпечаток задан в
# client-fingerprint, и в REALITY, и в обычном TLS. По образцу Xray-core
# v26.12.22:
#
# 1. Записи до 16 КиБ с первой же. Go начинает с размера сегмента и растёт до
#    полной записи, браузеры так не делают (XTLS/Xray-core#7661).
# 2. Семейство Chromium закрывает соединение одним FIN, без close_notify
#    (XTLS/Xray-core#7661). Firefox и остальные его шлют, у них всё по-прежнему.
# 3. В hello с одним http/1.1 (WebSocket, HTTPUpgrade) нет ALPS: договариваться
#    о настройках h2 там не о чем (XTLS/Xray-core#7539).
# 4. XHTTP по h2 с отпечатком Firefox шлёт PING через 58 секунд тишины
#    (XTLS/Xray-core#7733), а не через 45, как Chrome. h-keep-alive-period,
#    если задан, важнее.
#
# Нужен uTLS из core_patches/utls (SetBareClose). Код — utls_conn.go в
# component/tls и xhttp_ping.go в adapter/outbound. Запуск из корня исходников
# mihomo.
set -eu
dir=$(dirname "$0")
utls=component/tls/utls.go
reality=component/tls/reality.go
vless=adapter/outbound/vless.go

count() { # n file anchor
  n=$(grep -Fc "$3" "$2" || true)
  [ "$n" = "$1" ] || { echo "utls_conn: \"$3\" found $n times in $2, expected $1" >&2; exit 1; }
}

count 1 "$utls" '	return utls.UClient(c, config, fingerprint)'
count 1 "$reality" 'uConn := utls.UClient(conn, uConfig, fingerprint)'
count 1 "$vless" '				hKeepAlivePeriod,'
count 1 "$vless" '					downloadHKeepAlivePeriod,'

cp "$dir"/utls_conn*.go component/tls/
cp "$dir"/xhttp_ping*.go adapter/outbound/
sed -i \
  -e 's|^\treturn utls\.UClient(c, config, fingerprint)$|\treturn utlsConn(c, config, fingerprint)|' \
  -e '/^func BuildWebsocketHandshakeState(/,/^}$/s|^\t// Rebuild the client hello$|\tc.Extensions = withoutALPS(c.Extensions)\n&|' "$utls"
sed -i 's|uConn := utls\.UClient(conn, uConfig, fingerprint)|uConn := utlsConn(conn, uConfig, fingerprint)|' "$reality"
sed -i \
  -e 's|^\t\t\t\thKeepAlivePeriod,$|\t\t\t\txhttpPingPeriod(hKeepAlivePeriod, v.option.ALPN, v.option.TLS, v.option.ClientFingerprint),|' \
  -e 's|^\t\t\t\t\tdownloadHKeepAlivePeriod,$|\t\t\t\t\txhttpPingPeriod(downloadHKeepAlivePeriod, downloadALPN, downloadTLS, downloadClientFingerprint),|' "$vless"
count 1 "$utls" '	return utlsConn(c, config, fingerprint)'
count 1 "$utls" '	c.Extensions = withoutALPS(c.Extensions)'
count 1 "$reality" 'uConn := utlsConn(conn, uConfig, fingerprint)'
count 1 "$vless" 'xhttpPingPeriod(hKeepAlivePeriod, v.option.ALPN, '
count 1 "$vless" 'xhttpPingPeriod(downloadHKeepAlivePeriod, downloadALPN, '
echo "uTLS connections: full records, a browser's close and PING, no ALPS for http/1.1"
