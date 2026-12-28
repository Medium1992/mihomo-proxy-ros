package tls

import (
	"sync/atomic"
	"syscall"
)

// bareCloseFlag is Conn.bareClose, see SetBareClose.
type bareCloseFlag = atomic.Bool

// SetBareClose makes Close end the connection with the socket's FIN alone,
// without the close_notify alert, as Chromium does: its last record on the
// wire is otherwise 24 bytes no Chromium connection has
// (XTLS/Xray-core#7659). Firefox does send the alert.
//
// CloseWrite then shuts the socket's writing side instead: the peer reads to
// the end of the data as it would to the alert, and the answer still
// comes. That is for a TCP socket alone: inside another proxy's tunnel a FIN
// may end the whole tunnel and the answer with it, so there, and over what
// cannot be shut halfway, CloseWrite sends the alert.
func (c *Conn) SetBareClose(on bool) {
	c.bareClose.Store(on)
}

// closeWriteBare is CloseWrite under SetBareClose; false leaves it to the
// alert.
func (c *Conn) closeWriteBare() (done bool, err error) {
	if !c.bareClose.Load() {
		return false, nil
	}
	half, ok := c.conn.(interface {
		CloseWrite() error
		syscall.Conn
	})
	if !ok {
		return false, nil
	}
	c.out.Lock()
	defer c.out.Unlock()
	if c.closeNotifySent {
		return true, c.closeNotifyErr
	}
	// nothing is written past the FIN, as past the alert
	c.closeNotifySent = true
	c.closeNotifyErr = half.CloseWrite()
	return true, c.closeNotifyErr
}
