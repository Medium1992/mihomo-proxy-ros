//go:build go1.22

package encryption

// A request whose 0-RTT ticket the server refuses goes again with a full
// handshake, as in XTLS/Xray-core#7693.
//
// A client with a ticket sends its request at once. A server that no longer
// holds the ticket (restarted, or the ticket ran out there) processes nothing
// of it and answers with noise. The client learned that from its first read,
// forgot the ticket, and the request was lost: after every restart of the
// server the first connections failed.
//
// The connection here keeps what was written until the server has answered,
// within replay.Limit, and when the ticket is refused takes a new connection
// under itself, shakes hands and writes that again. VLESS and Vision above do
// not see it. Unlike the pull request, an upload does not wait for the
// answer: a server whose target answers only once it has the whole request
// would never give one.

import (
	"context"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/common/contextutils"
	"github.com/metacubex/mihomo/common/replay"
	"github.com/metacubex/mihomo/log"
)

// RedialFunc opens another connection to the same server, up to where the
// encryption's handshake begins.
type RedialFunc func(ctx context.Context) (net.Conn, error)

// redialTimeout bounds the new connection with its handshake.
const redialTimeout = 10 * time.Second

// HandshakeRedial is Handshake for a request that can go again.
func (i *ClientInstance) HandshakeRedial(conn net.Conn, redial RedialFunc) (*CommonConn, error) {
	c, err := i.handshake(conn, false)
	if err != nil || c.Client == nil || redial == nil {
		return c, err
	}
	under := &swapConn{conn: c.Conn}
	under.ctx, under.cancel = context.WithCancel(context.Background())
	c.zero = &zeroRTT{under: under, redial: redial}
	under.zero = c.zero
	c.Conn = under
	return c, nil
}

// Handshake is the client's handshake with 0-RTT where it holds a ticket.
func (i *ClientInstance) Handshake(conn net.Conn) (*CommonConn, error) {
	return i.handshake(conn, false)
}

// Write keeps what a 0-RTT connection sends until the server has answered.
func (c *CommonConn) Write(b []byte) (int, error) {
	if z := c.zero; z != nil && (!z.settled.Load() || z.writeErr != nil) {
		return z.write(c, b)
	}
	return c.write(b)
}

// xorConn is the XOR layer right under c, if there is one.
func (c *CommonConn) xorConn() (*XorConn, bool) {
	conn := c.Conn
	if s, ok := conn.(*swapConn); ok {
		conn = s.get()
	}
	x, ok := conn.(*XorConn)
	return x, ok
}

// zeroRTT is a 0-RTT connection the server has not answered yet.
type zeroRTT struct {
	under  *swapConn
	redial RedialFunc

	// settled: answered or sent again. Nothing is kept from here on, no lock is
	// taken, and what again and failed change stays as it is. Read alone sets
	// it, so a Close beside again does not let a Write past it.
	settled atomic.Bool
	closed  atomic.Bool

	// writing is held for every Write until settled, the network's part of it
	// too, and by again. A Read that got an answer must not wait for it: the
	// server may read on only once its answer is taken.
	writing sync.Mutex
	ended   bool // of writing: the upload is over, see encryption_half_close.go

	mu       sync.Mutex // of what follows, never held over the network
	start    []byte
	gone     bool  // the start is not kept: too much was written, or Close
	writeErr error // set only until settled
}

func (z *zeroRTT) dropLocked() {
	replay.Give(len(z.start))
	z.start = nil
}

func (z *zeroRTT) settleLocked() {
	z.dropLocked()
	z.settled.Store(true)
}

// keep adds b to the start. known is the outcome of a Write that is not to
// reach the network.
func (z *zeroRTT) keep(b []byte) (n int, err error, known bool) {
	z.mu.Lock()
	defer z.mu.Unlock()
	if z.settled.Load() {
		return 0, z.writeErr, z.writeErr != nil
	}
	if !z.gone {
		if len(z.start)+len(b) <= replay.Limit && replay.Take(len(b)) {
			z.start = append(z.start, b...)
		} else {
			z.gone = true
			z.dropLocked()
		}
	}
	if z.writeErr != nil {
		if z.gone {
			return 0, z.writeErr, true
		}
		return len(b), nil, true
	}
	return 0, nil, false
}

// failed is what a Write of size that the network failed with err returns.
func (z *zeroRTT) failed(size int, err error) (int, error) {
	z.mu.Lock()
	defer z.mu.Unlock()
	if z.settled.Load() {
		return 0, err // answered meanwhile: a failure as any other
	}
	z.writeErr = err
	if z.gone {
		return 0, err
	}
	// The server may have refused the ticket and closed, which the next read
	// tells. If it did not, the write after that fails.
	return size, nil
}

// write is c.write until the server has answered.
func (z *zeroRTT) write(c *CommonConn, b []byte) (int, error) {
	z.writing.Lock()
	defer z.writing.Unlock()
	if z.closed.Load() {
		return 0, net.ErrClosed
	}
	if n, err, known := z.keep(b); known {
		return n, err
	}
	n, err := c.write(b)
	if err != nil {
		return z.failed(len(b), err)
	}
	return n, nil
}

// accepted notes that the server took the ticket.
func (z *zeroRTT) accepted() {
	if z.settled.Load() {
		return
	}
	z.mu.Lock()
	z.settleLocked()
	z.mu.Unlock()
}

// close lets go of what was kept, for good. It waits for nothing: what is on
// the network ends with the connection, which is closed before.
func (z *zeroRTT) close() {
	z.closed.Store(true)
	z.mu.Lock()
	z.gone = true
	z.dropLocked()
	z.mu.Unlock()
}

// again puts a new connection with a full handshake under c and writes on it
// what was written on the refused one. Read calls it.
func (z *zeroRTT) again(c *CommonConn, i *ClientInstance) bool {
	// First, so that a Write on its way ends.
	z.under.closeConn()
	z.writing.Lock()
	defer z.writing.Unlock()
	z.mu.Lock()
	lost := z.gone || z.settled.Load()
	z.mu.Unlock()
	if lost {
		return false
	}
	ctx, cancel := context.WithTimeout(z.under.ctx, redialTimeout)
	defer cancel()
	conn, err := z.redial(ctx)
	if err != nil {
		log.Debugln("[VLESS] the server refused the 0-RTT ticket, the new connection failed: %v", err)
		return false
	}
	stop := contextutils.AfterFunc(ctx, func() { _ = conn.Close() })
	fresh, err := i.handshake(conn, true)
	if !stop() && err == nil {
		err = ctx.Err()
	}
	if err != nil {
		log.Debugln("[VLESS] the server refused the 0-RTT ticket, the full handshake failed: %v", err)
		_ = conn.Close()
		return false
	}
	if !z.under.swap(fresh.Conn) {
		return false // closed meanwhile
	}
	c.UnitedKey, c.PreWrite, c.Client = fresh.UnitedKey, nil, nil
	c.AEAD, c.PeerAEAD, c.PeerPadding = fresh.AEAD, fresh.PeerAEAD, fresh.PeerPadding
	z.mu.Lock()
	start := z.start // no Write adds to it, and Close only lets go of it
	z.mu.Unlock()
	if len(start) != 0 {
		_, err = c.write(start)
	}
	if err == nil && z.ended {
		err = closeWrite(fresh.Conn)
	}
	log.Debugln("[VLESS] the server refused the 0-RTT ticket, %d bytes sent again with a full handshake", len(start))
	z.mu.Lock()
	z.writeErr = err
	z.settleLocked()
	z.mu.Unlock()
	return err == nil
}

// swapConn is a connection that another can take the place of. Vision keeps
// the connection under the encryption and moves to it later.
type swapConn struct {
	zero   *zeroRTT
	ctx    context.Context // ends with Close
	cancel context.CancelFunc

	mu     sync.RWMutex
	conn   net.Conn
	closed bool
	// the deadlines set, for the next connection
	read, write time.Time
}

func (s *swapConn) get() net.Conn {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.conn
}

func (s *swapConn) closeConn() { _ = s.get().Close() }

func (s *swapConn) swap(conn net.Conn) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		_ = conn.Close()
		return false
	}
	s.conn = conn
	if !s.read.IsZero() {
		_ = conn.SetReadDeadline(s.read)
	}
	if !s.write.IsZero() {
		_ = conn.SetWriteDeadline(s.write)
	}
	return true
}

func (s *swapConn) Read(b []byte) (int, error)  { return s.get().Read(b) }
func (s *swapConn) Write(b []byte) (int, error) { return s.get().Write(b) }

func (s *swapConn) Close() error {
	s.cancel()
	s.mu.Lock()
	s.closed = true
	conn := s.conn
	s.mu.Unlock()
	err := conn.Close()
	s.zero.close()
	return err
}

// Upstream is the connection itself, once no other can take its place.
func (s *swapConn) Upstream() any           { return s.get() }
func (s *swapConn) ReaderReplaceable() bool { return s.zero.settled.Load() }
func (s *swapConn) WriterReplaceable() bool { return s.zero.settled.Load() && s.zero.writeErr == nil }

func (s *swapConn) LocalAddr() net.Addr  { return s.get().LocalAddr() }
func (s *swapConn) RemoteAddr() net.Addr { return s.get().RemoteAddr() }

func (s *swapConn) SetDeadline(t time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.read, s.write = t, t
	return s.conn.SetDeadline(t)
}

func (s *swapConn) SetReadDeadline(t time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.read = t
	return s.conn.SetReadDeadline(t)
}

func (s *swapConn) SetWriteDeadline(t time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.write = t
	return s.conn.SetWriteDeadline(t)
}
