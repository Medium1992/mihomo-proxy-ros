//go:build go1.22

package gun

import (
	"context"
	"io"
	"net"
	stdhttp "net/http"
	"net/http/httptest"
	"testing"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/h2c"
)

// The application has sent everything and waits: the server sees the end of
// the upload, and its answer comes whole after that.
func TestBrokenTunnelsGunHalfClose(t *testing.T) {
	server := httptest.NewServer(h2c.NewHandler(stdhttp.HandlerFunc(func(w stdhttp.ResponseWriter, r *stdhttp.Request) {
		w.WriteHeader(stdhttp.StatusOK)
		w.(stdhttp.Flusher).Flush()
		upload, err := io.ReadAll(r.Body)
		if err != nil {
			return
		}
		time.Sleep(50 * time.Millisecond)
		_, _ = w.Write(upload) // frames as they came
	}), &http2.Server{}))
	defer server.Close()
	transport := NewTransport(func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}, nil, &Config{Host: "h.test"})
	defer transport.Close()
	conn, err := transport.Dial()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err = conn.Write([]byte("all of it")); err != nil {
		t.Fatal(err)
	}
	if err = conn.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(conn)
	if err != nil || string(got) != "all of it" {
		t.Fatalf("%q, %v", got, err)
	}
}
