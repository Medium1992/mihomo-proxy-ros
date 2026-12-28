//go:build go1.22

package gun

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/http/http2"
	"github.com/metacubex/http/http2/hpack"
)

// A gRPC tunnel whose stream the server refuses, with a GOAWAY of nginx's
// keepalive_requests or with REFUSED_STREAM, goes on another connection.
func TestBrokenTunnelsGun(t *testing.T) {
	for _, refuse := range []bool{false, true} {
		t.Run(fmt.Sprintf("refused stream=%v", refuse), func(t *testing.T) {
			var conns, refused atomic.Int32
			ln, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer ln.Close()
			go func() {
				for {
					c, err := ln.Accept()
					if err != nil {
						return
					}
					conns.Add(1)
					go echoGun(c, 5, refuse, &refused)
				}
			}()
			transport := NewTransport(func(ctx context.Context, network, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, ln.Addr().String())
			}, nil, &Config{Host: "h.test"})
			defer transport.Close()
			for i := range 20 {
				conn, err := transport.Dial()
				if err != nil {
					t.Fatal(err)
				}
				conn.SetDeadline(time.Now().Add(10 * time.Second))
				want := fmt.Sprintf("request %d", i)
				if _, err = conn.Write([]byte(want)); err != nil {
					t.Fatalf("tunnel %d: write: %v", i, err)
				}
				got := make([]byte, len(want))
				if _, err = io.ReadFull(conn, got); err != nil || string(got) != want {
					t.Fatalf("tunnel %d: %q, %v (%d connections)", i, got, err, conns.Load())
				}
				conn.Close()
			}
			if refused.Load() < 3 {
				t.Errorf("%d streams refused: the test met no limit", refused.Load())
			}
		})
	}
}

// echoGun serves so many streams of a connection, then refuses.
func echoGun(c net.Conn, limit int, refuse bool, refused *atomic.Int32) {
	defer c.Close()
	io.ReadFull(c, make([]byte, len(http2.ClientPreface)))
	fr := http2.NewFramer(c, c)
	fr.WriteSettings()
	served, last := 0, uint32(0)
	for {
		f, err := fr.ReadFrame()
		if err != nil {
			return
		}
		switch f := f.(type) {
		case *http2.SettingsFrame:
			if !f.IsAck() {
				fr.WriteSettingsAck()
			}
		case *http2.HeadersFrame:
			served++
			if refuse && served%limit == 0 {
				refused.Add(1)
				fr.WriteRSTStream(f.StreamID, http2.ErrCodeRefusedStream)
				continue
			}
			if !refuse && served > limit {
				if served == limit+1 {
					refused.Add(1)
					fr.WriteGoAway(last, http2.ErrCodeNo, nil)
				}
				continue
			}
			last = f.StreamID
			var b bytes.Buffer
			hpack.NewEncoder(&b).WriteField(hpack.HeaderField{Name: ":status", Value: "200"})
			fr.WriteHeaders(http2.HeadersFrameParam{StreamID: f.StreamID, BlockFragment: b.Bytes(), EndHeaders: true})
		case *http2.DataFrame:
			if f.StreamID <= last && len(f.Data()) > 0 {
				fr.WriteData(f.StreamID, false, f.Data())
			}
		}
	}
}
