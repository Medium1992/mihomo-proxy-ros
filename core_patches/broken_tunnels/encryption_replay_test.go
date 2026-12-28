//go:build go1.22

package encryption

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/common/replay"
)

// ticketServer echoes what comes through the encryption, after so many bytes.
type ticketServer struct {
	t      *testing.T
	secret string
	server atomic.Pointer[ServerInstance]
	ln     net.Listener
	whole  int // answers only once this much has come
	conns  atomic.Int32
}

func newTicketServer(t *testing.T, mode string) (*ticketServer, *ClientInstance) {
	private, password, _, err := GenX25519("")
	if err != nil {
		t.Fatal(err)
	}
	s := &ticketServer{t: t, secret: "mlkem768x25519plus." + mode + ".600s." + private}
	s.restart()
	if s.ln, err = net.Listen("tcp", "127.0.0.1:0"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.ln.Close() })
	go func() {
		for {
			conn, err := s.ln.Accept()
			if err != nil {
				return
			}
			s.conns.Add(1)
			go s.serve(conn)
		}
	}()
	client, err := NewClient("mlkem768x25519plus." + mode + ".0rtt." + password)
	if err != nil {
		t.Fatal(err)
	}
	return s, client
}

// restart forgets every ticket.
func (s *ticketServer) restart() {
	server, err := NewServer(s.secret)
	if err != nil {
		s.t.Fatal(err)
	}
	s.server.Store(server)
}

func (s *ticketServer) serve(conn net.Conn) {
	defer conn.Close()
	c, err := s.server.Load().Handshake(conn, nil)
	if err != nil {
		return
	}
	b := make([]byte, 32<<10)
	got := 0
	var held []byte
	for {
		n, err := c.Read(b)
		if err != nil {
			return
		}
		got += n
		held = append(held, b[:n]...)
		if got >= s.whole {
			c.Write(held)
			held = held[:0]
		}
	}
}

func (s *ticketServer) redial(ctx context.Context) (net.Conn, error) {
	return (&net.Dialer{}).DialContext(ctx, "tcp", s.ln.Addr().String())
}

func (s *ticketServer) dial(client *ClientInstance, redial RedialFunc) *CommonConn {
	s.t.Helper()
	conn, err := s.redial(context.Background())
	if err != nil {
		s.t.Fatal(err)
	}
	conn.SetDeadline(time.Now().Add(20 * time.Second))
	c, err := client.HandshakeRedial(conn, redial)
	if err != nil {
		s.t.Fatal(err)
	}
	s.t.Cleanup(func() { c.Close() })
	return c
}

func echo(c net.Conn, parts ...[]byte) error {
	for _, p := range parts {
		if _, err := c.Write(p); err != nil {
			return err
		}
	}
	want := bytes.Join(parts, nil)
	got := make([]byte, len(want))
	if _, err := io.ReadFull(c, got); err != nil {
		return err
	}
	if !bytes.Equal(got, want) {
		return errors.New("another echo")
	}
	return nil
}

// ticketed is a client that holds a ticket the server has forgotten.
func ticketed(t *testing.T, mode string) (*ticketServer, *ClientInstance) {
	s, client := newTicketServer(t, mode)
	if err := echo(s.dial(client, s.redial), []byte("first")); err != nil {
		t.Fatal(err)
	}
	if client.Ticket == nil {
		t.Fatal("no ticket")
	}
	s.restart()
	return s, client
}

func nothingKept(t *testing.T) {
	t.Helper()
	for range 100 {
		if replay.Take(replay.Total) {
			replay.Give(replay.Total)
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Error("a tunnel past its start still keeps it")
}

func TestStaleTicketGoesAgain(t *testing.T) {
	for _, mode := range []string{"native", "xorpub", "random"} {
		t.Run(mode, func(t *testing.T) {
			s, client := newTicketServer(t, mode)
			for i := range 6 {
				if i%2 == 0 {
					s.restart()
				}
				before := s.conns.Load()
				c := s.dial(client, s.redial)
				zero := c.zero != nil
				if zero != (i > 0) {
					t.Fatalf("%d: 0-RTT %v", i, zero)
				}
				if err := echo(c, []byte("the VLESS header"), bytes.Repeat([]byte("start"), 5000)); err != nil {
					t.Fatalf("%d: %v", i, err)
				}
				// and on it goes, past what is kept
				if err := echo(c, bytes.Repeat([]byte("more"), 1<<10)); err != nil {
					t.Fatalf("%d, after the start: %v", i, err)
				}
				want := int32(1)
				if i > 0 && i%2 == 0 {
					want = 2
				}
				if n := s.conns.Load() - before; n != want {
					t.Errorf("%d: %d connections, want %d", i, n, want)
				}
			}
			nothingKept(t)
		})
	}
}

// A target that answers only a whole request, sent in pieces while the server
// has yet to refuse the ticket, gets all of it.
func TestStaleTicketUploadFirst(t *testing.T) {
	s, client := ticketed(t, "native")
	s.whole = 90 << 10
	c := s.dial(client, s.redial)
	var parts [][]byte
	for i := range 90 {
		parts = append(parts, bytes.Repeat([]byte{byte(i)}, 1<<10))
	}
	if err := echo(c, parts...); err != nil {
		t.Fatal(err)
	}
	nothingKept(t)
}

// Past the limit nothing is kept: a server that takes the ticket gets the
// upload whole, one that refuses it ends the tunnel, as before.
func TestStaleTicketLargeStart(t *testing.T) {
	large := bytes.Repeat([]byte("0123456789abcdef"), (replay.Limit+64<<10)/16)
	s, client := newTicketServer(t, "native")
	if err := echo(s.dial(client, s.redial), []byte("first")); err != nil {
		t.Fatal(err)
	}
	s.whole = len(large)
	if err := echo(s.dial(client, s.redial), large); err != nil {
		t.Errorf("with the ticket taken: %v", err)
	}
	s.restart()
	c := s.dial(client, func(context.Context) (net.Conn, error) {
		t.Error("a connection for a start that is gone")
		return nil, errors.New("no")
	})
	c.Write(large)
	if _, err := c.Read(make([]byte, 1)); err == nil {
		t.Error("read from a server that refused the ticket")
	}
	nothingKept(t)
}

func TestStaleTicketRedialFails(t *testing.T) {
	s, client := ticketed(t, "random")
	c := s.dial(client, func(context.Context) (net.Conn, error) { return nil, errors.New("no way") })
	c.Write([]byte("request"))
	if _, err := c.Read(make([]byte, 1)); err == nil || err.Error() != "new handshake needed" {
		t.Errorf("read: %v", err)
	}
	c.Close()
	nothingKept(t)
	// The next one shakes hands in full.
	if c := s.dial(client, s.redial); c.zero != nil {
		t.Error("the refused ticket is used again")
	}
}

// Close does not wait for the new connection, nor for a server that is
// silent, and the new connection does not outlive it.
func TestStaleTicketCloseMeanwhile(t *testing.T) {
	s, client := ticketed(t, "native")
	dialing, ended := make(chan struct{}), make(chan struct{})
	c := s.dial(client, func(ctx context.Context) (net.Conn, error) {
		close(dialing)
		<-ctx.Done()
		close(ended)
		return nil, ctx.Err()
	})
	c.Write([]byte("request"))
	go c.Read(make([]byte, 1))
	<-dialing
	c.Close()
	select {
	case <-ended:
	case <-time.After(5 * time.Second):
		t.Fatal("the new connection is still being made")
	}
	nothingKept(t)
}

// The write that meets the refused connection's reset is not an error yet:
// the request goes again with it.
func TestStaleTicketWriteAfterRefusal(t *testing.T) {
	s, client := ticketed(t, "native")
	c := s.dial(client, s.redial)
	if _, err := c.Write([]byte("one ")); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond) // refused and reset by now
	for _, p := range []string{"two ", "three ", "four"} {
		if _, err := c.Write([]byte(p)); err != nil {
			t.Fatalf("write %q: %v", p, err)
		}
		time.Sleep(20 * time.Millisecond)
	}
	got := make([]byte, 18)
	if _, err := io.ReadFull(c, got); err != nil || string(got) != "one two three four" {
		t.Errorf("%q, %v", got, err)
	}
}

// gatedConn holds each Write until released.
type gatedConn struct {
	net.Conn
	entered chan struct{}
	release chan struct{}
}

func (g *gatedConn) Write(b []byte) (int, error) {
	select {
	case g.entered <- struct{}{}:
	default:
	}
	<-g.release
	return g.Conn.Write(b)
}

// The answer to a 0-RTT request is read while a later Write waits for the
// network: the server may take more only once its answer is read. Close does
// not wait for that Write either.
func TestStaleTicketReadBesideAWrite(t *testing.T) {
	for _, closed := range []bool{false, true} {
		s, client := newTicketServer(t, "native")
		if err := echo(s.dial(client, s.redial), []byte("warm")); err != nil {
			t.Fatal(err)
		}
		c := s.dial(client, s.redial)
		if c.zero == nil {
			t.Fatal("no ticket")
		}
		if _, err := c.Write([]byte("abc")); err != nil {
			t.Fatal(err)
		}
		under := c.zero.under
		gate := &gatedConn{under.get(), make(chan struct{}, 1), make(chan struct{})}
		under.mu.Lock()
		under.conn = gate
		under.mu.Unlock()
		wrote := make(chan error, 1)
		go func() { _, err := c.Write([]byte("next")); wrote <- err }()
		<-gate.entered
		done := make(chan error, 1)
		go func() {
			if closed {
				c.Close()
				done <- nil
				return
			}
			_, err := io.ReadFull(c, make([]byte, 3))
			done <- err
		}()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(3 * time.Second):
			t.Errorf("closed %v: waits for a Write of another direction", closed)
		}
		close(gate.release)
		if err := <-wrote; (err != nil) != closed {
			t.Errorf("closed %v: the Write ended with %v", closed, err)
		}
		if !closed {
			if _, err := io.ReadFull(c, make([]byte, 4)); err != nil {
				t.Errorf("after it: %v", err)
			}
		}
		nothingKept(t)
	}
}

// A Close while the request goes again waits for nothing, and no Write gets
// past the one on its way: what again changes is not its to use yet.
func TestStaleTicketCloseBesideReplay(t *testing.T) {
	s, client := ticketed(t, "native")
	conn, err := s.redial(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	var gate *heldReplay
	c := s.dial(client, func(context.Context) (net.Conn, error) { return gate, nil })
	gate = &heldReplay{Conn: conn, under: c.zero.under, entered: make(chan struct{}, 8), release: make(chan struct{})}
	if _, err := c.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	read, wrote := make(chan error, 1), make(chan error, 1)
	go func() { _, err := c.Read(make([]byte, 5)); read <- err }()
	select {
	case <-gate.entered:
	case <-time.After(5 * time.Second):
		t.Fatal("the request does not go again")
	}
	closed := make(chan struct{})
	go func() { c.Close(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("Close waits for the network")
	}
	nothingKept(t)
	if c.zero.under.WriterReplaceable() {
		t.Error("the connection is given away while the request goes again")
	}
	go func() { _, err := c.Write([]byte("late")); wrote <- err }()
	select {
	case <-gate.entered:
		t.Error("a Write went past the request that goes again")
	case <-time.After(100 * time.Millisecond):
	}
	close(gate.release)
	for what, done := range map[string]chan error{"Write": wrote, "Read": read} {
		select {
		case err := <-done:
			if err == nil {
				t.Errorf("a %s of a closed connection has no error", what)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("the %s goes on after Close", what)
		}
	}
}

// heldReplay holds each Write past the handshake until released.
type heldReplay struct {
	net.Conn
	under   *swapConn
	entered chan struct{}
	release chan struct{}
}

func (g *heldReplay) Write(b []byte) (int, error) {
	if g.under.get() == net.Conn(g) {
		g.entered <- struct{}{}
		<-g.release
	}
	return g.Conn.Write(b)
}
