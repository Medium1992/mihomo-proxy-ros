package xhttp

import (
	"context"
	"net"
	"net/http/httptest"
	"runtime"
	"testing"
	"time"

	stdhttp "net/http"

	"github.com/metacubex/http"
	"golang.org/x/net/http2"
	"golang.org/x/net/http2/h2c"
)

// A closed connection is let go at once, not once the PING it was to send
// after a silence is due.
func TestIdleTimerLetsTheConnectionGo(t *testing.T) {
	server := httptest.NewServer(h2c.NewHandler(stdhttp.HandlerFunc(func(stdhttp.ResponseWriter, *stdhttp.Request) {}), &http2.Server{}))
	defer server.Close()
	gone := make(chan struct{})
	func() {
		transport := NewTransport(
			func(ctx context.Context) (net.Conn, error) {
				conn, err := new(net.Dialer).DialContext(ctx, "tcp", server.Listener.Addr().String())
				if err != nil {
					return nil, err
				}
				held := &struct{ net.Conn }{conn}
				runtime.SetFinalizer(held, func(any) { close(gone) })
				return held, nil
			},
			func(_ context.Context, conn net.Conn, _ bool) (net.Conn, error) { return conn, nil },
			nil, nil, time.Hour, 0)
		request, _ := http.NewRequest("GET", "https://h.test/", nil)
		response, err := transport.RoundTrip(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		transport.(*http.Transport).CloseIdleConnections()
	}()
	for start := time.Now(); time.Since(start) < 10*time.Second; time.Sleep(20 * time.Millisecond) {
		runtime.GC()
		select {
		case <-gone:
			return
		default:
		}
	}
	t.Error("the closed connection is still held after 10 s")
}
