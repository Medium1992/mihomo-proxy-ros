package vision

// What the two directions of a Vision connection share.
//
// Upstream mihomo keeps it in plain fields. A Read goes beside a Write, and
// each looks at what the other changes: where the padding stands, by which
// the headroom of a write and the connection under it are chosen, and what is
// known of the inner TLS, which both learn (filter.go).

import (
	"sync"
	"sync/atomic"
)

// sharedCommand is the last command read.
type sharedCommand struct{ v atomic.Uint32 }

func (c *sharedCommand) Load() byte   { return byte(c.v.Load()) }
func (c *sharedCommand) Store(b byte) { c.v.Store(uint32(b)) }

// innerTLS is what is known of the inner TLS.
type innerTLS struct {
	packetsToFilter      int
	isTLS                bool
	isTLS12orAbove       bool
	enableXTLS           bool
	cipher               uint16
	remainingServerHello uint16
}

// tlsFilter is the innerTLS of both directions.
type tlsFilter struct {
	mu sync.Mutex
	innerTLS
}

// learn takes the next bytes of either direction and returns what is known.
func (f *tlsFilter) learn(b []byte) innerTLS {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.filterTLS(b)
	return f.innerTLS
}

// start is where both directions begin: in the padding, with nothing known of
// the inner TLS.
func (vc *Conn) start() {
	vc.filter.packetsToFilter = 8
	vc.readProcess.Store(true)
	vc.readFilterUUID.Store(true)
	vc.writeFilterApplicationData.Store(true)
}
