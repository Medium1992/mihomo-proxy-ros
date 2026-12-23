package outbound

import (
	"context"
	"fmt"
	"net/netip"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/udpnat"
	C "github.com/metacubex/mihomo/constant"
)

// udpBinding is all a direct UDP socket to a peer is bound by, as
// dialer.ListenPacket goes about it: flows share a socket only where one of
// their own would be the same.
type udpBinding struct {
	direct   *Direct
	iface    string
	mark     int32
	loopback bool
}

func (d *Direct) udpBinding(peer netip.AddrPort) any {
	b := udpBinding{direct: d, iface: d.iface, mark: int32(d.rmark), loopback: peer.Addr().Unmap().IsLoopback()}
	if b.mark == 0 {
		b.mark = dialer.DefaultRoutingMark.Load()
	}
	if b.iface == "" {
		b.iface = dialer.DefaultInterface.Load()
	}
	if b.iface == "" {
		if finder := dialer.DefaultInterfaceFinder.Load(); finder != nil {
			b.iface = finder.FindInterfaceName(peer.Addr().Unmap())
		}
	}
	return b
}

// sharedPacketConn is a flow of a client on shared local ports, or nil: the
// flow gets a socket of its own. So do mihomo's own, DNS among them.
func (d *Direct) sharedPacketConn(ctx context.Context, metadata *C.Metadata) (C.PacketConn, error) {
	config := udpnat.FromEnv()
	if metadata.Type == C.INNER || !config.Shares(metadata.AddrPort()) {
		return nil, nil
	}
	bind := func(peer netip.AddrPort) (udpnat.Socket, func(), error) {
		pc, err := dialer.NewDialer(d.DialOptions()...).ListenPacket(context.Background(), "udp", "", peer)
		if err != nil {
			return nil, nil, err
		}
		socket, ok := pc.(udpnat.Socket)
		if !ok {
			_ = pc.Close()
			return nil, nil, fmt.Errorf("%T can't be shared", pc)
		}
		// the port is the socket's, not a flow's, for as long as it is open
		port := d.loopBack.NewPacketConn(NewPacketConn(pc, d))
		return socket, func() { _ = port.Close() }, nil
	}
	conn, err := udpnat.Listen(config, metadata.AddrPort(), d.udpBinding, bind)
	if err != nil {
		return nil, err
	}
	pc := NewPacketConn(conn, d)
	if pc, ok := pc.(*packetConn); ok {
		pc.EnhancePacketConn = conn // it keeps deadlines itself
	}
	return pc, nil
}
