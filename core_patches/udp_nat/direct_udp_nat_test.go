package outbound

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/loopback"
	"github.com/metacubex/mihomo/component/udpnat"
	C "github.com/metacubex/mihomo/constant"
)

// With UDP_NAT direct flows to different peers leave from one port, but
// mihomo's own and those to DNS do not, and the loop detector knows the port
// for as long as any flow uses it.
func TestDirectUDPNat(t *testing.T) {
	t.Setenv("UDP_NAT", "portRestricted")
	t.Setenv("UDP_NAT_TIMEOUT", "1")
	d := NewDirect()
	listen := func(typ C.Type, port uint16) (C.PacketConn, error) {
		return d.ListenPacketContext(context.Background(), &C.Metadata{
			NetWork: C.UDP, Type: typ,
			SrcIP: netip.MustParseAddr("192.0.2.9"), SrcPort: 1000,
			DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: port,
		})
	}
	ports := map[string]int{}
	seen := func(name string, pc C.PacketConn, to *net.UDPConn) {
		t.Helper()
		if _, err := pc.WriteTo([]byte(name), to.LocalAddr()); err != nil {
			t.Fatal(name, err)
		}
		to.SetReadDeadline(time.Now().Add(2 * time.Second))
		_, from, err := to.ReadFromUDP(make([]byte, 100))
		if err != nil {
			t.Fatal(name, err)
		}
		ports[name] = from.Port
		to.WriteToUDP([]byte("re "+name), from)
		pc.SetReadDeadline(time.Now().Add(2 * time.Second))
		data, put, _, err := pc.WaitReadFrom()
		if err != nil || string(data) != "re "+name {
			t.Fatal(name, string(data), err)
		}
		if put != nil {
			put()
		}
	}
	var flows []C.PacketConn
	var shared []int
	for i := 0; i < 64; i++ {
		p, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer p.Close()
		pc, err := listen(C.TUN, uint16(p.LocalAddr().(*net.UDPAddr).Port))
		if err != nil {
			t.Fatal(err)
		}
		flows = append(flows, pc)
		seen("flow", pc, p)
		shared = append(shared, ports["flow"])
		if i == 0 {
			own, err := listen(C.INNER, uint16(p.LocalAddr().(*net.UDPAddr).Port))
			if err != nil {
				t.Fatal(err)
			}
			seen("inner", own, p)
			own.Close()
		}
	}
	count := map[int]int{}
	for _, p := range shared {
		count[p]++
	}
	if len(count) > 32 || count[ports["inner"]] != 0 {
		t.Fatalf("64 flows on %d ports, mihomo's own on one of them: %v", len(count), count[ports["inner"]] != 0)
	}
	dns, err := listen(C.TUN, 53)
	if err != nil {
		t.Fatal(err)
	}
	if pc, ok := dns.(*packetConn); ok {
		if _, shares := pc.EnhancePacketConn.(*udpnat.Conn); shares {
			t.Fatal("a flow to DNS shares a port")
		}
	}
	dns.Close()

	last := shared[len(shared)-1]
	for i := range flows[:len(flows)-1] {
		if shared[i] == last {
			flows[i].Close()
		}
	}
	inUse := func() bool {
		return errors.Is(d.loopBack.CheckPacketConn(&C.Metadata{
			SrcIP: netip.MustParseAddr("127.0.0.1"), SrcPort: uint16(last),
		}), loopback.ErrReject)
	}
	if !inUse() {
		t.Fatal("the loop detector forgot a port in use")
	}
	for _, f := range flows {
		f.Close()
	}
	for end := time.Now().Add(10 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		inUse := func() bool {
			return errors.Is(d.loopBack.CheckPacketConn(&C.Metadata{
				SrcIP: netip.MustParseAddr("127.0.0.1"), SrcPort: uint16(last),
			}), loopback.ErrReject)
		}
		if !inUse() {
			return
		}
		if time.Now().After(end) {
			t.Fatal("the port was not given back")
		}
	}
}
