package tunnel

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/common/pool"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"

	"golang.org/x/exp/slices"
)

// routeOut is an outbound that records what reaches it and answers.
type routeOut struct {
	C.Proxy // nil: the tunnel calls only what follows
	name    string
	dialErr error
	reject  bool
	slow    time.Duration
	resolve func(context.Context, *C.Metadata) error

	mu    sync.Mutex
	conns []*routeConn
	dials int
	meta  []C.Metadata
}

func (o *routeOut) Name() string                     { return o.name }
func (o *routeOut) Type() C.AdapterType              { return C.Direct }
func (o *routeOut) SupportUDP() bool                 { return true }
func (o *routeOut) Unwrap(*C.Metadata, bool) C.Proxy { return nil }
func (o *routeOut) DialContext(context.Context, *C.Metadata) (C.Conn, error) {
	return nil, errors.New("no TCP here")
}

func (o *routeOut) ListenPacketContext(ctx context.Context, metadata *C.Metadata) (C.PacketConn, error) {
	time.Sleep(o.slow)
	o.mu.Lock()
	defer o.mu.Unlock()
	o.dials++
	if o.dialErr != nil {
		return nil, o.dialErr
	}
	if !metadata.DstIP.IsValid() {
		metadata.DstIP = netip.MustParseAddr("192.0.2.200")
	}
	c := &routeConn{out: o, in: make(chan routeReply, 4096), done: make(chan struct{})}
	if o.reject {
		c.Close()
	}
	o.conns = append(o.conns, c)
	o.meta = append(o.meta, *metadata)
	return c, nil
}

// got lists what each flow of the outbound was sent, "address payload".
func (o *routeOut) got() (flows [][]string) {
	o.mu.Lock()
	defer o.mu.Unlock()
	for _, c := range o.conns {
		c.mu.Lock()
		flows = append(flows, append([]string(nil), c.sent...))
		c.mu.Unlock()
	}
	return
}

func (o *routeOut) conn(i int) *routeConn {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.conns[i]
}

type routeReply struct {
	data []byte
	from net.Addr
}

type routeConn struct {
	C.PacketConn
	out  *routeOut
	in   chan routeReply
	once sync.Once
	done chan struct{}
	mu   sync.Mutex
	sent []string
}

func (c *routeConn) WriteTo(b []byte, to net.Addr) (int, error) {
	c.mu.Lock()
	c.sent = append(c.sent, to.String()+" "+string(b))
	c.mu.Unlock()
	if c.out.reject {
		return len(b), nil
	}
	select {
	case c.in <- routeReply{[]byte(c.out.name + ":" + string(b)), to}:
	default:
	}
	return len(b), nil
}

func (c *routeConn) WaitReadFrom() ([]byte, func(), net.Addr, error) {
	select {
	case r := <-c.in:
		return r.data, nil, r.from, nil
	case <-c.done:
		return nil, nil, nil, net.ErrClosed
	}
}

func (c *routeConn) ResolveUDP(ctx context.Context, metadata *C.Metadata) error {
	if c.out.resolve != nil {
		return c.out.resolve(ctx, metadata)
	}
	metadata.DstIP = netip.MustParseAddr("192.0.2.201")
	return nil
}
func (c *routeConn) Close() error                    { c.once.Do(func() { close(c.done) }); return nil }
func (c *routeConn) SetReadDeadline(time.Time) error { return nil }
func (c *routeConn) LocalAddr() net.Addr             { return &net.UDPAddr{} }
func (c *routeConn) Chains() C.Chain                 { return C.Chain{c.out.name} }
func (c *routeConn) ProviderChains() C.Chain         { return nil }
func (c *routeConn) RemoteDestination() string       { return "" }

// routeRule sends what it matches to an outbound.
type routeRule struct {
	C.Rule
	to    string
	match func(*C.Metadata, C.RuleMatchHelper) bool
}

func (r routeRule) Match(m *C.Metadata, h C.RuleMatchHelper) (bool, string) {
	return r.match(m, h), r.to
}
func (r routeRule) RuleType() C.RuleType { return C.MATCH }
func (r routeRule) Payload() string      { return "" }

func toNet(prefix, to string) C.Rule {
	p := netip.MustParsePrefix(prefix)
	return routeRule{to: to, match: func(m *C.Metadata, _ C.RuleMatchHelper) bool {
		return m.DstIP.IsValid() && p.Contains(m.DstIP)
	}}
}

func toAll(to string) C.Rule {
	return routeRule{to: to, match: func(*C.Metadata, C.RuleMatchHelper) bool { return true }}
}

// routeSocket is a client's UDP socket.
type routeSocket struct {
	addr *net.UDPAddr
	mu   sync.Mutex
	got  []string
	left int
}

type routePacket struct {
	s    *routeSocket
	data []byte
	once *sync.Once
}

func (p routePacket) Data() []byte { return p.data }
func (p routePacket) Drop() {
	p.once.Do(func() { p.s.mu.Lock(); p.s.left--; p.s.mu.Unlock() })
}
func (p routePacket) LocalAddr() net.Addr { return p.s.addr }
func (p routePacket) WriteBack(b []byte, from net.Addr) (int, error) {
	p.s.mu.Lock()
	defer p.s.mu.Unlock()
	p.s.got = append(p.s.got, from.String()+" "+string(b))
	return len(b), nil
}

var routePort = 20000

func newRouteSocket() *routeSocket {
	routePort++
	return &routeSocket{addr: &net.UDPAddr{IP: net.IPv4(10, 0, 0, 1), Port: routePort}}
}

func (s *routeSocket) metadata(to string) *C.Metadata {
	host, port, _ := net.SplitHostPort(to)
	m := &C.Metadata{NetWork: C.UDP, Type: C.TUN, Host: host}
	m.SrcIP, m.SrcPort = netip.MustParseAddr("10.0.0.1"), uint16(s.addr.Port)
	fmt.Sscan(port, &m.DstPort)
	return m
}

func (s *routeSocket) send(to, data string) {
	s.mu.Lock()
	s.left++
	s.mu.Unlock()
	handleUDPConn(C.NewPacketAdapter(routePacket{s, []byte(data), new(sync.Once)}, s.metadata(to)))
}

func (s *routeSocket) source() *udpSource {
	sender, _ := natTable.GetOrCreate(s.addr.String(), func() C.PacketSender { return nil })
	source, _ := sender.(*udpSource)
	if source == nil {
		natTable.Delete(s.addr.String())
	}
	return source
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(5 * time.Second); !ok(); time.Sleep(time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("not reached: " + what)
		}
	}
}

func (s *routeSocket) wait(t *testing.T, answers int) {
	t.Helper()
	eventually(t, fmt.Sprint(answers, " answers"), func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		return len(s.got) >= answers
	})
}

func setRoutes(t *testing.T, rs []C.Rule, outs ...*routeOut) {
	t.Helper()
	oldProxies, oldMode, oldStatus := proxies, mode, status.Load()
	byName := map[string]C.Proxy{}
	for _, o := range outs {
		byName[o.name] = o
	}
	oldRules, oldSub, oldProviders := UpdateRules(rs, nil, map[string]P.RuleProvider{})
	proxies, mode = byName, Rule
	status.Store(Running)
	t.Cleanup(func() {
		for _, o := range outs {
			for i := range o.got() {
				o.conn(i).Close()
			}
		}
		UpdateRules(oldRules, oldSub, oldProviders)
		proxies, mode = oldProxies, oldMode
		status.Store(oldStatus)
	})
}

func flat(flows [][]string) string {
	var out []string
	for _, f := range flows {
		out = append(out, strings.Join(f, ","))
	}
	return strings.Join(out, " | ")
}

// Whatever a socket speaks to first, each destination goes by its own rule,
// and those of one route share a flow.
func TestUDPRoutesEachDestinationByItsRule(t *testing.T) {
	to := []string{"192.0.2.1:1", "198.51.100.1:1", "203.0.113.1:1", "192.0.2.2:2", "198.51.100.2:2"}
	for first := range to {
		direct, proxy, block := &routeOut{name: "DIRECT"}, &routeOut{name: "proxy"}, &routeOut{name: "REJECT", reject: true}
		setRoutes(t, []C.Rule{toNet("192.0.2.0/24", "DIRECT"), toNet("203.0.113.0/24", "REJECT"), toAll("proxy")}, direct, proxy, block)
		s := newRouteSocket()
		s.send(to[first], "x")
		time.Sleep(20 * time.Millisecond)
		for i, d := range to {
			if i != first {
				s.send(d, "x")
			}
		}
		s.wait(t, 4)
		for _, o := range []struct {
			*routeOut
			prefix string
		}{{direct, "192.0.2."}, {proxy, "198.51.100."}} {
			flows := o.got()
			if len(flows) != 1 || len(flows[0]) != 2 {
				t.Fatalf("first %s: %s got %s, want its two destinations in one flow", to[first], o.name, flat(flows))
			}
			for _, p := range flows[0] {
				if !strings.HasPrefix(p, o.prefix) {
					t.Fatalf("first %s: %s got %s", to[first], o.name, p)
				}
			}
		}
		s.mu.Lock()
		for _, g := range s.got {
			if strings.HasPrefix(g, "203.") {
				t.Fatalf("a rejected destination answered: %s", g)
			}
		}
		s.mu.Unlock()
	}
}

// Full cone: whoever writes to a flow's address reaches the socket, and its
// answer goes out of the same address.
func TestUDPRoutesKeepFullCone(t *testing.T) {
	proxy := &routeOut{name: "proxy"}
	setRoutes(t, []C.Rule{toAll("proxy")}, proxy)
	s := newRouteSocket()
	s.send("198.51.100.1:3478", "stun")
	s.wait(t, 1)
	proxy.conn(0).in <- routeReply{[]byte("hello"), &net.UDPAddr{IP: net.IPv4(203, 0, 113, 77), Port: 4000}}
	s.wait(t, 2)
	if s.got[1] != "203.0.113.77:4000 hello" {
		t.Fatal(s.got)
	}
	s.send("203.0.113.77:4000", "answer")
	s.wait(t, 3)
	if f := proxy.got(); len(f) != 1 {
		t.Fatalf("%d flows: %s", len(f), flat(f))
	}
}

// Packets of a destination keep their order while its route is looked up and
// its flow is dialed, whether it opens the flow or joins it.
func TestUDPRoutesKeepTheOrderOfPackets(t *testing.T) {
	proxy := &routeOut{name: "proxy", slow: 30 * time.Millisecond}
	slow := routeRule{to: "proxy", match: func(*C.Metadata, C.RuleMatchHelper) bool {
		time.Sleep(10 * time.Millisecond)
		return true
	}}
	setRoutes(t, []C.Rule{slow}, proxy)
	s := newRouteSocket()
	var a, b []string
	for i := 0; i < 50; i++ {
		s.send("198.51.100.1:1", fmt.Sprint(i))
		s.send("198.51.100.2:1", fmt.Sprint(i))
		a, b = append(a, fmt.Sprint("198.51.100.1:1 ", i)), append(b, fmt.Sprint("198.51.100.2:1 ", i))
		time.Sleep(time.Millisecond)
	}
	s.wait(t, 100)
	flows := proxy.got()
	if len(flows) != 1 {
		t.Fatalf("%d flows", len(flows))
	}
	var gotA, gotB []string
	for _, p := range flows[0] {
		if strings.HasPrefix(p, "198.51.100.1:") {
			gotA = append(gotA, p)
		} else {
			gotB = append(gotB, p)
		}
	}
	if fmt.Sprint(gotA) != fmt.Sprint(a) || fmt.Sprint(gotB) != fmt.Sprint(b) {
		t.Fatalf("order\n%v\n%v", gotA, gotB)
	}
}

// A rule that waits (for DNS) holds only its own destination.
func TestUDPRoutesDoNotWaitForEachOther(t *testing.T) {
	proxy, direct := &routeOut{name: "proxy"}, &routeOut{name: "DIRECT"}
	release := make(chan struct{})
	waits := routeRule{to: "proxy", match: func(m *C.Metadata, _ C.RuleMatchHelper) bool {
		if m.Host != "slow.test" {
			return false
		}
		<-release
		return true
	}}
	setRoutes(t, []C.Rule{waits, toAll("DIRECT")}, proxy, direct)
	s := newRouteSocket()
	s.send("slow.test:1", "x")
	s.send("192.0.2.1:1", "x")
	s.wait(t, 1)
	if f := direct.got(); len(f) != 1 {
		t.Fatal(flat(f))
	}
	close(release)
	s.wait(t, 2)
	if f := proxy.got(); len(f) != 1 || len(f[0]) != 1 {
		t.Fatal(flat(f))
	}
}

// A name that joins a flow is resolved beside it, with the answer its match
// had: the flow's other destinations do not wait, and DNS is asked once.
func TestUDPRoutesResolveBesideTheFlow(t *testing.T) {
	release := make(chan struct{})
	var matched netip.Addr
	proxy := &routeOut{name: "proxy", resolve: func(_ context.Context, m *C.Metadata) error {
		if m.Host == "known.test" {
			matched = m.DstIP
			return nil
		}
		<-release
		m.DstIP = netip.MustParseAddr("192.0.2.202")
		return nil
	}}
	looksUp := routeRule{to: "proxy", match: func(m *C.Metadata, _ C.RuleMatchHelper) bool {
		if m.Host == "known.test" {
			m.DstIP = netip.MustParseAddr("192.0.2.203")
		}
		return true
	}}
	setRoutes(t, []C.Rule{looksUp}, proxy)
	s := newRouteSocket()
	s.send("198.51.100.1:1", "a")
	s.wait(t, 1)
	s.send("slow.test:1", "b")
	time.Sleep(10 * time.Millisecond)
	s.send("198.51.100.1:1", "c")
	s.send("known.test:1", "d")
	s.wait(t, 3)
	close(release)
	s.wait(t, 4)
	s.send("slow.test:1", "e") // by the address it has, though the resolver would block
	s.wait(t, 5)
	if matched != netip.MustParseAddr("192.0.2.203") {
		t.Errorf("the answer of the match was lost: %v", matched)
	}
	f := proxy.got()
	if len(f) != 1 || len(f[0]) != 5 || f[0][3] != "192.0.2.202:1 b" || f[0][4] != "192.0.2.202:1 e" {
		t.Fatal(flat(f))
	}
	if !strings.Contains(flat(f), "192.0.2.203:1 d") {
		t.Fatal(flat(f))
	}
}

// A flow that ends while a name for it is resolved, or that is not dialed,
// or a name without an address, leaves nothing behind.
func TestUDPRoutesResolveWhileTheFlowEnds(t *testing.T) {
	resolving := make(chan struct{}, 9)
	proxy := &routeOut{name: "proxy", resolve: func(ctx context.Context, m *C.Metadata) error {
		if m.Host == "none.test" {
			return errors.New("no such name")
		}
		resolving <- struct{}{}
		<-ctx.Done()
		return ctx.Err()
	}}
	setRoutes(t, []C.Rule{toAll("proxy")}, proxy)
	s := newRouteSocket()
	s.send("198.51.100.1:1", "a")
	s.wait(t, 1)
	s.send("name.test:1", "b")
	<-resolving
	proxy.conn(0).Close()
	s.wait(t, 2) // on a flow of its own, which it opened
	if f := proxy.got(); len(f) != 2 || flat(f) != "198.51.100.1:1 a | 192.0.2.200:1 b" {
		t.Fatal(flat(f))
	}
	s.send("none.test:1", "c")
	eventually(t, "the name is dropped", func() bool {
		source := s.source()
		source.mu.Lock()
		defer source.mu.Unlock()
		return source.pending == 0
	})
	proxy.conn(1).Close()
	eventually(t, "the source ends", func() bool { return s.source() == nil })

	// a name waits for the dial of the flow it joins
	dialing := &routeOut{name: "proxy", slow: 50 * time.Millisecond}
	setRoutes(t, []C.Rule{toAll("proxy")}, dialing)
	s = newRouteSocket()
	s.send("198.51.100.1:1", "a")
	time.Sleep(10 * time.Millisecond)
	s.send("name.test:1", "b")
	s.wait(t, 2)
	// and none joins a flow that ends
	source := s.source()
	source.openOrFind(nil, "proxy").sender.Close()
	source.pending++
	if other := new(udpFlow); source.openOrFind(other, "proxy") != nil || !other.open {
		t.Error("a destination joined a flow that ends")
	}

	broken := &routeOut{name: "proxy", dialErr: errors.New("refused"), slow: 50 * time.Millisecond}
	setRoutes(t, []C.Rule{toAll("proxy")}, broken)
	s = newRouteSocket()
	s.send("198.51.100.1:1", "a")
	time.Sleep(10 * time.Millisecond)
	s.send("name.test:1", "b")
	eventually(t, "the source of the failed dial ends", func() bool {
		s.mu.Lock()
		left := s.left
		s.mu.Unlock()
		return left == 0 && s.source() == nil
	})
}

// Known destinations stay on their flow after a change of the rules, new
// ones go by the new rules.
func TestUDPRoutesAfterARuleChange(t *testing.T) {
	direct, proxy := &routeOut{name: "DIRECT"}, &routeOut{name: "proxy"}
	setRoutes(t, []C.Rule{toAll("DIRECT")}, direct, proxy)
	s := newRouteSocket()
	s.send("192.0.2.1:1", "a")
	s.wait(t, 1)
	UpdateRules([]C.Rule{toAll("proxy")}, nil, map[string]P.RuleProvider{})
	s.send("192.0.2.1:1", "b")
	s.send("192.0.2.2:1", "c")
	s.wait(t, 3)
	if d, p := flat(direct.got()), flat(proxy.got()); d != "192.0.2.1:1 a,192.0.2.1:1 b" || p != "192.0.2.2:1 c" {
		t.Fatalf("DIRECT %s; proxy %s", d, p)
	}
}

// A flow that ends takes along only its own destinations; the entry of the
// NAT table, and with it the TProxy sockets, goes with the last flow.
func TestUDPRoutesEndOneByOne(t *testing.T) {
	direct, proxy := &routeOut{name: "DIRECT"}, &routeOut{name: "proxy"}
	setRoutes(t, []C.Rule{toNet("192.0.2.0/24", "DIRECT"), toAll("proxy")}, direct, proxy)
	s := newRouteSocket()
	s.send("192.0.2.1:1", "a")
	s.send("198.51.100.1:1", "a")
	s.wait(t, 2)
	key := s.addr.String()
	local, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 9})
	if err != nil {
		t.Fatal(err)
	}
	if !natTable.AddForLocalConn(key, "192.0.2.1:1", local) {
		t.Fatal("no entry for the TProxy socket")
	}

	direct.conn(0).Close()
	eventually(t, "the flow's end", func() bool {
		src := s.source()
		src.mu.Lock()
		defer src.mu.Unlock()
		return len(src.flows) == 1 && len(src.known) == 1
	})
	if natTable.GetForLocalConn(key, "192.0.2.1:1") != local {
		t.Fatal("the TProxy socket went with one flow of two")
	}
	s.send("198.51.100.1:1", "b")
	s.send("192.0.2.1:1", "b")
	s.wait(t, 4)
	if d, p := flat(direct.got()), flat(proxy.got()); d != "192.0.2.1:1 a | 192.0.2.1:1 b" || p != "198.51.100.1:1 a,198.51.100.1:1 b" {
		t.Fatalf("DIRECT %s; proxy %s", d, p)
	}

	direct.conn(1).Close()
	proxy.conn(0).Close()
	eventually(t, "the source's end", func() bool { return s.source() == nil })
	if err := local.SetDeadline(time.Now()); err == nil {
		t.Fatal("the TProxy socket is still open")
	}
	s.send("192.0.2.1:1", "c")
	s.wait(t, 5)
}

// A flow that cannot be dialed is forgotten: the next packet dials again,
// and every packet is given back.
func TestUDPRoutesAfterAFailedDial(t *testing.T) {
	direct := &routeOut{name: "DIRECT"}
	broken := &routeOut{name: "proxy", dialErr: C.ErrNotSupport}
	setRoutes(t, []C.Rule{toNet("192.0.2.0/24", "DIRECT"), toAll("proxy")}, direct, broken)
	s := newRouteSocket()
	for i := 1; i <= 3; i++ {
		s.send("198.51.100.1:1", "x")
		eventually(t, "the failed flow's end", func() bool {
			s.mu.Lock()
			defer s.mu.Unlock()
			return s.left == 0
		})
		eventually(t, "the source's end", func() bool { return s.source() == nil })
	}
	broken.mu.Lock()
	dials := broken.dials
	broken.mu.Unlock()
	if dials < 3 {
		t.Fatalf("%d dials", dials)
	}
	s.send("192.0.2.1:1", "x")
	s.wait(t, 1)
}

// A destination the rules fail for leaves nothing behind.
func TestUDPRoutesAfterAFailedMatch(t *testing.T) {
	direct := &routeOut{name: "DIRECT"}
	setRoutes(t, []C.Rule{toAll("DIRECT")}, direct)
	s := newRouteSocket()
	s.left++
	m := s.metadata("192.0.2.1:1")
	m.SpecialProxy = "none"
	handleUDPConn(C.NewPacketAdapter(routePacket{s, []byte("x"), new(sync.Once)}, m))
	eventually(t, "the source's end", func() bool { return s.source() == nil })
	if s.mu.Lock(); s.left != 0 {
		t.Fatal("the packet was not given back")
	}
	s.mu.Unlock()
}

// A source that ended refuses a packet, which then makes a new one.
func TestUDPRoutesRefuseAfterTheEnd(t *testing.T) {
	direct := &routeOut{name: "DIRECT"}
	setRoutes(t, []C.Rule{toAll("DIRECT")}, direct)
	s := newRouteSocket()
	s.send("192.0.2.1:1", "x")
	s.wait(t, 1)
	src := s.source()
	direct.conn(0).Close()
	eventually(t, "the source's end", func() bool { return s.source() == nil })
	if src.send(C.NewPacketAdapter(routePacket{s, []byte("y"), new(sync.Once)}, s.metadata("192.0.2.1:1"))) {
		t.Fatal("an ended source took a packet")
	}
}

// What waits for a match is bounded for each socket, but for its first
// destination, and the room is there again once the match is.
func TestUDPRoutesBoundWhatWaits(t *testing.T) {
	proxy := &routeOut{name: "proxy"}
	release := make(chan struct{})
	setRoutes(t, []C.Rule{routeRule{to: "proxy", match: func(*C.Metadata, C.RuleMatchHelper) bool {
		<-release
		return true
	}}}, proxy)
	big := strings.Repeat("x", 60000)
	const room = udpWaitingBytes / (60000 + udpWaitingPacket)
	var sockets []*routeSocket
	for i := 0; i < 3; i++ {
		s := newRouteSocket()
		sockets = append(sockets, s)
		for j := 0; j < 10; j++ {
			s.send("192.0.2.1:1", big)
		}
		for j := 0; j < 10; j++ {
			s.send(fmt.Sprintf("192.0.2.%d:1", j%4+2), big)
		}
		s.mu.Lock()
		left := s.left
		s.mu.Unlock()
		if left != 10+room {
			t.Fatalf("%d packets of a socket wait, want %d", left, 10+room)
		}
	}
	close(release)
	for _, s := range sockets {
		s.wait(t, 10+room)
		src := s.source()
		src.mu.Lock()
		if src.waiting != 0 || src.pending != 0 {
			t.Fatalf("%d bytes, %d destinations still wait", src.waiting, src.pending)
		}
		src.mu.Unlock()
		s.send("192.0.2.9:1", "y")
		s.wait(t, 11+room)
	}
}

// pooledPacket is what most listeners give: a part of a pooled buffer, gone
// with Drop.
type pooledPacket struct {
	s     *routeSocket
	data  []byte
	drops *atomic.Int32
}

func (p *pooledPacket) Data() []byte        { return p.data }
func (p *pooledPacket) LocalAddr() net.Addr { return p.s.addr }
func (p *pooledPacket) WriteBack(b []byte, from net.Addr) (int, error) {
	return routePacket{s: p.s}.WriteBack(b, from)
}
func (p *pooledPacket) Drop() {
	p.drops.Add(1)
	_ = pool.Put(p.data)
	p.data = nil
}

// A short packet that waits for a match gives its buffer back at once, a long
// one keeps it; either way it arrives whole, in its turn, and is dropped once.
func TestUDPRoutesHoldNoLargeBuffers(t *testing.T) {
	proxy := &routeOut{name: "proxy"}
	release := make(chan struct{})
	setRoutes(t, []C.Rule{routeRule{to: "proxy", match: func(*C.Metadata, C.RuleMatchHelper) bool {
		<-release
		return true
	}}}, proxy)
	s := newRouteSocket()
	var all []*atomic.Int32
	send := func(to, data string) *atomic.Int32 {
		buf := pool.Get(pool.UDPBufferSize)
		p := &pooledPacket{s, buf[:copy(buf, data)], new(atomic.Int32)}
		all = append(all, p.drops)
		handleUDPConn(C.NewPacketAdapter(p, s.metadata(to)))
		return p.drops
	}
	long := strings.Repeat("x", pool.UDPBufferSize*3/4)
	if send("192.0.2.1:1", "first").Load() != 0 {
		t.Fatal("a packet of the first destination waits as it does upstream")
	}
	var want []string
	for i := 0; i < 20; i++ {
		data := fmt.Sprint("short ", i)
		if i%5 == 4 {
			data = long
		}
		if n := send("192.0.2.2:1", data).Load(); (n == 1) != (data != long) {
			t.Fatalf("a packet of %d bytes: its buffer was given back %d times", len(data), n)
		}
		want = append(want, "192.0.2.2:1 proxy:"+data)
	}
	// others use the buffers meanwhile
	for i := 0; i < 50; i++ {
		buf := pool.Get(pool.UDPBufferSize)
		for j := range buf {
			buf[j] = '!'
		}
		defer pool.Put(buf)
	}
	close(release)
	s.wait(t, 1+len(want))
	s.mu.Lock()
	var got []string
	for _, answer := range s.got {
		if strings.HasPrefix(answer, "192.0.2.2:1 ") {
			got = append(got, answer)
		}
	}
	s.mu.Unlock()
	if !slices.Equal(got, want) {
		t.Fatalf("%d packets arrived, want %d in their order", len(got), len(want))
	}
	eventually(t, "every buffer given back once", func() bool {
		for _, drops := range all {
			if drops.Load() != 1 {
				return false
			}
		}
		return true
	})
}

// The outbound is told the route, which a GlobalID of XUDP has to cover.
func TestUDPRoutesAreToldToTheOutbound(t *testing.T) {
	a, b := &routeOut{name: "a"}, &routeOut{name: "b"}
	setRoutes(t, []C.Rule{toNet("192.0.2.0/24", "a"), toAll("b")}, a, b)
	s := newRouteSocket()
	s.send("192.0.2.1:1", "x")
	s.send("198.51.100.1:1", "x")
	s.wait(t, 2)
	if a.meta[0].UDPRoute != "a" || b.meta[0].UDPRoute != "b" {
		t.Fatalf("%q %q", a.meta[0].UDPRoute, b.meta[0].UDPRoute)
	}
}

// The process of a socket is lent to its later destinations.
func TestUDPRoutesLendTheProcess(t *testing.T) {
	a, b := &routeOut{name: "a"}, &routeOut{name: "b"}
	var mu sync.Mutex
	var seen []string
	finds := routeRule{to: "a", match: func(m *C.Metadata, _ C.RuleMatchHelper) bool {
		mu.Lock()
		defer mu.Unlock()
		seen = append(seen, m.ProcessPath)
		if m.ProcessPath == "" {
			m.Process, m.ProcessPath, m.Uid = "game", "/bin/game", 7
		}
		return m.DstPort == 1
	}}
	setRoutes(t, []C.Rule{finds, toAll("b")}, a, b)
	s := newRouteSocket()
	s.send("192.0.2.1:1", "x")
	s.wait(t, 1)
	s.send("192.0.2.1:2", "x")
	s.wait(t, 2)
	mu.Lock()
	defer mu.Unlock()
	if fmt.Sprint(seen) != "[ /bin/game]" {
		t.Fatalf("%q", seen)
	}
}

// Many destinations: what is remembered is bounded, the flow is one, and
// the one that opened it is never forgotten.
func TestUDPRoutesBoundWhatTheyRemember(t *testing.T) {
	proxy := &routeOut{name: "proxy"}
	setRoutes(t, []C.Rule{toAll("proxy")}, proxy)
	s := newRouteSocket()
	s.send("198.51.100.1:1", "x")
	s.wait(t, 1)
	const n = 3 * udpKnownDestinations
	for i := 0; i < n; i++ {
		s.send(fmt.Sprintf("10.1.%d.%d:9", i/250, i%250), "x")
		if i%50 == 49 {
			s.wait(t, i+2)
		}
	}
	s.wait(t, n+1)
	src := s.source()
	src.mu.Lock()
	defer src.mu.Unlock()
	if len(src.known) > udpKnownDestinations || src.pending != 0 || len(src.flows) != 1 {
		t.Fatalf("%d known, %d pending, %d flows", len(src.known), src.pending, len(src.flows))
	}
	if src.known[src.flows[0].first] != src.flows[0] {
		t.Fatal("the flow's first destination was forgotten")
	}
}

// Sockets come and go while others send: nothing is lost track of.
func TestUDPRoutesUnderLoad(t *testing.T) {
	before := runtime.NumGoroutine()
	direct, proxy, block := &routeOut{name: "DIRECT"}, &routeOut{name: "proxy"}, &routeOut{name: "REJECT", reject: true}
	setRoutes(t, []C.Rule{toNet("192.0.2.0/24", "DIRECT"), toNet("203.0.113.0/24", "REJECT"), toAll("proxy")}, direct, proxy, block)
	var sockets []*routeSocket
	for i := 0; i < 16; i++ {
		sockets = append(sockets, newRouteSocket())
	}
	var wg sync.WaitGroup
	for n, s := range sockets {
		n, s := n, s
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 1500; i++ {
				s.send(fmt.Sprintf("%s.%d:1", []string{"192.0.2", "203.0.113", "198.51.100"}[i%3], (i*7+n)%40+1), "x")
				if i%97 == 0 {
					for _, o := range []*routeOut{direct, proxy} {
						if f := len(o.got()); f > 0 {
							o.conn(f - 1).Close()
						}
					}
				}
			}
		}()
	}
	wg.Wait()
	eventually(t, "the end of every flow", func() bool {
		for _, o := range []*routeOut{direct, proxy} {
			for i := range o.got() {
				o.conn(i).Close()
			}
		}
		for _, s := range sockets {
			s.mu.Lock()
			left := s.left
			s.mu.Unlock()
			if left != 0 || s.source() != nil {
				return false
			}
		}
		return runtime.NumGoroutine() <= before+4
	})
	for _, o := range []struct {
		*routeOut
		prefix string
	}{{direct, "192.0.2."}, {proxy, "198.51.100."}} {
		for _, flow := range o.got() {
			for _, p := range flow {
				if !strings.HasPrefix(p, o.prefix) {
					t.Fatalf("%s got %s", o.name, p)
				}
			}
		}
	}
}
