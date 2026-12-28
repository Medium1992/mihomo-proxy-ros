package outbound

import (
	"time"

	tlsC "github.com/metacubex/mihomo/component/tls"
)

// firefoxPing is after how much silence Firefox sends an HTTP/2 PING,
// network.http.http2.ping-threshold. Chrome's 45 seconds are the default of
// transport/xhttp.
var firefoxPing = 58 * time.Second

// xhttpPingPeriod is the keep-alive period of an XHTTP transport: configured,
// h-keep-alive-period, when it is set, and otherwise that of the browser whose
// hello the connections send. 0 leaves it to the transport.
func xhttpPingPeriod(configured time.Duration, alpn []string, tls bool, fingerprint string) time.Duration {
	if configured != 0 || !tls || len(alpn) == 1 && alpn[0] == "h3" { // QUIC has keep-alives of its own
		return configured
	}
	if id, ok := tlsC.GetFingerprint(fingerprint); ok && id.Client == "Firefox" {
		return firefoxPing
	}
	return 0
}
