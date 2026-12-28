package xhttp

import (
	"bytes"
	"context"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/http"
	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// A body closed twice returns the connection's credit for what it held once:
// the relay and the tunnel both close it, and a server given more than it has
// sent may end the connection with FLOW_CONTROL_ERROR.
func TestBodyCreditReturnsOnce(t *testing.T) {
	const sent = 48 << 10
	client, server := net.Pipe()
	var credit atomic.Int64 // of the connection, past what the client opens it with
	opened, answered := make(chan struct{}), make(chan struct{})
	go func() {
		io.ReadFull(server, make([]byte, len(http2.ClientPreface)))
		framer := http2.NewFramer(server, server)
		out := make(chan func(), 64)
		defer close(out)
		go func() { // the client writes while it is written to
			for write := range out {
				write()
			}
		}()
		out <- func() { framer.WriteSettings() }
		for {
			frame, err := framer.ReadFrame()
			if err != nil {
				return
			}
			switch frame := frame.(type) {
			case *http2.SettingsFrame:
				if !frame.IsAck() {
					out <- func() { framer.WriteSettingsAck() }
				}
			case *http2.WindowUpdateFrame:
				select {
				case <-opened:
					if frame.StreamID == 0 {
						credit.Add(int64(frame.Increment))
					}
				default:
				}
			case *http2.HeadersFrame:
				close(opened)
				stream := frame.StreamID
				out <- func() {
					var block bytes.Buffer
					hpack.NewEncoder(&block).WriteField(hpack.HeaderField{Name: ":status", Value: "200"})
					framer.WriteHeaders(http2.HeadersFrameParam{StreamID: stream, BlockFragment: block.Bytes(), EndHeaders: true})
					for i := 0; i < sent; i += 16 << 10 {
						framer.WriteData(stream, false, make([]byte, 16<<10))
					}
					framer.WritePing(false, [8]byte{1}) // answered once the DATA is in the body
				}
			case *http2.PingFrame:
				if frame.IsAck() {
					close(answered)
				}
			}
		}
	}()
	transport := NewTransport(
		func(context.Context) (net.Conn, error) { return client, nil },
		func(_ context.Context, conn net.Conn, _ bool) (net.Conn, error) { return conn, nil },
		nil, nil, 0, 0)
	defer client.Close()
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	request, _ := http.NewRequestWithContext(ctx, "GET", "https://h.test/", nil)
	response, err := transport.RoundTrip(request)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-answered:
	case <-ctx.Done():
		t.Fatal("the answer did not come")
	}
	response.Body.Close()
	response.Body.Close()
	for credit.Load() < sent && ctx.Err() == nil {
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(200 * time.Millisecond) // for the credit that must not come
	if got := credit.Load(); got != sent {
		t.Errorf("%d bytes of credit came back for %d", got, sent)
	}
}
