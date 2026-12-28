package net

import (
	"errors"
	"io"
	"net"
	"strings"
	"time"

	"github.com/metacubex/sing/common/bufio"
)

var (
	// uploadFailLast is how long a tunnel lives past its failed upload.
	uploadFailLast = 30 * time.Second
	// uploadDropPause keeps an upload that goes nowhere from taking the
	// router's time.
	uploadDropPause = 5 * time.Millisecond
)

// RelayTunnel is Relay for app, the connection of an application, and its
// tunnel, whose answer outlives a failed upload.
//
// Relay closes the tunnel at the first write that fails, with all of the
// answer that the application has not taken yet: up to a window of HTTP/2 or a
// socket's buffer. But a server whose target has given its answer and ended
// takes no more of the upload, by a status, a reset of the stream or of the
// connection. Here the answer is read to its end, for uploadFailLast at most.
//
// What the application sends meanwhile is dropped. Its connection has to be
// read: that alone tells that the application is gone, in every kind of
// connection, and nobody waits for the answer. Past an answer that has come
// whole it is read until the application closes too: closing its connection
// with something unread would reset it, and it would lose the tail that waits
// in its own socket. Where there was no answer (a REJECT rule) or it ended
// uploadFailLast ago, there is no tail, and the connection is closed as Relay
// closes it.
func RelayTunnel(app, tunnel net.Conn) {
	defer func() {
		_ = app.Close()
		_ = tunnel.Close()
	}()

	type answer struct {
		whole bool
		at    time.Time
	}
	ended := make(chan answer, 1)
	go func() {
		n, err := bufio.Copy(app, tunnel)
		if err == nil {
			_ = closeWrite(app)
		} else {
			_ = app.Close()
		}
		ended <- answer{n > 0 && err == nil, time.Now()}
	}()

	_, err := bufio.Copy(tunnel, app)
	if err == nil {
		_ = closeWrite(tunnel)
		<-ended
		return
	}
	if readOf(app, err) {
		_ = tunnel.Close()
		<-ended
		return
	}
	failed := time.Now()
	timer := time.AfterFunc(uploadFailLast, func() {
		_ = tunnel.Close()
		_ = app.Close()
	})
	defer timer.Stop()
	left := make(chan struct{})
	go func() {
		if err := dropUpload(app); !errors.Is(err, io.EOF) {
			_ = tunnel.Close() // the application is gone
		}
		close(left)
	}()
	if answer := <-ended; answer.whole {
		_ = tunnel.Close()
		if answer.at.Before(failed) {
			failed = answer.at
		}
		timer.Reset(time.Until(failed.Add(uploadFailLast)))
		<-left
	}
}

// readOf reports whether err, of a copy from app, is of the read: the
// application is gone. The tunnel's write may fail with an error of a read
// too, of the connection under it. What is not known for a read here is told
// by the next one, except for a reset, which a socket tells once.
func readOf(app net.Conn, err error) bool {
	// sing's own, where it reads the socket past net.Conn
	if s := err.Error(); strings.HasPrefix(s, "splice read") || strings.HasPrefix(s, "raw read") {
		return true
	}
	var op *net.OpError
	if !errors.As(err, &op) || op.Op != "read" || op.Addr == nil {
		return false
	}
	addr := app.RemoteAddr()
	return addr != nil && op.Addr.String() == addr.String()
}

// dropUpload reads app until it ends or fails, and returns which.
func dropUpload(app net.Conn) error {
	b := make([]byte, 4<<10)
	for {
		if _, err := app.Read(b); err != nil {
			return err
		}
		time.Sleep(uploadDropPause)
	}
}
