//go:build !linux

package udpnat

func growReadBuffer(socket Socket) { _ = socket.SetReadBuffer(receiveBuffer) }
