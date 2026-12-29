//go:build go1.22

package net

import (
	"bytes"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"sync"
	"testing"
	"time"
)

func tcpPair(t *testing.T) (*net.TCPConn, *net.TCPConn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	a, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	b, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { a.Close(); b.Close() })
	return a.(*net.TCPConn), b.(*net.TCPConn)
}

// fakeTunnel takes limit bytes of the upload, then refuses it with err. Its
// answer comes in pieces with a pause before each, and ends with end.
type fakeTunnel struct {
	net.Conn
	limit  int
	err    error
	answer []byte
	pause  time.Duration
	end    error

	mu      sync.Mutex
	refused time.Time
	once    sync.Once
	closed  chan struct{}
}

func (f *fakeTunnel) Write(b []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.limit -= len(b); f.limit > 0 {
		return len(b), nil
	}
	f.refused = time.Now()
	return 0, f.err
}

func (f *fakeTunnel) Read(b []byte) (int, error) {
	select {
	case <-f.closed:
		return 0, net.ErrClosed
	case <-time.After(f.pause):
	}
	if len(f.answer) == 0 {
		if f.end == nil { // it says no more
			<-f.closed
			return 0, net.ErrClosed
		}
		return 0, f.end
	}
	n := copy(b, f.answer[:min(len(f.answer), 8<<10)])
	f.answer = f.answer[n:]
	return n, nil
}

func (f *fakeTunnel) Close() error {
	f.once.Do(func() { close(f.closed) })
	return nil
}

func (f *fakeTunnel) RemoteAddr() net.Addr {
	return &net.TCPAddr{IP: net.IPv4(192, 0, 2, 1), Port: 443}
}

func setUploadLast(t *testing.T, last time.Duration) {
	old := uploadFailLast
	uploadFailLast = last
	t.Cleanup(func() { uploadFailLast = old })
}

// relay runs RelayTunnel and tells of its end. No test leaves before it: the
// next one sets uploadFailLast, which RelayTunnel reads.
func relay(t *testing.T, app, tunnel net.Conn) <-chan struct{} {
	done := make(chan struct{})
	go func() { RelayTunnel(app, tunnel); close(done) }()
	t.Cleanup(func() {
		app.Close()
		tunnel.Close()
		select {
		case <-done:
		case <-time.After(10 * time.Second):
			t.Error("the relay outlives its test")
		}
	})
	return done
}

func TestBrokenTunnelsRelay(t *testing.T) {
	setUploadLast(t, 2*time.Second)
	answer := make([]byte, 400<<10)
	rand.Read(answer)
	refused := errors.New("the upload is refused")
	// of the connection under an HTTP/2 tunnel
	dead := &net.OpError{Op: "read", Net: "tcp", Addr: &net.TCPAddr{IP: net.IPv4(192, 0, 2, 1), Port: 443}, Err: errors.New("connection reset by peer")}
	for _, c := range []struct {
		name   string
		err    error
		pause  time.Duration
		answer []byte
		end    error
		whole  bool
		lasts  time.Duration // about, 0 if the app closes it
	}{
		{"the answer comes whole", refused, 5 * time.Millisecond, answer, io.EOF, true, 0},
		{"an error of the connection under it", dead, 5 * time.Millisecond, answer, io.EOF, true, 0},
		{"the tunnel breaks", refused, time.Millisecond, answer[:8<<10], refused, false, 50 * time.Millisecond},
		{"a slow answer past the time without one", refused, 60 * time.Millisecond, answer, io.EOF, true, 0},
		{"an answer that stalls", refused, 5 * time.Millisecond, answer, nil, false, 2 * time.Second},
		{"no answer", refused, time.Hour, nil, io.EOF, false, 2 * time.Second},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			app, inbound := tcpPair(t)
			tunnel := &fakeTunnel{limit: 100 << 10, err: c.err, answer: c.answer, pause: c.pause, end: c.end, closed: make(chan struct{})}
			done := make(chan time.Time, 1)
			go func() { RelayTunnel(inbound, tunnel); done <- time.Now() }()
			go func() { // it uploads all along
				for {
					if _, err := app.Write(make([]byte, 16<<10)); err != nil {
						return
					}
				}
			}()
			var got []byte
			b := make([]byte, 16<<10)
			for {
				n, err := app.Read(b)
				got = append(got, b[:n]...)
				if err != nil {
					break
				}
				time.Sleep(5 * time.Millisecond) // slower than the answer comes
			}
			if whole := bytes.Equal(got, c.answer); c.whole && !whole {
				t.Errorf("%d of %d bytes came", len(got), len(c.answer))
			}
			if c.lasts == 0 {
				select {
				case <-tunnel.closed:
				case <-time.After(time.Second):
					t.Error("the tunnel waits for the app to close")
				}
				select {
				case <-done:
					t.Error("the relay did not wait for the app to close")
				case <-time.After(100 * time.Millisecond):
				}
				app.Close()
			}
			select {
			case at := <-done:
				tunnel.mu.Lock()
				lasted := time.Duration(0) // it broke before the upload was refused
				if !tunnel.refused.IsZero() {
					lasted = at.Sub(tunnel.refused)
				}
				tunnel.mu.Unlock()
				if c.lasts != 0 && (lasted < c.lasts/2 && c.lasts > time.Second || lasted > c.lasts+700*time.Millisecond) {
					t.Errorf("the tunnel lasted %v past the refused write, want about %v", lasted, c.lasts)
				}
			case <-time.After(4 * time.Second):
				t.Fatal("the relay goes on")
			}
		})
	}
}

// An app that takes its answer slowly, or not at all for a while, is not a
// server that says nothing: the answer waits for it past uploadFailLast.
func TestBrokenTunnelsRelaySlowApp(t *testing.T) {
	setUploadLast(t, 300*time.Millisecond)
	refused := errors.New("the upload is refused")
	for _, c := range []struct {
		name  string
		conns func(*testing.T) (app, inbound net.Conn)
		size  int
		take  func(app net.Conn) []byte
	}{
		{"by a pipe, in small pieces", func(*testing.T) (net.Conn, net.Conn) { return net.Pipe() }, 16 << 10, func(app net.Conn) (got []byte) {
			for b := make([]byte, 1<<10); ; time.Sleep(100 * time.Millisecond) {
				n, err := app.Read(b)
				if got = append(got, b[:n]...); err != nil {
					return got
				}
			}
		}},
		{"by a socket, after a pause", func(t *testing.T) (net.Conn, net.Conn) {
			app, inbound := tcpPair(t)
			app.SetReadBuffer(16 << 10)
			inbound.SetWriteBuffer(16 << 10)
			return app, inbound
		}, 8 << 20, func(app net.Conn) []byte {
			time.Sleep(1500 * time.Millisecond)
			got, _ := io.ReadAll(app)
			return got
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			answer := make([]byte, c.size)
			rand.Read(answer)
			app, inbound := c.conns(t)
			tunnel := &fakeTunnel{limit: 1, err: refused, answer: bytes.Clone(answer), end: io.EOF, closed: make(chan struct{})}
			relay(t, inbound, tunnel)
			go app.Write([]byte("request"))
			if got := c.take(app); !bytes.Equal(got, answer) {
				t.Errorf("%d of %d bytes came", len(got), len(answer))
			}
		})
	}
}

// With no tail to lose the app's connection is closed at once: a REJECT rule,
// or an app that writes long after the answer has ended.
func TestBrokenTunnelsRelayNoTail(t *testing.T) {
	setUploadLast(t, 300*time.Millisecond)
	for name, c := range map[string]struct {
		answer string
		later  time.Duration
	}{"no answer": {"", 0}, "an old one": {"answer", 500 * time.Millisecond}} {
		t.Run(name, func(t *testing.T) {
			app, inbound := tcpPair(t)
			tunnel := &fakeTunnel{limit: 1, err: io.EOF, answer: []byte(c.answer), end: io.EOF, closed: make(chan struct{})}
			done := relay(t, inbound, tunnel)
			if b, err := io.ReadAll(app); string(b) != c.answer || err != nil {
				t.Fatalf("%q, %v", b, err)
			}
			time.Sleep(c.later)
			app.Write([]byte("more"))
			select {
			case <-done:
			case <-time.After(150 * time.Millisecond):
				t.Error("the connection is kept")
			}
		})
	}
}

// Past the whole answer an app that goes on uploading is read for a while, not
// for good.
func TestBrokenTunnelsRelayDropsForAWhile(t *testing.T) {
	setUploadLast(t, 500*time.Millisecond)
	app, inbound := tcpPair(t)
	tunnel := &fakeTunnel{limit: 1, err: io.ErrClosedPipe, answer: []byte("answer"), end: io.EOF, closed: make(chan struct{})}
	start := time.Now()
	go func() {
		for {
			if _, err := app.Write(make([]byte, 1<<10)); err != nil {
				return
			}
		}
	}()
	RelayTunnel(inbound, tunnel)
	if d := time.Since(start); d < 400*time.Millisecond || d > 2*time.Second {
		t.Errorf("the relay ended after %v", d)
	}
}

// An app that is gone waits for nothing: the tunnel is closed at once, whatever
// way its connection was read.
func TestBrokenTunnelsRelayAppIsGone(t *testing.T) {
	type onlyConn struct{ net.Conn }
	for name, c := range map[string]struct{ app, tunnel func(net.Conn) net.Conn }{
		"splice":   {func(c net.Conn) net.Conn { return c }, func(c net.Conn) net.Conn { return c }},
		"raw":      {func(c net.Conn) net.Conn { return c }, func(c net.Conn) net.Conn { return onlyConn{c} }},
		"net.Conn": {func(c net.Conn) net.Conn { return onlyConn{c} }, func(c net.Conn) net.Conn { return onlyConn{c} }},
	} {
		t.Run(name, func(t *testing.T) {
			app, inbound := tcpPair(t)
			tunnel, server := tcpPair(t)
			done := relay(t, c.app(inbound), c.tunnel(tunnel))
			app.Write([]byte("request"))
			if _, err := io.ReadFull(server, make([]byte, 7)); err != nil {
				t.Fatal(err)
			}
			app.SetLinger(0)
			app.Close() // a reset
			select {
			case <-done:
			case <-time.After(time.Second):
				t.Fatal("the tunnel of an app that is gone goes on")
			}
		})
	}
}

// The same where its connection is closed on this side, with an error that
// names no connection (a Pipe) and with one that does.
func TestBrokenTunnelsRelayClosedHere(t *testing.T) {
	for name, pair := range map[string]func() (net.Conn, net.Conn){
		"pipe": Pipe,
		"tcp":  func() (net.Conn, net.Conn) { a, b := tcpPair(t); return a, b },
	} {
		t.Run(name, func(t *testing.T) {
			app, inbound := pair()
			defer app.Close()
			tunnel, server := net.Pipe()
			defer server.Close()
			done := relay(t, inbound, tunnel)
			go app.Write([]byte("request"))
			if _, err := io.ReadFull(server, make([]byte, 7)); err != nil {
				t.Fatal(err)
			}
			inbound.Close()
			select {
			case <-done:
			case <-time.After(time.Second):
				t.Fatal("the tunnel of a closed connection goes on")
			}
		})
	}
}

// While the answer to a refused upload is awaited, an app that leaves ends the
// tunnel, and one that has only sent all it had gets the answer.
func TestBrokenTunnelsRelayAppLeaves(t *testing.T) {
	for _, reset := range []bool{true, false} {
		app, inbound := tcpPair(t)
		tunnel := &fakeTunnel{limit: 1, err: io.ErrClosedPipe, answer: []byte("answer"), pause: 700 * time.Millisecond, end: io.EOF, closed: make(chan struct{})}
		app.Write([]byte("request"))
		done := relay(t, inbound, tunnel)
		time.Sleep(100 * time.Millisecond)
		if reset {
			app.SetLinger(0)
			app.Close()
			select {
			case <-done:
			case <-time.After(400 * time.Millisecond):
				t.Error("the tunnel of an app that has left goes on")
			}
			continue
		}
		app.CloseWrite()
		if b, err := io.ReadAll(app); string(b) != "answer" || err != nil {
			t.Errorf("the app got %q, %v", b, err)
		}
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Error("the relay goes on after the answer's end")
		}
	}
}

// Ends that are no failure pass as Relay passes them.
func TestBrokenTunnelsRelayHalfClose(t *testing.T) {
	app, inbound := tcpPair(t)
	tunnel, server := tcpPair(t)
	done := relay(t, inbound, tunnel)
	app.Write([]byte("request"))
	app.CloseWrite()
	if b, err := io.ReadAll(server); string(b) != "request" || err != nil {
		t.Fatalf("the server got %q, %v", b, err)
	}
	server.Write([]byte("answer"))
	server.Close()
	if b, err := io.ReadAll(app); string(b) != "answer" || err != nil {
		t.Fatalf("the app got %q, %v", b, err)
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Error("the relay goes on after both ends")
	}
}
