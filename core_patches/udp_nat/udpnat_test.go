package udpnat

import (
	"bytes"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"runtime"
	"sync"
	"testing"
	"time"
)

const hold = 300 * time.Millisecond

func portRestricted() Config {
	return Config{PortRestricted, Timeouts{hold, 2 * hold}}
}

// bench is one pool, on loopback.
type bench struct {
	t      *testing.T
	config Config
	mu     sync.Mutex
	opened int
	open   int
	err    error
	epoch  int
}

func newBench(t *testing.T, config Config) *bench {
	old := runtime.GOMAXPROCS(1) // one socket until a peer is taken on it
	b := &bench{t: t, config: config}
	t.Cleanup(func() {
		runtime.GOMAXPROCS(old)
		b.eventually("every socket's end", func() bool {
			b.mu.Lock()
			defer b.mu.Unlock()
			return b.open == 0 || t.Failed()
		})
	})
	return b
}

func (b *bench) eventually(what string, ok func() bool) {
	b.t.Helper()
	for end := time.Now().Add(5 * time.Second); !ok(); time.Sleep(time.Millisecond) {
		if time.Now().After(end) {
			b.t.Fatal("not reached: " + what)
		}
	}
}

type benchKey struct {
	b     *bench
	epoch int
}

func (b *bench) key(netip.AddrPort) any {
	b.mu.Lock()
	defer b.mu.Unlock()
	return benchKey{b, b.epoch}
}

func (b *bench) bind(netip.AddrPort) (Socket, func(), error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.err != nil {
		return nil, nil, b.err
	}
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return nil, nil, err
	}
	b.opened++
	b.open++
	return c, func() {
		b.mu.Lock()
		b.open--
		b.mu.Unlock()
	}, nil
}

func (b *bench) sockets() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.open
}

func (b *bench) peer() *net.UDPConn {
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		b.t.Fatal(err)
	}
	b.t.Cleanup(func() { c.Close() })
	return c
}

func addrOf(c *net.UDPConn) netip.AddrPort { return c.LocalAddr().(*net.UDPAddr).AddrPort() }

func (b *bench) flow(to *net.UDPConn) *Conn {
	b.t.Helper()
	c, err := Listen(b.config, addrOf(to), b.key, b.bind)
	if err != nil {
		b.t.Fatal(err)
	}
	b.t.Cleanup(func() { c.Close() })
	return c
}

// send sends from the flow and gives the port it came from.
func (b *bench) send(c *Conn, to *net.UDPConn, text string) netip.AddrPort {
	b.t.Helper()
	if _, err := c.WriteTo([]byte(text), to.LocalAddr()); err != nil {
		b.t.Fatal(err)
	}
	buf := make([]byte, 2048)
	to.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, from, err := to.ReadFromUDPAddrPort(buf)
	if err != nil || string(buf[:n]) != text {
		b.t.Fatalf("the peer got %q, %v; want %q", buf[:n], err, text)
	}
	return from
}

// hears gives what the flow gets within a moment, "" for nothing.
func hears(c *Conn) string {
	c.SetReadDeadline(time.Now().Add(60 * time.Millisecond))
	buf := make([]byte, 2048)
	n, from, err := c.ReadFrom(buf)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return ""
	}
	if err != nil {
		return err.Error()
	}
	return fmt.Sprint(from.(*net.UDPAddr).Port, " ", string(buf[:n]))
}

func says(from *net.UDPConn, text string) string {
	return fmt.Sprint(addrOf(from).Port(), " ", text)
}

func want(t *testing.T, what string, got, want any) {
	t.Helper()
	if got != want {
		t.Fatalf("%s: got %v, want %v", what, got, want)
	}
}

func TestUDPNatFlowsShareAPortUnlessTheyShareAPeer(t *testing.T) {
	b := newBench(t, portRestricted())
	p, q := b.peer(), b.peer()
	one, two, three := b.flow(p), b.flow(q), b.flow(p)
	at1, at2, at3 := b.send(one, p, "1"), b.send(two, q, "2"), b.send(three, p, "3")
	want(t, "different peers", at1, at2)
	if at3 == at1 {
		t.Fatal("two flows to one peer share a port")
	}
	p.WriteToUDPAddrPort([]byte("to 1"), at1)
	p.WriteToUDPAddrPort([]byte("to 3"), at3)
	q.WriteToUDPAddrPort([]byte("to 2"), at2)
	want(t, "one", hears(one), says(p, "to 1"))
	want(t, "two", hears(two), says(q, "to 2"))
	want(t, "three", hears(three), says(p, "to 3"))
	want(t, "one again", hears(one), "")
}

func TestUDPNatPeerIsHeardOnlyAfterASend(t *testing.T) {
	b := newBench(t, portRestricted())
	p, stranger := b.peer(), b.peer()
	c := b.flow(p)
	port := c.LocalAddr().(*net.UDPAddr).AddrPort()
	p.WriteToUDPAddrPort([]byte("early"), port)
	want(t, "before a send", hears(c), "")
	want(t, "the port", b.send(c, p, "x"), port)
	stranger.WriteToUDPAddrPort([]byte("hi"), port)
	want(t, "a stranger", hears(c), "")
	want(t, "a new peer's port", b.send(c, stranger, "y"), port)
	stranger.WriteToUDPAddrPort([]byte("hi"), port)
	want(t, "a peer sent to", hears(c), says(stranger, "hi"))
}

// A flow's new peers go from its own port, whichever of a pool's it is.
func TestUDPNatAFlowKeepsItsPort(t *testing.T) {
	b := newBench(t, portRestricted())
	p := b.peer()
	var flows []*Conn
	var ports []netip.AddrPort
	for i := 0; i < 12; i++ {
		c := b.flow(p)
		flows, ports = append(flows, c), append(ports, b.send(c, p, "x"))
	}
	for i, c := range flows {
		want(t, "a new peer's port", b.send(c, b.peer(), "y"), ports[i])
	}
}

// A failed first send opens nothing, a failed later one closes nothing.
func TestUDPNatAFailedSend(t *testing.T) {
	b := newBench(t, portRestricted())
	p := b.peer()
	c := b.flow(p)
	big := make([]byte, 70000)
	if _, err := c.WriteTo(big, p.LocalAddr()); err == nil {
		t.Fatal("70000 bytes went out")
	}
	port := c.LocalAddr().(*net.UDPAddr).AddrPort()
	p.WriteToUDPAddrPort([]byte("a"), port)
	want(t, "after a failed send", hears(c), "")
	b.send(c, p, "x")
	c.WriteTo(big, p.LocalAddr())
	p.WriteToUDPAddrPort([]byte("b"), port)
	want(t, "after one that went", hears(c), says(p, "b"))
}

// A late reply to an ended flow reaches no other flow and keeps the port
// from it; when the hold ends the port serves the peer again.
func TestUDPNatHoldsAnEndedFlowsPeer(t *testing.T) {
	b := newBench(t, portRestricted())
	p, q := b.peer(), b.peer()
	one, stays := b.flow(p), b.flow(q)
	at := b.send(one, p, "1")
	want(t, "the shared port", b.send(stays, q, "s"), at)
	one.Close()
	two := b.flow(p)
	if b.send(two, p, "2") == at {
		t.Fatal("a held peer was given to another flow")
	}
	time.Sleep(hold * 2 / 3)
	p.WriteToUDPAddrPort([]byte("late"), at) // and it holds for longer
	want(t, "another flow", hears(two), "")
	want(t, "the flow that stays", hears(stays), "")
	time.Sleep(hold / 2)
	three := b.flow(p)
	if b.send(three, p, "3") == at {
		t.Fatal("a late reply did not keep the peer held")
	}
	b.eventually("the hold's end", func() bool {
		tables.RLock()
		defer tables.RUnlock()
		return len(stays.home.shared.held) == 0
	})
	want(t, "sockets", b.sockets(), 3)
}

// A socket outlives its last flow for as long as its peers are held, and no
// longer; one that never sent holds nothing.
func TestUDPNatSocketLivesWhileHeld(t *testing.T) {
	b := newBench(t, portRestricted())
	p := b.peer()
	idle := b.flow(p)
	idle.Close()
	want(t, "after a flow that sent nothing", b.sockets(), 0)
	c := b.flow(p)
	b.send(c, p, "x")
	c.Close()
	want(t, "while held", b.sockets(), 1)
	time.Sleep(hold / 2)
	want(t, "still held", b.sockets(), 1)
	b.eventually("the socket's end", func() bool { return b.sockets() == 0 })
	b.send(b.flow(p), p, "again")
}

func TestUDPNatTranslationEndsAsConntrackEndsIt(t *testing.T) {
	timeouts := Timeouts{30 * time.Second, 120 * time.Second}
	s := func(n float64) int64 { return int64(n*float64(time.Second)) + 1 }
	for _, tc := range []struct {
		name  string
		track func(*translation)
		ends  float64
	}{
		{"never sent", func(*translation) {}, 0},
		{"no reply", func(t *translation) { t.sent(s(0)); t.sent(s(10)) }, 40},
		{"a reply last", func(t *translation) { t.sent(s(0)); t.received(s(10)) }, 40},
		{"soon over", func(t *translation) { t.sent(s(0)); t.received(s(0.5)); t.sent(s(1)) }, 31},
		{"a stream", func(t *translation) { t.sent(s(0)); t.received(s(1)); t.sent(s(3)) }, 123},
	} {
		tr := &translation{}
		tc.track(tr)
		if tc.ends > 0 && !tr.lasts(timeouts, s(tc.ends-0.1)) || tr.lasts(timeouts, s(tc.ends+0.1)) {
			t.Fatalf("%s: does not end at %v s", tc.name, tc.ends)
		}
	}
}

func TestUDPNatAuto(t *testing.T) {
	config := portRestricted()
	config.Mode = Auto
	b := newBench(t, config)
	p, stranger := b.peer(), b.peer()
	stun := string(append([]byte{0, 1, 0, 0}, make([]byte, 16)...))

	call := b.flow(p)
	want(t, "sockets before a datagram", b.sockets(), 0)
	at := b.send(call, p, stun)
	stranger.WriteToUDPAddrPort([]byte("peer"), at)
	want(t, "a call hears anyone", hears(call), says(stranger, "peer"))
	want(t, "and keeps its port", b.send(call, stranger, "x"), at)

	one, two := b.flow(p), b.flow(stranger)
	shared := b.send(one, p, "quic")
	want(t, "the rest share", b.send(two, stranger, "quic"), shared)
	b.send(one, p, stun) // not the first
	call2 := b.flow(p)
	call2.Close()
	if _, err := call2.WriteTo([]byte("x"), p.LocalAddr()); !errors.Is(err, net.ErrClosed) {
		t.Fatal(err)
	}
	call.Close()
	want(t, "a call holds nothing", b.sockets(), 1)
}

func TestUDPNatBindingRequest(t *testing.T) {
	request := func(length, rest int) []byte {
		return append([]byte{0, 1, byte(length >> 8), byte(length)}, make([]byte, 16+rest)...)
	}
	for _, tc := range []struct {
		b    []byte
		want bool
	}{
		{request(0, 0), true}, {request(8, 8), true}, {request(300, 300), true},
		{request(6, 6), false}, {request(8, 4), false}, {request(0, 0)[:19], false},
		{append([]byte{1}, request(0, 0)[1:]...), false}, {nil, false},
	} {
		if got := bindingRequest(tc.b); got != tc.want {
			t.Fatalf("%x: %v", tc.b, got)
		}
	}
}

func TestUDPNatEnvironment(t *testing.T) {
	for _, tc := range []struct {
		env  map[string]string
		mode Mode
	}{
		{nil, FullCone}, {map[string]string{"UDP_NAT": "fullcone"}, FullCone}, {map[string]string{"UDP_NAT": "yes"}, FullCone},
		{map[string]string{"UDP_NAT": "portRestricted"}, PortRestricted}, {map[string]string{"UDP_NAT": " portrestricted "}, PortRestricted},
		{map[string]string{"UDP_NAT": "auto"}, Auto},
	} {
		if got := parse(func(k string) string { return tc.env[k] }); got.Mode != tc.mode || got.Timeouts.Unreplied <= 0 || got.Timeouts.Stream <= 0 {
			t.Fatalf("%v: %+v", tc.env, got)
		}
	}
	got := parse(func(k string) string {
		return map[string]string{"UDP_NAT": "auto", "UDP_NAT_TIMEOUT": "7", "UDP_NAT_STREAM_TIMEOUT": "70"}[k]
	})
	want(t, "timeouts", got.Timeouts, Timeouts{7 * time.Second, 70 * time.Second})
	at := func(s string) netip.AddrPort { return netip.MustParseAddrPort(s) }
	want(t, "443", got.Shares(at("192.0.2.1:443")), true)
	want(t, "DNS", got.Shares(at("192.0.2.1:53")), false)
	want(t, "NTP", got.Shares(at("[2001:db8::1]:123")), false)
	want(t, "fullcone", Config{}.Shares(at("192.0.2.1:443")), false)
}

// Past maxPeers the peer reached first is given back; it is reached again.
func TestUDPNatBoundsAFlowsPeers(t *testing.T) {
	old := maxPeers
	maxPeers = 4
	defer func() { maxPeers = old }()
	b := newBench(t, portRestricted())
	home := b.peer()
	c := b.flow(home)
	at := b.send(c, home, "x")
	peers := []*net.UDPConn{b.peer(), b.peer(), b.peer(), b.peer(), b.peer()}
	for _, p := range peers {
		want(t, "a peer's port", b.send(c, p, "x"), at)
	}
	want(t, "peers", len(c.peers), 4)
	peers[0].WriteToUDPAddrPort([]byte("x"), at)
	want(t, "one given back", hears(c), "")
	want(t, "sent to again", b.send(c, peers[0], "y"), at)
	peers[0].WriteToUDPAddrPort([]byte("z"), at)
	want(t, "heard again", hears(c), says(peers[0], "z"))
	home.WriteToUDPAddrPort([]byte("h"), at)
	want(t, "the first peer", hears(c), says(home, "h"))
}

func TestUDPNatAFullSocketTakesNoNewPeer(t *testing.T) {
	old := maxHeld
	maxHeld = 2
	defer func() { maxHeld = old }()
	b := newBench(t, portRestricted())
	p, q, r := b.peer(), b.peer(), b.peer()
	one, two := b.flow(p), b.flow(q)
	at := b.send(one, p, "1")
	want(t, "two", b.send(two, q, "2"), at)
	one.Close()
	two.Close()
	if b.send(b.flow(r), r, "3") == at {
		t.Fatal("a full socket took a new peer")
	}
}

func TestUDPNatQueueIsBounded(t *testing.T) {
	c, _ := Listen(Config{Mode: Auto}, netip.AddrPort{}, nil, nil)
	from := netip.MustParseAddrPort("192.0.2.1:1")
	for i := 0; i < 1000; i++ {
		c.push(make([]byte, 1000), from)
	}
	want(t, "datagrams", len(c.queue), queueBytes/(1000+datagramCost))
	c.push(nil, from)
	for len(c.queue) > 0 {
		c.ReadFrom(make([]byte, 10))
	}
	want(t, "bytes", c.bytes, 0)
	c.push(nil, from)
	if n, _, err := c.ReadFrom(make([]byte, 10)); n != 0 || err != nil {
		t.Fatal(n, err)
	}
	c.push([]byte("x"), from)
	c.Close()
	if _, _, _, err := c.WaitReadFrom(); !errors.Is(err, net.ErrClosed) {
		t.Fatal(err)
	}
}

// The deadline moves on without waking a reader, and ends one that waits;
// so does Close.
func TestUDPNatDeadlines(t *testing.T) {
	c, _ := Listen(Config{Mode: Auto}, netip.AddrPort{}, nil, nil)
	read := func() (time.Duration, error) {
		start := time.Now()
		_, _, _, err := c.WaitReadFrom()
		return time.Since(start), err
	}
	c.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	go func() {
		for i := 0; i < 10; i++ {
			time.Sleep(10 * time.Millisecond)
			c.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
		}
	}()
	if took, err := read(); !errors.Is(err, os.ErrDeadlineExceeded) || took < 140*time.Millisecond || took > time.Second {
		t.Fatal(took, err)
	}
	c.SetReadDeadline(time.Now().Add(time.Hour))
	time.AfterFunc(20*time.Millisecond, func() { c.SetReadDeadline(time.Now().Add(20 * time.Millisecond)) })
	if took, err := read(); !errors.Is(err, os.ErrDeadlineExceeded) || took > time.Second {
		t.Fatal(took, err)
	}
	c.SetReadDeadline(time.Time{})
	time.AfterFunc(20*time.Millisecond, func() { c.Close() })
	if took, err := read(); !errors.Is(err, net.ErrClosed) || took > time.Second {
		t.Fatal(took, err)
	}
}

// A write past its deadline sends nothing and opens no peer; a new deadline
// lets it go again. SetDeadline is for both directions.
func TestUDPNatWriteDeadline(t *testing.T) {
	auto := portRestricted()
	auto.Mode = Auto
	stun := string(append([]byte{0, 1, 0, 0}, make([]byte, 16)...)) // takes a socket of its own
	for _, first := range []struct {
		config Config
		text   string
	}{{portRestricted(), "before"}, {auto, "before"}, {auto, stun}} {
		b := newBench(t, first.config)
		p, q := b.peer(), b.peer()
		c := b.flow(p)
		b.send(c, p, first.text)
		for name, set := range map[string]func(time.Time) error{"SetWriteDeadline": c.SetWriteDeadline, "SetDeadline": c.SetDeadline} {
			for _, to := range []*net.UDPConn{p, q} {
				if err := set(time.Now().Add(-time.Second)); err != nil {
					t.Fatal(err)
				}
				if n, err := c.WriteTo([]byte("late"), to.LocalAddr()); n != 0 || !errors.Is(err, os.ErrDeadlineExceeded) {
					t.Fatalf("%s: a late write gives %d, %v", name, n, err)
				}
				if err := set(time.Now().Add(time.Hour)); err != nil {
					t.Fatal(err)
				}
				b.send(c, to, "in time") // and "late" has not come before it
			}
			set(time.Time{})
			b.send(c, p, "no deadline")
		}
		c.SetDeadline(time.Now().Add(-time.Second))
		if _, _, err := c.ReadFrom(make([]byte, 1)); !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatal("SetDeadline and a read:", err)
		}
		c.SetReadDeadline(time.Time{})
		if _, err := c.WriteTo([]byte("late"), p.LocalAddr()); !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatal("SetReadDeadline moved the writes:", err)
		}
		c.Close()
		if err := c.SetWriteDeadline(time.Time{}); !errors.Is(err, net.ErrClosed) {
			t.Fatal("a closed flow:", err)
		}
	}
}

// The time a flow's socket takes to open counts: nothing goes past the
// deadline.
func TestUDPNatWriteDeadlineWhileOpening(t *testing.T) {
	auto := portRestricted()
	auto.Mode = Auto
	stun := string(append([]byte{0, 1, 0, 0}, make([]byte, 16)...))
	for _, text := range []string{stun, "through a shared one"} {
		b := newBench(t, auto)
		p := b.peer()
		c, err := Listen(b.config, addrOf(p), b.key, func(peer netip.AddrPort) (Socket, func(), error) {
			time.Sleep(150 * time.Millisecond)
			return b.bind(peer)
		})
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
		c.SetWriteDeadline(time.Now().Add(50 * time.Millisecond))
		if n, err := c.WriteTo([]byte(text), p.LocalAddr()); n != 0 || !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatalf("a write whose socket opened late gives %d, %v", n, err)
		}
		c.SetWriteDeadline(time.Time{})
		b.send(c, p, text) // and what was late has not come before it
	}
}

// waitingSocket sends once it is told how the send ends.
type waitingSocket struct {
	Socket
	sending chan chan error
}

func (s *waitingSocket) WriteToUDPAddrPort(b []byte, addr netip.AddrPort) (int, error) {
	end := make(chan error)
	s.sending <- end
	if err := <-end; err != nil {
		return 0, err
	}
	return s.Socket.WriteToUDPAddrPort(b, addr)
}

// A first send that waits for room holds up nothing else of its flow, and the
// one that fails does not close a peer that another has opened.
func TestUDPNatFirstSendWaits(t *testing.T) {
	b := newBench(t, portRestricted())
	p := b.peer()
	sending := make(chan chan error)
	c, err := Listen(b.config, addrOf(p), b.key, func(peer netip.AddrPort) (Socket, func(), error) {
		socket, closed, err := b.bind(peer)
		return &waitingSocket{socket, sending}, closed, err
	})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	ends := make(chan error, 2)
	write := func() chan error {
		go func() { _, err := c.WriteTo([]byte("x"), p.LocalAddr()); ends <- err }()
		return <-sending
	}
	first, second := write(), write()
	set := make(chan error, 1)
	go func() { set <- c.SetWriteDeadline(time.Now().Add(time.Hour)) }()
	select {
	case err := <-set:
		want(t, "SetWriteDeadline", err, nil)
	case <-time.After(2 * time.Second):
		t.Fatal("SetWriteDeadline waits for the send")
	}
	port := c.LocalAddr().(*net.UDPAddr).AddrPort()
	refused := errors.New("no room")
	second <- nil
	want(t, "the send that went", <-ends, nil)
	first <- refused
	want(t, "the one that did not", <-ends, refused)
	p.WriteToUDPAddrPort([]byte("reply"), port)
	want(t, "the reply", hears(c), says(p, "reply"))
}

// After a change of what sockets are bound by, new peers get new sockets and
// known ones keep theirs.
func TestUDPNatNewBinding(t *testing.T) {
	b := newBench(t, portRestricted())
	p, q := b.peer(), b.peer()
	c := b.flow(p)
	at := b.send(c, p, "x")
	b.mu.Lock()
	b.epoch++
	b.mu.Unlock()
	if b.send(c, q, "x") == at {
		t.Fatal("a new peer went by the old binding")
	}
	want(t, "a known peer", b.send(c, p, "y"), at)
}

func TestUDPNatNoPortLeft(t *testing.T) {
	b := newBench(t, portRestricted())
	p, q := b.peer(), b.peer()
	c := b.flow(p)
	b.send(c, p, "x")
	b.mu.Lock()
	b.err = errors.New("address in use")
	b.mu.Unlock()
	if _, err := Listen(b.config, addrOf(p), b.key, b.bind); err == nil {
		t.Fatal("a flow to a taken peer got no port and no error")
	}
	b.send(c, q, "goes on")
}

// Many flows to few peers, which answer at once and again late: each hears
// only its own answers, and nothing is left.
func TestUDPNatFlowsHearOnlyTheirOwn(t *testing.T) {
	b := newBench(t, portRestricted())
	runtime.GOMAXPROCS(4)
	var peers []*net.UDPConn
	for i := 0; i < 8; i++ {
		p := b.peer()
		peers = append(peers, p)
		go func() {
			buf := make([]byte, 2048)
			for {
				n, from, err := p.ReadFromUDPAddrPort(buf)
				if err != nil {
					return
				}
				late := bytes.Clone(buf[:n])
				p.WriteToUDPAddrPort(late, from)
				time.AfterFunc(20*time.Millisecond, func() { p.WriteToUDPAddrPort(late, from) })
			}
		}()
	}
	var wg sync.WaitGroup
	for w := 0; w < 16; w++ {
		w := w
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 40; i++ {
				c, err := Listen(b.config, addrOf(peers[(w+i)%8]), b.key, b.bind)
				if err != nil {
					t.Error(err)
					return
				}
				mine := fmt.Sprint(w, "/", i)
				for j := 0; j < 3; j++ {
					c.WriteTo([]byte(mine), peers[(w+i+j)%8].LocalAddr())
				}
				c.SetReadDeadline(time.Now().Add(5 * time.Second))
				for j := 0; j < 3; j++ {
					data, put, _, err := c.WaitReadFrom()
					if err != nil || string(data) != mine {
						t.Errorf("flow %s heard %q, %v", mine, data, err)
					}
					if put != nil {
						put()
					}
				}
				c.Close()
			}
		}()
	}
	wg.Wait()
	if b.opened >= 16*40 {
		t.Fatalf("%d sockets for %d flows", b.opened, 16*40)
	}
}
