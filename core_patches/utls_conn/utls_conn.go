package tls

// What a uTLS connection does after its hello as the browser of its
// fingerprint, over REALITY and ordinary TLS alike, see core_patches/
// utls_conn. Xray-core v26.12.22 does the same.

import (
	"net"

	utls "github.com/metacubex/utls"
	"golang.org/x/exp/slices"
)

// utlsConn is utls.UClient whose records are of up to 16 KiB from the first
// one (Go's dynamic sizing starts at a segment and grows, no browser's does)
// and whose close is the browser's: Chromium's is the socket's FIN alone,
// Firefox and the others send close_notify before it. config is the
// connection's own.
func utlsConn(c net.Conn, config *utls.Config, fingerprint UClientHelloID) *UConn {
	config.DynamicRecordSizingDisabled = true
	uConn := utls.UClient(c, config, fingerprint)
	switch fingerprint.Client {
	case "Chrome", "Edge", "360Browser", "QQBrowser":
		uConn.SetBareClose(true)
	}
	return uConn
}

// withoutALPS drops application_settings, both of its code points, from the
// extensions of a hello that offers http/1.1 alone: a browser has no settings
// of h2 to agree on there.
func withoutALPS(extensions []utls.TLSExtension) []utls.TLSExtension {
	return slices.DeleteFunc(extensions, func(extension utls.TLSExtension) bool {
		switch extension.(type) {
		case *utls.ApplicationSettingsExtension, *utls.ApplicationSettingsExtensionNew:
			return true
		}
		return false
	})
}
