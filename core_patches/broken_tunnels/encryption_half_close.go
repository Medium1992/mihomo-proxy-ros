//go:build go1.22

package encryption

import (
	"net"

	"github.com/metacubex/sing/common"
	"github.com/metacubex/sing/common/network"
)

// The encryption has no end of its own: what ends is the connection under it.
// Without CloseWrite the copy loop closed the tunnel whole once the
// application had sent everything, and the answer was lost.

func closeWrite(conn net.Conn) error {
	if c, ok := common.Cast[network.WriteCloser](conn); ok {
		return c.CloseWrite()
	}
	return conn.Close()
}

func (c *CommonConn) CloseWrite() error { return closeWrite(c.Conn) }

func (c *XorConn) CloseWrite() error { return closeWrite(c.Conn) }

// CloseWrite is remembered for the connection that may yet take this one's
// place: what is written there again ends the same way.
func (s *swapConn) CloseWrite() error {
	s.zero.writing.Lock()
	defer s.zero.writing.Unlock()
	s.zero.ended = true
	c, ok := common.Cast[network.WriteCloser](s.get())
	if !ok {
		return s.Close()
	}
	if err := c.CloseWrite(); err != nil && s.zero.settled.Load() {
		return err
	}
	// Not answered yet: a server that refused the ticket may have closed
	// already, which the next read tells, as after a failed Write.
	return nil
}
