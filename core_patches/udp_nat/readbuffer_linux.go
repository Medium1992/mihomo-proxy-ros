package udpnat

import (
	"syscall"

	"golang.org/x/sys/unix"
)

// growReadBuffer asks for receiveBuffer, past net.core.rmem_max where the
// process may.
func growReadBuffer(socket Socket) {
	err := error(syscall.EPERM)
	if conn, ok := socket.(syscall.Conn); ok {
		if raw, rawErr := conn.SyscallConn(); rawErr == nil {
			_ = raw.Control(func(fd uintptr) {
				err = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_RCVBUFFORCE, receiveBuffer)
			})
		}
	}
	if err != nil {
		_ = socket.SetReadBuffer(receiveBuffer)
	}
}
