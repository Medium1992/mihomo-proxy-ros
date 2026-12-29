package net

import (
	"errors"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"time"

	"github.com/metacubex/sing/common/bufio"
	N "github.com/metacubex/sing/common/network"
)

var (
	// uploadFailLast is how long a tunnel lives past its failed upload while
	// its server says nothing.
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
// connection. Here the answer is read to its end, however long it is and
// however slowly the application takes it, unless the server says nothing for
// uploadFailLast.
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
	source := &countedAnswer{Conn: tunnel}
	taker, taking := takerOf(app)
	go func() {
		n, err := bufio.Copy(taker, source)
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
	quiet, since, done := uploadFailLast, make(chan time.Time, 1), make(chan struct{})
	defer close(done)
	go func() {
		source.wait(quiet, taking, since, done)
		_ = tunnel.Close()
		_ = app.Close()
	}()
	left := make(chan struct{})
	go func() {
		if err := dropUpload(app); !errors.Is(err, io.EOF) {
			_ = tunnel.Close() // the application is gone
		}
		close(left)
	}()
	if answer := <-ended; answer.whole {
		_ = tunnel.Close()
		since <- answer.at
		<-left
	}
}

// countedAnswer counts what is read of a tunnel's answer. bufio.Copy takes the
// connection out of it, so a splice stays one.
type countedAnswer struct {
	net.Conn
	bytes atomic.Int64
}

func (a *countedAnswer) UnwrapReader() (io.Reader, []N.CountFunc) {
	return a.Conn, []N.CountFunc{func(n int64) { a.bytes.Add(n) }}
}

func (a *countedAnswer) Upstream() any { return a.Conn }

// takerOf gives what the answer is copied to, and whether the application has
// something of it still to take: the answer waits for the application then, not
// for the server. A TCP socket tells that itself, and stays one that bufio.Copy
// can splice to; any other connection is watched as it is written to.
func takerOf(app net.Conn) (io.Writer, func() bool) {
	w, _ := N.UnwrapCountWriter(app, nil)
	if tcp, ok := w.(*net.TCPConn); ok {
		if _, ok := unsent(tcp); ok {
			return app, func() bool { n, _ := unsent(tcp); return n > 0 }
		}
	}
	t := &watchedTaker{Conn: app}
	return t, t.writing.Load
}

type watchedTaker struct {
	net.Conn
	writing atomic.Bool
}

func (t *watchedTaker) Write(b []byte) (int, error) {
	t.writing.Store(true)
	defer t.writing.Store(false)
	return t.Conn.Write(b)
}

// wait returns once the server has said nothing for quiet while the
// application had taken all there was, or since the time it is given, or once
// done is closed.
func (a *countedAnswer) wait(quiet time.Duration, taking func() bool, since <-chan time.Time, done <-chan struct{}) {
	tick := time.NewTicker(quiet / 20)
	defer tick.Stop()
	last, bytes := time.Now(), a.bytes.Load()
	for {
		select {
		case <-done:
			return
		case last = <-since:
			bytes = a.bytes.Load()
		case <-tick.C:
		}
		if n := a.bytes.Load(); n != bytes || taking() {
			last, bytes = time.Now(), n
		}
		if time.Since(last) >= quiet {
			return
		}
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
