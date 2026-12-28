//go:build go1.21

package tls

import (
	"crypto/tls"
	"io"
	"net"
	"net/http/httptest"
	"sync"
	"syscall"
	"testing"

	utls "github.com/metacubex/utls"
)

// wireRecords is the lengths of the application data records written to a
// connection, header included.
type wireRecords struct {
	net.Conn
	mu   sync.Mutex
	head []byte
	left int
	data []int
}

func (c *wireRecords) CloseWrite() error { return c.Conn.(*net.TCPConn).CloseWrite() }

func (c *wireRecords) SyscallConn() (syscall.RawConn, error) {
	return c.Conn.(*net.TCPConn).SyscallConn()
}

// tunnelConn is a connection through another proxy: it can be shut halfway,
// but is no socket.
type tunnelConn struct {
	net.Conn
	wire *wireRecords
	shut bool
}

func (c *tunnelConn) CloseWrite() error { c.shut = true; return c.wire.CloseWrite() }

// Inside another proxy's tunnel the end of an upload is the alert's to tell:
// a FIN there may end the tunnel and the answer with it.
func TestUTLSConnHalfCloseInTunnel(t *testing.T) {
	cert := httptest.NewUnstartedServer(nil)
	cert.StartTLS()
	defer cert.Close()
	listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: cert.TLS.Certificates})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		if _, err := io.Copy(io.Discard, conn); err == nil {
			conn.Write([]byte("answer"))
		}
	}()
	conn, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	wire := &wireRecords{Conn: conn}
	tunnel := &tunnelConn{Conn: wire, wire: wire}
	id, _ := GetFingerprint("chrome")
	uConn := UClient(tunnel, &utls.Config{ServerName: "example.com", InsecureSkipVerify: true}, id)
	defer uConn.Close()
	if _, err := uConn.Write([]byte("request")); err != nil {
		t.Fatal(err)
	}
	before := len(wire.data)
	if err := uConn.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if tunnel.shut || len(wire.data) != before+1 {
		t.Errorf("the tunnel was shut: %v, records of the half-close: %v", tunnel.shut, wire.data[before:])
	}
	if answer, err := io.ReadAll(uConn); err != nil || string(answer) != "answer" {
		t.Errorf("%q, %v after the end of the upload", answer, err)
	}
}

func (c *wireRecords) Write(b []byte) (int, error) {
	c.mu.Lock()
	for p := b; len(p) > 0; {
		if c.left > 0 {
			n := min(c.left, len(p))
			c.left -= n
			p = p[n:]
			continue
		}
		c.head = append(c.head, p[0])
		p = p[1:]
		if len(c.head) == 5 {
			c.left = int(c.head[3])<<8 | int(c.head[4])
			if c.head[0] == 0x17 {
				c.data = append(c.data, c.left+5)
			}
			c.head = c.head[:0]
		}
	}
	c.mu.Unlock()
	return c.Conn.Write(b)
}

func TestUTLSConnRecordsAndClose(t *testing.T) {
	cert := httptest.NewUnstartedServer(nil)
	cert.StartTLS()
	defer cert.Close()
	for _, c := range []struct {
		fingerprint string
		alert       bool
	}{{"chrome", false}, {"edge", false}, {"360", false}, {"firefox", true}, {"safari", true}} {
		listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: cert.TLS.Certificates, MinVersion: tls.VersionTLS12})
		if err != nil {
			t.Fatal(err)
		}
		ended := make(chan error, 1)
		go func() {
			conn, err := listener.Accept()
			if err == nil {
				if _, err = io.Copy(io.Discard, conn); err == nil {
					_, err = conn.Write([]byte("answer"))
				}
				conn.Close()
			}
			ended <- err
		}()
		conn, err := net.Dial("tcp", listener.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		wire := &wireRecords{Conn: conn}
		id, _ := GetFingerprint(c.fingerprint)
		uConn := UClient(wire, &utls.Config{ServerName: "example.com", InsecureSkipVerify: true}, id)
		if err := uConn.Handshake(); err != nil {
			t.Fatal(c.fingerprint, err)
		}
		tls13 := uConn.ConnectionState().Version == utls.VersionTLS13
		wire.data = nil
		if _, err := uConn.Write(make([]byte, 64<<10)); err != nil {
			t.Fatal(err)
		}
		if len(wire.data) != 4 || wire.data[0] < 16<<10 {
			t.Errorf("%s: 64 KiB went in records %v, want 4 full ones", c.fingerprint, wire.data)
		}
		// the end of the upload is told, and the answer to it comes
		if err := uConn.CloseWrite(); err != nil {
			t.Fatal(c.fingerprint, err)
		}
		if _, err := uConn.Write([]byte("x")); err == nil {
			t.Errorf("%s: a write past the end went out", c.fingerprint)
		}
		if answer, err := io.ReadAll(uConn); err != nil || string(answer) != "answer" {
			t.Errorf("%s: %q, %v after the end of the upload", c.fingerprint, answer, err)
		}
		uConn.Close()
		if tls13 && (len(wire.data) == 5) != c.alert {
			t.Errorf("%s: records %v, close_notify wanted: %v", c.fingerprint, wire.data, c.alert)
		}
		// the server reads all the data to its end either way
		if err := <-ended; err != nil {
			t.Errorf("%s: the server's read ended with %v", c.fingerprint, err)
		}
		listener.Close()
	}
}

func TestUTLSConnWebsocketHelloHasNoALPS(t *testing.T) {
	for _, fingerprint := range []string{"chrome", "edge", "firefox", "chrome120", "chrome_pq"} {
		id, _ := GetFingerprint(fingerprint)
		for _, ws := range []bool{true, false} {
			config := &utls.Config{ServerName: "example.com"}
			uConn := UClient(nil, config, id)
			var err error
			if ws {
				err = BuildWebsocketHandshakeState(uConn, config)
			} else {
				err = uConn.BuildHandshakeState()
			}
			if err != nil {
				t.Fatal(fingerprint, err)
			}
			alps := len(withoutALPS(append([]utls.TLSExtension(nil), uConn.Extensions...))) != len(uConn.Extensions)
			if want := !ws && id.Client != "Firefox"; alps != want {
				t.Errorf("%s, WebSocket %v: ALPS %v, want %v", fingerprint, ws, alps, want)
			}
			// what goes on the wire is the hello built from them
			spec, err := (&utls.Fingerprinter{AllowBluntMimicry: true}).FingerprintClientHello(helloRecord(uConn.HandshakeState.Hello.Raw))
			if err != nil {
				t.Fatal(fingerprint, err)
			}
			if onWire := len(withoutALPS(append([]utls.TLSExtension(nil), spec.Extensions...))) != len(spec.Extensions); onWire != alps {
				t.Errorf("%s, WebSocket %v: ALPS on the wire %v, in the extensions %v", fingerprint, ws, onWire, alps)
			}
		}
	}
}

func helloRecord(hello []byte) []byte {
	return append([]byte{0x16, 3, 1, byte(len(hello) >> 8), byte(len(hello))}, hello...)
}
