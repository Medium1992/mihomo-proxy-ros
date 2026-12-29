//go:build !linux

package net

import "net"

func unsent(*net.TCPConn) (n int, ok bool) { return 0, false }
