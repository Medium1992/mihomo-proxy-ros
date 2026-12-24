package tunnel

// Routes of a client socket's UDP destinations.
//
// Upstream matches the rules for the first packet of a UDP socket and sends
// all its later destinations the same way: a socket that first spoke to a
// DIRECT address shows the client's own IP to the proxied ones too, and
// passes REJECT. Here every destination is matched as a socket's first one
// is, sniffing and DNS included, and then
//   - joins the socket's flow of the same outbound or group, so the peers
//     behind it see one address and port and may answer (full cone), and a
//     group keeps the member it picked;
//   - or, when there is none, opens a flow of its own.
//
// A destination stays on its flow until the flow ends, whatever happens to
// the rules in between; new ones go by the new rules.

import (
	"context"
	"net/netip"
	"sync"

	"github.com/metacubex/mihomo/component/nat"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel/statistic"

	"golang.org/x/exp/slices"
)

const (
	// udpKnownDestinations is how many destinations of one socket are
	// remembered. Past it a random one is forgotten, and matched again if it
	// comes again.
	udpKnownDestinations = 1024
	// udpPendingDestinations is how many of them may wait for their match.
	udpPendingDestinations = 256
	// udpWaitingBytes is what the packets of one socket that wait for a match
	// may take, past it new ones are dropped; each costs udpWaitingPacket
	// besides its data, for its metadata most of all. Those of a socket's
	// first destination do not count: they wait as they do upstream,
	// senderCapacity of them.
	udpWaitingBytes  = 512 << 10
	udpWaitingPacket = 600
)

type udpDestination struct {
	host string
	addr netip.Addr
	port uint16
}

func udpDestinationOf(metadata *C.Metadata) udpDestination {
	return udpDestination{host: metadata.Host, addr: metadata.DstIP, port: metadata.DstPort}
}

// udpFlow is a destination that waits for its match, or a flow it opened.
type udpFlow struct {
	first  udpDestination
	sender C.PacketSender // of the queue, wrapped by a sniffer or not
	queue  *packetSender
	route  string // the name of the outbound or group, once open
	open   bool

	// dialed is closed once pc is there, or the dial failed: nil then.
	dialed chan struct{}
	pc     C.PacketConn

	alone   bool // opened its source: what waits for it does not count
	waiting int  // its part of the source's, until it is matched
}

// udpSource is a client's UDP socket. It stands in the NAT table for as long
// as it has a flow, so the TProxy sockets kept there live as long too.
type udpSource struct {
	C.PacketSender // nil: the table asks for the type, nothing calls it

	key string

	mu      sync.Mutex
	ended   bool
	pending int
	waiting int // bytes, see udpWaitingBytes
	flows   []*udpFlow
	known   map[udpDestination]*udpFlow

	process, processPath string
	uid                  uint32
}

// sendUDP hands a packet to the flow of its destination. It does not block.
func sendUDP(packet C.PacketAdapter) {
	key := packet.Key()
	for {
		sender, _ := natTable.GetOrCreate(key, func() C.PacketSender {
			return &udpSource{key: key, known: make(map[udpDestination]*udpFlow)}
		})
		if sender.(*udpSource).send(packet) {
			return
		} // else it ended meanwhile, and left the table
	}
}

func (s *udpSource) send(packet C.PacketAdapter) bool {
	metadata := packet.Metadata()
	destination := udpDestinationOf(metadata)

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended {
		return false
	}
	flow := s.known[destination]
	if flow != nil && flow.open {
		flow.sender.Send(packet)
		return true
	}
	if flow != nil {
		if packet = s.wait(flow, packet); packet != nil {
			flow.sender.Send(packet)
		}
		return true
	}
	if s.pending >= udpPendingDestinations {
		packet.Drop()
		return true
	}
	queue := newPacketSender()
	flow = &udpFlow{first: destination, sender: queue, queue: queue.(*packetSender), dialed: make(chan struct{})}
	flow.alone = s.pending == 0 && len(s.flows) == 0
	if packet = s.wait(flow, packet); packet == nil {
		return true
	}
	if len(s.known) >= udpKnownDestinations {
		s.forgetOne()
	}
	if sniffingEnable && snifferDispatcher.Enable() {
		flow.sender = snifferDispatcher.UDPSniff(packet, queue)
	}
	s.known[destination] = flow
	s.pending++
	go s.route(flow, packet, metadata)
	flow.sender.Send(packet)
	return true
}

// wait counts a packet that waits for a match and gives the one to queue, or
// drops it and gives nil if there is no room for it. Under mu.
func (s *udpSource) wait(flow *udpFlow, packet C.PacketAdapter) C.PacketAdapter {
	if flow.alone {
		return packet
	}
	cost := len(packet.Data()) + udpWaitingPacket
	if s.waiting+cost > udpWaitingBytes {
		packet.Drop()
		return nil
	}
	s.waiting += cost
	flow.waiting += cost
	return fitted(packet)
}

// fittedPacket is a packet in a buffer of its own size.
type fittedPacket struct {
	C.PacketAdapter
	data []byte
}

func (p *fittedPacket) Data() []byte { return p.data }
func (p *fittedPacket) Drop()        { p.data = nil }

// fitted gives the buffer of a short packet back: most listeners read into
// one of pool.UDPBufferSize, which is held whole whatever the packet takes of
// it.
func fitted(packet C.PacketAdapter) C.PacketAdapter {
	data := packet.Data()
	if cap(data) <= 2*len(data) {
		return packet
	}
	own := &fittedPacket{PacketAdapter: packet, data: append(make([]byte, 0, len(data)), data...)}
	packet.Drop()
	return own
}

// matched takes a destination off those that wait. Under mu.
func (s *udpSource) matched(flow *udpFlow) {
	s.pending--
	s.waiting -= flow.waiting
	flow.waiting = 0
}

// forgetOne forgets a destination that joined a flow. The one that opened it
// stays: its later packets may not show what it was sniffed by.
func (s *udpSource) forgetOne() {
	for destination, flow := range s.known {
		if flow.open && flow.first != destination {
			delete(s.known, destination)
			return
		}
	}
}

// route matches the rules for a new destination and opens its flow, unless
// it joins one.
func (s *udpSource) route(flow *udpFlow, packet C.PacketAdapter, origin *C.Metadata) {
	metadata := origin.Clone() // don't modify PacketAdapter's metadata

	if err := flow.sender.DoSniff(metadata); err != nil {
		log.Warnln("[UDP] DoSniff error: %s", err.Error())
		s.end(flow)
		return
	}
	_ = preHandleMetadata(metadata) // error was pre-checked

	s.lendProcess(metadata)
	proxy, rule, err := resolveMetadata(metadata)
	if err != nil {
		log.Warnln("[UDP] Parse metadata failed: %s", err.Error())
		s.end(flow)
		return
	}
	s.keepProcess(metadata)
	for {
		open := s.openOrFind(flow, proxy.Name())
		if open == nil {
			break
		}
		if s.join(open, flow, origin, metadata) {
			return
		} // else it ended meanwhile
	}

	metadata.UDPRoute = proxy.Name()
	dialMetadata := metadata.Pure()
	ctx, cancel := context.WithTimeout(context.Background(), C.DefaultUDPTimeout)
	defer cancel()
	rawPc, err := retry(ctx, func(ctx context.Context) (C.PacketConn, error) {
		return proxy.ListenPacketContext(ctx, dialMetadata)
	}, func(err error) {
		logMetadataErr(metadata, rule, proxy, err)
	})
	if err != nil {
		close(flow.dialed)
		s.end(flow)
		return
	}
	logMetadata(metadata, rule, rawPc)

	pc := statistic.NewUDPTracker(rawPc, statistic.DefaultManager, metadata, rule, 0, 0, true)
	flow.pc = pc
	close(flow.dialed)

	flow.sender.AddMapping(origin, dialMetadata)
	writeBack := nat.NewWriteBackProxy(packet)
	go func() {
		handleUDPToLocal(writeBack, pc, flow.sender, dialMetadata.AddrPort())
		s.end(flow)
	}()
	cancel()
	flow.sender.Process(pc, writeBack)
}

// openOrFind makes a matched destination the flow of its route: nil, or
// gives the one there is.
func (s *udpSource) openOrFind(flow *udpFlow, route string) *udpFlow {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, open := range s.flows {
		if open.route == route && open.queue.ctx.Err() == nil {
			return open
		}
	}
	s.matched(flow)
	flow.route, flow.open = route, true
	s.flows = append(s.flows, flow)
	return nil
}

// join gives a matched destination to the open flow of its route and passes
// on the packets that waited: false if that flow ended first.
//
// A name is resolved here, with the answer its match had if there was one, as
// the first destination's is. The flow would do it between two packets, and
// hold all its other destinations meanwhile.
func (s *udpSource) join(open, flow *udpFlow, origin, metadata *C.Metadata) bool {
	target := metadata.Pure().Clone()
	if target.Host != "" {
		<-open.dialed
		if open.pc == nil {
			s.end(flow)
			return true
		}
		err := open.pc.ResolveUDP(open.queue.ctx, target)
		if open.queue.ctx.Err() != nil {
			return false
		}
		if err != nil {
			log.Warnln("[UDP] Resolve Ip error: %s", err)
			s.end(flow)
			return true
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if open.queue.ctx.Err() != nil {
		return false
	}
	if target.Host != "" {
		open.sender.AddMapping(origin, target)
	}
	s.matched(flow)
	s.known[flow.first] = open
	for {
		select {
		case packet := <-flow.queue.ch:
			open.sender.Send(packet)
			continue
		default:
		}
		break
	}
	flow.sender.Close()
	return true
}

// keepProcess keeps the process found for the socket.
func (s *udpSource) keepProcess(metadata *C.Metadata) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if metadata.ProcessPath != "" {
		s.process, s.processPath, s.uid = metadata.Process, metadata.ProcessPath, metadata.Uid
	}
}

// lendProcess gives a destination the process found for an earlier one: the
// socket is the same, and a lookup reads the system's tables.
func (s *udpSource) lendProcess(metadata *C.Metadata) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.processPath != "" {
		metadata.Process, metadata.ProcessPath, metadata.Uid = s.process, s.processPath, s.uid
	}
}

// end forgets a flow, or a destination that got none, and with the last one
// the source.
func (s *udpSource) end(flow *udpFlow) {
	s.mu.Lock()
	defer s.mu.Unlock()
	flow.sender.Close()
	if flow.open {
		s.flows = slices.DeleteFunc(s.flows, func(open *udpFlow) bool { return open == flow })
	} else {
		s.matched(flow)
	}
	for destination, serving := range s.known {
		if serving == flow {
			delete(s.known, destination)
		}
	}
	if s.pending == 0 && len(s.flows) == 0 {
		s.ended = true
		closeAllLocalCoon(s.key)
		natTable.Delete(s.key)
	}
}
