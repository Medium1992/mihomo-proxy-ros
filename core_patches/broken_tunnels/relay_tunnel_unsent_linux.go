package net

import (
	"net"

	"golang.org/x/sys/unix"
)

// unsent is how much of what was written to conn its peer has not taken.
// TIOCOUTQ is the number of SIOCOUTQ.
func unsent(conn *net.TCPConn) (n int, ok bool) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, false
	}
	if raw.Control(func(fd uintptr) { n, err = unix.IoctlGetInt(int(fd), unix.TIOCOUTQ) }) != nil {
		return 0, false
	}
	return n, err == nil
}
