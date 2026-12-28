//go:build go1.21

package outbound

import (
	"bytes"
	"context"
	"crypto/tls"
	"io"
	"net"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// pingServer takes HTTP/2 over TLS, answers every request with an open 200 and
// counts the PINGs.
func pingServer(t *testing.T) (port int, requests, pings *atomic.Int64) {
	cert := httptest.NewUnstartedServer(nil)
	cert.StartTLS()
	t.Cleanup(cert.Close)
	listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: cert.TLS.Certificates, NextProtos: []string{"h2"}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	requests, pings = new(atomic.Int64), new(atomic.Int64)
	serve := func(conn net.Conn) {
		defer conn.Close()
		if _, err := io.ReadFull(conn, make([]byte, len(http2.ClientPreface))); err != nil {
			return
		}
		framer := http2.NewFramer(conn, conn)
		framer.WriteSettings()
		for {
			frame, err := framer.ReadFrame()
			if err != nil {
				return
			}
			switch frame := frame.(type) {
			case *http2.SettingsFrame:
				if !frame.IsAck() {
					framer.WriteSettingsAck()
				}
			case *http2.HeadersFrame:
				var block bytes.Buffer
				hpack.NewEncoder(&block).WriteField(hpack.HeaderField{Name: ":status", Value: "200"})
				framer.WriteHeaders(http2.HeadersFrameParam{StreamID: frame.StreamID, BlockFragment: block.Bytes(), EndHeaders: true})
				requests.Add(1)
			case *http2.PingFrame:
				if !frame.IsAck() {
					pings.Add(1)
					framer.WritePing(true, frame.Data)
				}
			}
		}
	}
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go serve(conn)
		}
	}()
	return listener.Addr().(*net.TCPAddr).Port, requests, pings
}

// A silent XHTTP connection sends its PING when Firefox does under Firefox's
// hello alone, and when h-keep-alive-period says so where it is set.
func TestXHTTPPingsAsTheBrowser(t *testing.T) {
	period := firefoxPing
	firefoxPing = 200 * time.Millisecond
	defer func() { firefoxPing = period }()
	str := func(s string) *string { return &s }
	for _, c := range []struct {
		name, up string
		set      int
		down     *string
		pings    [2]bool // on the connections of the upload and the download
	}{
		{"firefox", "firefox", 0, nil, [2]bool{true, true}},
		{"chrome", "chrome", 0, nil, [2]bool{false, false}},
		{"no fingerprint", "", 0, nil, [2]bool{false, false}},
		{"firefox, 20 s set", "firefox", 20, nil, [2]bool{false, false}},
		{"firefox, no PINGs set", "firefox", -1, nil, [2]bool{false, false}},
		{"chrome up, firefox down", "chrome", 0, str("firefox"), [2]bool{false, true}},
		{"firefox up, chrome down", "firefox", 0, str("chrome"), [2]bool{true, false}},
	} {
		t.Run(c.name, func(t *testing.T) {
			upPort, upRequests, upPings := pingServer(t)
			downPort, downRequests, downPings := pingServer(t)
			v, err := NewVless(VlessOption{
				Name: "test", Server: "127.0.0.1", Port: upPort, UUID: "b831381d-6324-4d53-ad4f-8cda48b30811",
				TLS: true, SkipCertVerify: true, ClientFingerprint: c.up, Network: "xhttp",
				XHTTPOpts: XHTTPOptions{Path: "/", Mode: "stream-up", ReuseSettings: &XHTTPReuseSettings{HKeepAlivePeriod: c.set},
					DownloadSettings: &XHTTPDownloadSettings{Port: &downPort, ClientFingerprint: c.down}},
			})
			if err != nil {
				t.Fatal(err)
			}
			defer v.Close()
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			conn, err := v.DialContext(ctx, &C.Metadata{NetWork: C.TCP, Host: "example.com", DstPort: 80})
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			go conn.Write([]byte("request"))
			for upRequests.Load() == 0 || downRequests.Load() == 0 {
				if ctx.Err() != nil {
					t.Fatalf("%d uploads and %d downloads came", upRequests.Load(), downRequests.Load())
				}
				time.Sleep(10 * time.Millisecond)
			}
			got := func() [2]bool { return [2]bool{upPings.Load() > 0, downPings.Load() > 0} }
			time.Sleep(time.Second) // for the PINGs that must not come
			for got() != c.pings && ctx.Err() == nil {
				time.Sleep(10 * time.Millisecond)
			}
			if got() != c.pings {
				t.Errorf("PINGs on the upload and the download: %v, want %v", got(), c.pings)
			}
		})
	}
}

func TestXHTTPPingPeriod(t *testing.T) {
	if firefoxPing != 58*time.Second {
		t.Errorf("Firefox's PING goes after %v", firefoxPing)
	}
	for _, c := range []struct {
		alpn        []string
		tls         bool
		fingerprint string
		want        time.Duration
	}{
		{nil, true, "firefox", firefoxPing}, {[]string{"h2"}, true, "firefox", firefoxPing}, {[]string{"h2", "http/1.1"}, true, "firefox", firefoxPing},
		{[]string{"h3"}, true, "firefox", 0}, {nil, false, "firefox", 0}, {nil, true, "safari", 0},
	} {
		if got := xhttpPingPeriod(0, c.alpn, c.tls, c.fingerprint); got != c.want {
			t.Errorf("ALPN %v, TLS %v, %s: %v, want %v", c.alpn, c.tls, c.fingerprint, got, c.want)
		}
	}
}
