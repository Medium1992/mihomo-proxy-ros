//go:build go1.22

package xhttp

import (
	"io"
	"testing"
)

type endOnly struct{ io.Writer }

func (endOnly) Close() error { return nil }

// The body of one request ends alone; packet-up, which has no end to send,
// and a server's Conn close whole.
func TestBrokenTunnelsXHTTPHalfClose(t *testing.T) {
	r, w := io.Pipe()
	down, _ := io.Pipe()
	c := &Conn{writer: w, reader: down}
	go func() { _, _ = c.Write([]byte("last")); _ = c.CloseWrite() }()
	if got, err := io.ReadAll(r); err != nil || string(got) != "last" {
		t.Fatalf("the upload: %q, %v", got, err)
	}
	closed := false
	c.onClose = func() { closed = true }
	if err := c.CloseWrite(); err != nil || closed {
		t.Fatalf("the stream body closed the tunnel: %v, %v", closed, err)
	}
	c = &Conn{writer: endOnly{io.Discard}, reader: down, onClose: func() { closed = true }}
	if err := c.CloseWrite(); err != nil || !closed {
		t.Fatalf("no end to send, and the tunnel is open: %v, %v", !closed, err)
	}
}
