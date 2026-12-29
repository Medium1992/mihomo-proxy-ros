// Package udpnat lets direct UDP flows share local ports, the way Linux
// conntrack and NAT translate UDP (RFC 4787: endpoint-independent mapping,
// address and port-dependent filtering):
//
//   - a translation is a local port and a peer, and it is unique: a flow
//     takes another port only for a peer that another flow already has on
//     its own;
//   - a flow keeps one port for all its peers where it can;
//   - a peer is heard only after the flow sent to it;
//   - a translation lives as long as its flow, then as long as conntrack
//     would keep it after its last packet, and holds its port that long: a
//     late reply reaches no other flow;
//   - a socket is closed once no translation holds it.
//
// A shared port is not random, so flows to DNS and NTP, which count on that
// against spoofed replies (RFC 5452, RFC 9109), keep a socket of their own.
package udpnat

import (
	"errors"
	"math/rand"
	"net"
	"net/netip"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/common/pool"
	"github.com/metacubex/mihomo/log"
)

// Mode is how direct UDP flows map to local ports.
type Mode int

const (
	// FullCone: a socket for each flow, heard by anyone. Upstream's.
	FullCone Mode = iota
	// PortRestricted: shared sockets, a flow hears only whom it sent to.
	PortRestricted
	// Auto is FullCone for flows that open with a STUN Binding Request
	// (calls, peer-to-peer), PortRestricted for the rest.
	Auto
)

// Timeouts are how long a translation outlives its last packet.
type Timeouts struct {
	// Unreplied: without a reply, or with replies for two seconds at most.
	Unreplied time.Duration
	// Stream: with a packet after a reply, later than that.
	Stream time.Duration
}

// Config is what the environment asks for.
type Config struct {
	Mode     Mode
	Timeouts Timeouts
}

var (
	fromEnv     Config
	fromEnvOnce sync.Once
)

// FromEnv reads UDP_NAT (fullcone, portRestricted or auto), UDP_NAT_TIMEOUT
// and UDP_NAT_STREAM_TIMEOUT (seconds). The timeouts default to conntrack's.
func FromEnv() Config {
	fromEnvOnce.Do(func() {
		fromEnv = parse(os.Getenv)
		if fromEnv.Mode != FullCone {
			log.Infoln("[UDP] direct flows share local ports (UDP_NAT=%s), held for %s, streams for %s",
				os.Getenv("UDP_NAT"), fromEnv.Timeouts.Unreplied, fromEnv.Timeouts.Stream)
		}
	})
	return fromEnv
}

func parse(env func(string) string) (c Config) {
	switch mode := strings.TrimSpace(env("UDP_NAT")); strings.ToLower(mode) {
	case "", "fullcone":
	case "portrestricted":
		c.Mode = PortRestricted
	case "auto":
		c.Mode = Auto
	default:
		log.Warnln("[UDP] UDP_NAT=%s is unknown (fullcone, portRestricted, auto): fullcone", mode)
	}
	if c.Mode != FullCone && (runtime.GOOS == "darwin" || runtime.GOOS == "ios") {
		log.Warnln("[UDP] UDP_NAT does not work on %s", runtime.GOOS)
		c.Mode = FullCone
	}
	timeout := func(name, sysctl string, def time.Duration) time.Duration {
		if text := strings.TrimSpace(env(name)); text != "" {
			if n, err := strconv.ParseUint(text, 10, 31); err == nil && n > 0 {
				return time.Duration(n) * time.Second
			}
			log.Warnln("[UDP] %s=%s is not a number of seconds", name, text)
		}
		if text, err := os.ReadFile("/proc/sys/net/netfilter/" + sysctl); err == nil {
			if n, err := strconv.ParseUint(strings.TrimSpace(string(text)), 10, 31); err == nil && n > 0 {
				return time.Duration(n) * time.Second
			}
		}
		return def
	}
	c.Timeouts = Timeouts{
		Unreplied: timeout("UDP_NAT_TIMEOUT", "nf_conntrack_udp_timeout", 30*time.Second),
		Stream:    timeout("UDP_NAT_STREAM_TIMEOUT", "nf_conntrack_udp_timeout_stream", 120*time.Second),
	}
	return
}

// Shares tells whether a flow whose first peer is peer may share ports.
func (c Config) Shares(peer netip.AddrPort) bool {
	return c.Mode != FullCone && peer.IsValid() && peer.Port() != 53 && peer.Port() != 123
}

// bindingRequest: a STUN Binding Request (RFC 8489, and RFC 3489's without
// the magic cookie), type 1 and a length that is a multiple of 4 and the
// rest of the datagram.
func bindingRequest(b []byte) bool {
	if len(b) < 20 || b[0] != 0 || b[1] != 1 {
		return false
	}
	length := int(b[2])<<8 | int(b[3])
	return length%4 == 0 && length == len(b)-20
}

const (
	// streamAfter is conntrack's stream_ts: replies make a stream only this
	// long after the first packet.
	streamAfter = 2 * time.Second
	// queueBytes is what a flow holds unread before newer datagrams are
	// dropped, as a full socket buffer drops them; each costs datagramCost
	// besides its payload.
	queueBytes   = 256 << 10
	datagramCost = 64
	// tries is how many sockets of a pool a new translation tries, picked at
	// random, before it opens one.
	tries = 32
	// receiveBuffer is asked for a shared socket: it reads many flows.
	receiveBuffer = 4 << 20
)

var (
	// maxPeers a flow holds; past it the one it reached first is given back.
	maxPeers = 4096
	// maxHeld translations of ended flows, past which a socket takes no new
	// peer: none is dropped early, for its late replies would go to another.
	maxHeld = 65536
)

// Socket is what flows share.
type Socket interface {
	net.PacketConn
	ReadFromUDPAddrPort(b []byte) (n int, addr netip.AddrPort, err error)
	WriteToUDPAddrPort(b []byte, addr netip.AddrPort) (int, error)
	SetReadBuffer(bytes int) error
}

// Binder opens a socket as a flow of its own to peer would have it, and
// gives what to call when it is closed.
type Binder func(peer netip.AddrPort) (socket Socket, closed func(), err error)

var epoch = time.Now()

// now never gives 0, which stands for never.
func now() int64 { return int64(time.Since(epoch)) + 1 }

// translation is one peer of a flow on a shared socket. Its fields are set
// under tables, its times atomically.
type translation struct {
	conn   *Conn
	shared *shared

	first, replied, last atomic.Int64

	// opened is that a send to the peer succeeded; opening, under the flow's
	// mu, is how many sends are under way before that.
	opened  atomic.Bool
	opening int
}

func (t *translation) sent(at int64) {
	t.first.CompareAndSwap(0, at)
	t.last.Store(at)
}

func (t *translation) received(at int64) {
	t.replied.CompareAndSwap(0, at)
	t.last.Store(at)
}

// lasts tells whether conntrack would still have the translation
// (nf_conntrack_proto_udp.c).
func (t *translation) lasts(timeouts Timeouts, at int64) bool {
	first, replied, last := t.first.Load(), t.replied.Load(), t.last.Load()
	if first == 0 {
		return false
	}
	timeout := timeouts.Unreplied
	if replied != 0 && last > replied && last > first+int64(streamAfter) {
		timeout = timeouts.Stream
	}
	return last+int64(timeout) > at
}

// tables guards the pools and the tables of all their sockets. No other
// lock is taken under it but a flow's queue.
var (
	tables sync.RWMutex
	pools  = map[any]*pooled{}
)

// pooled are the sockets bound alike.
type pooled struct {
	key      any
	timeouts Timeouts
	sockets  []*shared
}

// shared is one socket: which flow each peer's datagrams go to.
type shared struct {
	Socket
	pool    *pooled
	closed  func()
	live    map[netip.AddrPort]*translation
	held    map[netip.AddrPort]*translation // of ended flows
	retired bool
}

// claim takes peer for conn, unless another flow has or holds it. Under
// tables.
func (s *shared) claim(peer netip.AddrPort, conn *Conn) *translation {
	if s.retired {
		return nil
	}
	if t := s.live[peer]; t != nil {
		if t.conn == conn {
			return t
		}
		return nil
	}
	if t := s.held[peer]; t != nil {
		if t.lasts(s.pool.timeouts, now()) {
			if t.conn != conn {
				return nil
			}
			delete(s.held, peer)
			s.live[peer] = t
			return t
		}
		delete(s.held, peer)
	}
	if len(s.held) >= maxHeld {
		return nil
	}
	t := &translation{conn: conn, shared: s}
	s.live[peer] = t
	return t
}

// release ends a translation: held for as long as conntrack would keep it.
// Under tables.
func (s *shared) release(peer netip.AddrPort, t *translation) {
	if s.live[peer] != t {
		return
	}
	delete(s.live, peer)
	if t.lasts(s.pool.timeouts, now()) {
		s.held[peer] = t
	}
	s.retireIfUnused()
}

// retireIfUnused closes a socket no translation holds. Under tables.
func (s *shared) retireIfUnused() {
	if s.retired || len(s.live) != 0 || len(s.held) != 0 {
		return
	}
	s.retired = true
	p := s.pool
	for i, other := range p.sockets {
		if other == s {
			last := len(p.sockets) - 1
			p.sockets[i], p.sockets[last] = p.sockets[last], nil
			p.sockets = p.sockets[:last]
			break
		}
	}
	if len(p.sockets) == 0 && pools[p.key] == p {
		delete(pools, p.key)
	}
	_ = s.Close()
	if s.closed != nil {
		s.closed()
	}
}

// receive hands the datagrams of the socket to the flows that sent to their
// senders; any other sender's is dropped.
func (s *shared) receive() {
	buf := make([]byte, 65535)
	for {
		n, peer, err := s.ReadFromUDPAddrPort(buf)
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			log.Debugln("[UDP] shared socket read: %s", err)
			time.Sleep(time.Millisecond)
			continue
		}
		s.deliver(buf[:n], netip.AddrPortFrom(peer.Addr().Unmap(), peer.Port()))
	}
}

func (s *shared) deliver(b []byte, peer netip.AddrPort) {
	tables.RLock()
	defer tables.RUnlock()
	if t := s.live[peer]; t != nil {
		if t.first.Load() != 0 {
			t.received(now())
			t.conn.push(b, peer)
		}
		return
	}
	// A reply to an ended flow keeps its peer longer, as conntrack refreshes
	// an entry on every packet, and goes nowhere.
	if t := s.held[peer]; t != nil {
		if at := now(); t.lasts(s.pool.timeouts, at) {
			t.received(at)
		}
	}
}

// sweep drops the held translations that ended for as long as the pool has a
// socket.
func (p *pooled) sweep() {
	every := p.timeouts.Unreplied / 4
	if every > 5*time.Second {
		every = 5 * time.Second
	}
	for {
		time.Sleep(every)
		tables.Lock()
		sockets := append([]*shared(nil), p.sockets...)
		tables.Unlock()
		for _, s := range sockets {
			tables.Lock()
			at := now()
			for peer, t := range s.held {
				if !t.lasts(p.timeouts, at) {
					delete(s.held, peer)
				}
			}
			s.retireIfUnused()
			tables.Unlock()
		}
		tables.Lock()
		gone := pools[p.key] != p
		tables.Unlock()
		if gone {
			return
		}
	}
}

// take gives conn a socket of the pool on which peer is free, opening one
// when there is none.
func take(key any, timeouts Timeouts, bind Binder, peer netip.AddrPort, conn *Conn) (*translation, error) {
	tables.Lock()
	if p := pools[key]; p != nil && len(p.sockets) >= runtime.GOMAXPROCS(0) { // one reader for each core at least
		n := len(p.sockets)
		start := rand.Intn(n)
		for i := 0; i < n && i < tries; i++ {
			at := (start + i) % n
			if n > tries {
				at = rand.Intn(n)
			}
			if t := p.sockets[at].claim(peer, conn); t != nil {
				tables.Unlock()
				return t, nil
			}
		}
	}
	tables.Unlock()

	socket, closed, err := bind(peer)
	if err != nil {
		return nil, err
	}
	growReadBuffer(socket)

	tables.Lock()
	defer tables.Unlock()
	p := pools[key]
	if p == nil {
		p = &pooled{key: key, timeouts: timeouts}
		pools[key] = p
		go p.sweep()
	}
	s := &shared{
		Socket: socket, pool: p, closed: closed,
		live: make(map[netip.AddrPort]*translation), held: make(map[netip.AddrPort]*translation),
	}
	p.sockets = append(p.sockets, s)
	go s.receive()
	return s.claim(peer, conn), nil
}

var lastWarned atomic.Int64

// warnBind logs, at most every ten seconds, that no local port was had.
func warnBind(err error) {
	at, last := now(), lastWarned.Load()
	if (last == 0 || at > last+int64(10*time.Second)) && lastWarned.CompareAndSwap(last, at) {
		log.Warnln("[UDP] no local port for a direct flow: %s", err)
	}
}

type datagram struct {
	data []byte
	from netip.AddrPort
}

// Conn is a flow on shared sockets, or, once Auto decided so, on its own.
type Conn struct {
	config Config
	key    func(peer netip.AddrPort) any
	bind   Binder

	// mu guards what follows. Taken before tables, never after.
	mu     sync.Mutex
	home   *translation
	peers  map[netip.AddrPort]*translation
	order  []netip.AddrPort // the peers but the first, first reached first
	own    Socket           // instead of the shared ones
	ownEnd func()
	closed bool

	until atomic.Int64 // the deadline of the writes, by now, 0 for none

	queueMu  sync.Mutex
	queue    []datagram
	bytes    int
	deadline time.Time
	timer    *time.Timer
	fires    time.Time // when the timer goes off
	done     bool
	ready    *sync.Cond
}

var _ net.PacketConn = (*Conn)(nil)

// Listen opens a flow whose first peer is peer. key names, by comparison,
// all a socket to a peer is bound by; bind opens one.
func Listen(config Config, peer netip.AddrPort, key func(netip.AddrPort) any, bind Binder) (*Conn, error) {
	c := &Conn{config: config, key: key, bind: bind, peers: make(map[netip.AddrPort]*translation)}
	c.ready = sync.NewCond(&c.queueMu)
	if config.Mode == Auto {
		return c, nil // the first datagram decides
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, err := c.translate(netip.AddrPortFrom(peer.Addr().Unmap(), peer.Port())); err != nil {
		return nil, err
	}
	return c, nil
}

// translate gives the translation the flow reaches peer by: the one it has,
// else one on its first peer's socket, else on another. Under mu.
func (c *Conn) translate(peer netip.AddrPort) (*translation, error) {
	if t := c.peers[peer]; t != nil {
		return t, nil
	}
	type poolKey struct {
		timeouts Timeouts
		bound    any
	}
	key := poolKey{c.config.Timeouts, c.key(peer)}
	var t *translation
	if c.home != nil && c.home.shared.pool.key == any(key) {
		tables.Lock()
		t = c.home.shared.claim(peer, c)
		tables.Unlock()
	}
	if t == nil {
		var err error
		if t, err = take(key, c.config.Timeouts, c.bind, peer, c); err != nil {
			warnBind(err)
			return nil, err
		}
	}
	c.peers[peer] = t
	if c.home == nil {
		c.home = t
		return t, nil
	}
	c.order = append(c.order, peer)
	if len(c.order) >= maxPeers {
		oldest := c.order[0]
		c.order = c.order[1:]
		evicted := c.peers[oldest]
		delete(c.peers, oldest)
		tables.Lock()
		evicted.shared.release(oldest, evicted)
		tables.Unlock()
	}
	return t, nil
}

func (c *Conn) WriteTo(b []byte, addr net.Addr) (int, error) {
	udpAddr, ok := addr.(*net.UDPAddr)
	if !ok || udpAddr == nil {
		return 0, errors.New("udpnat: not a UDP address")
	}
	peer := udpAddr.AddrPort()
	peer = netip.AddrPortFrom(peer.Addr().Unmap(), peer.Port())

	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return 0, net.ErrClosed
	}
	if c.late() {
		c.mu.Unlock()
		return 0, os.ErrDeadlineExceeded
	}
	if c.config.Mode == Auto && c.own == nil && c.home == nil && bindingRequest(b) {
		socket, closed, err := c.bind(peer)
		if err != nil {
			c.mu.Unlock()
			warnBind(err)
			return 0, err
		}
		c.own, c.ownEnd = socket, closed
		go c.receiveOwn(socket)
	}
	if own := c.own; own != nil {
		c.mu.Unlock()
		if c.late() { // the socket took its time
			return 0, os.ErrDeadlineExceeded
		}
		return own.WriteToUDPAddrPort(b, peer)
	}
	t, err := c.translate(peer)
	if err != nil {
		c.mu.Unlock()
		return 0, err
	}
	if c.late() {
		c.mu.Unlock()
		return 0, os.ErrDeadlineExceeded
	}
	if t.opened.Load() {
		c.mu.Unlock()
		n, err := t.shared.WriteToUDPAddrPort(b, peer)
		if err == nil {
			t.sent(now())
		}
		return n, err
	}
	// The first sends open the peer: before them, for the reply may beat their
	// return, and not for good unless one succeeds. A send may wait for room,
	// so mu is not held over it.
	t.opening++
	t.sent(now())
	c.mu.Unlock()
	n, err := t.shared.WriteToUDPAddrPort(b, peer)
	c.mu.Lock()
	defer c.mu.Unlock()
	t.opening--
	if err == nil {
		t.opened.Store(true)
		t.sent(now())
	} else if t.opening == 0 && !t.opened.Load() {
		t.first.Store(0)
	}
	return n, err
}

// late tells whether the deadline of the writes has passed.
func (c *Conn) late() bool {
	until := c.until.Load()
	return until != 0 && now() >= until
}

// receiveOwn reads the socket of a flow that shares none.
func (c *Conn) receiveOwn(socket Socket) {
	buf := pool.Get(pool.UDPBufferSize) // as upstream reads one
	defer func() { _ = pool.Put(buf) }()
	for {
		n, peer, err := socket.ReadFromUDPAddrPort(buf)
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			time.Sleep(time.Millisecond)
			continue
		}
		c.push(buf[:n], netip.AddrPortFrom(peer.Addr().Unmap(), peer.Port()))
	}
}

func (c *Conn) push(b []byte, from netip.AddrPort) {
	c.queueMu.Lock()
	defer c.queueMu.Unlock()
	cost := len(b) + datagramCost
	if c.done || len(c.queue) > 0 && c.bytes+cost > queueBytes {
		return
	}
	data := pool.Get(len(b))
	copy(data, b)
	c.queue = append(c.queue, datagram{data, from})
	c.bytes += cost
	c.ready.Signal()
}

func (c *Conn) next() (datagram, error) {
	c.queueMu.Lock()
	defer c.queueMu.Unlock()
	for {
		if c.done {
			return datagram{}, net.ErrClosed
		}
		if !c.deadline.IsZero() && !time.Now().Before(c.deadline) {
			return datagram{}, os.ErrDeadlineExceeded
		}
		if len(c.queue) > 0 {
			d := c.queue[0]
			c.queue[0] = datagram{}
			if c.queue = c.queue[1:]; len(c.queue) == 0 {
				c.queue = nil
			}
			c.bytes -= len(d.data) + datagramCost
			return d, nil
		}
		c.ready.Wait()
	}
}

func (c *Conn) ReadFrom(b []byte) (int, net.Addr, error) {
	d, err := c.next()
	if err != nil {
		return 0, nil, err
	}
	n := copy(b, d.data)
	_ = pool.Put(d.data)
	return n, net.UDPAddrFromAddrPort(d.from), nil
}

// WaitReadFrom gives the datagram itself; put takes it back.
func (c *Conn) WaitReadFrom() (data []byte, put func(), addr net.Addr, err error) {
	d, err := c.next()
	if err != nil {
		return nil, nil, nil, err
	}
	return d.data, func() { _ = pool.Put(d.data) }, net.UDPAddrFromAddrPort(d.from), nil
}

func (c *Conn) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return nil
	}
	c.closed = true

	c.queueMu.Lock()
	c.done = true
	for _, d := range c.queue {
		_ = pool.Put(d.data)
	}
	c.queue = nil
	if c.timer != nil {
		c.timer.Stop()
	}
	c.ready.Broadcast()
	c.queueMu.Unlock()

	if c.own != nil {
		err := c.own.Close()
		if c.ownEnd != nil {
			c.ownEnd()
		}
		return err
	}
	tables.Lock()
	defer tables.Unlock()
	for peer, t := range c.peers {
		t.shared.release(peer, t)
	}
	c.peers = nil
	return nil
}

func (c *Conn) LocalAddr() net.Addr {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch {
	case c.own != nil:
		return c.own.LocalAddr()
	case c.home != nil:
		return c.home.shared.LocalAddr()
	}
	return &net.UDPAddr{IP: net.IPv4zero}
}

func (c *Conn) SetReadDeadline(t time.Time) error {
	c.queueMu.Lock()
	defer c.queueMu.Unlock()
	if c.done {
		return net.ErrClosed
	}
	// The tunnel moves it on with every packet: a timer set for sooner finds
	// out when it goes off, and no reader is woken.
	sooner := !t.IsZero() && (c.timer == nil || t.Before(c.fires))
	c.deadline = t
	if sooner {
		c.setTimer()
	}
	return nil
}

// setTimer wakes the readers at the deadline. Under queueMu.
func (c *Conn) setTimer() {
	c.fires = c.deadline
	if c.timer == nil {
		c.timer = time.AfterFunc(time.Until(c.fires), c.wake)
	} else {
		c.timer.Reset(time.Until(c.fires))
	}
}

func (c *Conn) wake() {
	c.queueMu.Lock()
	defer c.queueMu.Unlock()
	switch {
	case c.done:
	case c.deadline.IsZero():
		c.fires = time.Now().Add(100 * 365 * 24 * time.Hour) // none is set
	case time.Now().Before(c.deadline):
		c.setTimer()
	default:
		c.fires = time.Now().Add(100 * 365 * 24 * time.Hour)
		c.ready.Broadcast()
	}
}

// SetWriteDeadline ends the writes that would send at t or later. One that is
// at the socket goes on: the socket is of other flows too, and a datagram does
// not wait there for long.
func (c *Conn) SetWriteDeadline(t time.Time) error {
	c.queueMu.Lock()
	defer c.queueMu.Unlock()
	if c.done {
		return net.ErrClosed
	}
	until := int64(0)
	if !t.IsZero() {
		left := int64(time.Until(t))
		if left > 1<<62 {
			left = 1 << 62
		}
		if until = now() + left; until == 0 {
			until = -1
		}
	}
	c.until.Store(until)
	return nil
}

func (c *Conn) SetDeadline(t time.Time) error {
	if err := c.SetWriteDeadline(t); err != nil {
		return err
	}
	return c.SetReadDeadline(t)
}
