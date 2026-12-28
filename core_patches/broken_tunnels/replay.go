//go:build go1.22

// Package replay keeps the start of what a tunnel sent until its server has
// answered, so that it can be sent again on another connection.
//
// A server may refuse a request without having served it: a connection past
// its keepalive_requests or its idle time ends with a GOAWAY, one with too
// many streams answers REFUSED_STREAM, a VLESS encryption server that was
// restarted does not know the 0-RTT ticket. A browser sends such a request
// again; the body of an XHTTP stream-one, stream-up or gRPC request is a
// pipe, which net/http cannot rewind, and the tunnel was lost.
package replay

import (
	"errors"
	"io"
	"sync"
	"sync/atomic"

	"github.com/metacubex/mihomo/common/pool"

	"github.com/metacubex/http"
)

const (
	// Limit is what one tunnel keeps at most. Past it the start is gone and
	// a refusal ends the tunnel, as before.
	Limit = 128 << 10
	// Total is what all tunnels of the process keep.
	Total = 4 << 20

	pullSize = 16 << 10
)

var kept atomic.Int64

// Take asks for n more bytes to keep, false once Total is reached.
func Take(n int) bool {
	if kept.Add(int64(n)) > Total {
		kept.Add(-int64(n))
		return false
	}
	return true
}

// Give returns what Take gave.
func Give(n int) {
	kept.Add(-int64(n))
}

var errGone = errors.New("the server refused the request, and its start is no longer kept")

// RoundTrip is rt.RoundTrip(req) for a request whose body is a stream: until
// the answer begins the body's start is kept, and rt can send it again where
// it knows that the server has not served the request.
func RoundTrip(rt http.RoundTripper, req *http.Request) (*http.Response, error) {
	if req.Body == nil || req.Body == http.NoBody || req.GetBody != nil {
		return rt.RoundTrip(req)
	}
	switch req.Method {
	case "", http.MethodGet, http.MethodHead, http.MethodOptions, http.MethodTrace:
		// uplink-http-method. With a GetBody net/http takes these for safe to
		// send again after any lost connection, served or not.
		return rt.RoundTrip(req)
	}
	s := &stream{src: req.Body}
	s.cond.L = &s.mu
	s.current = &body{s: s}
	req.Body = s.current
	req.GetBody = s.again
	resp, err := rt.RoundTrip(req)
	s.settle(err != nil)
	return resp, err
}

// stream is the upload under the bodies of a request's attempts.
type stream struct {
	src io.ReadCloser

	mu      sync.Mutex
	cond    sync.Cond
	current *body
	start   []byte // what src gave; from its beginning until final
	taken   int    // of start, counted by Take
	reading bool   // a pull is on its way
	srcErr  error
	final   bool // no attempt follows the current one
}

// body is one attempt's view of the stream.
type body struct {
	s      *stream
	pos    int // in s.start
	closed bool
	direct bool // Read's own: s.start is used up, src is read as it is
}

// again is the request's GetBody.
func (s *stream) again() (io.ReadCloser, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.final {
		return nil, errGone
	}
	s.current = &body{s: s}
	s.cond.Broadcast() // an earlier attempt's Read ends
	return s.current, nil
}

// settle ends the time in which the request may be sent again: it was
// answered, or it failed for good.
func (s *stream) settle(failed bool) {
	s.mu.Lock()
	s.finalLocked()
	failed = failed || s.current.closed
	s.mu.Unlock()
	if failed {
		_ = s.src.Close()
	}
}

func (s *stream) finalLocked() {
	s.final = true
	s.dropLocked()
	s.cond.Broadcast()
}

// dropLocked forgets the start once no other attempt will read it and the
// current one has, or was closed.
func (s *stream) dropLocked() {
	if s.final && (s.current.closed || s.current.pos == len(s.start)) {
		s.start, s.current.pos = nil, 0
		Give(s.taken)
		s.taken = 0
	}
}

// pull reads src once. It runs beside the attempt that asked: a closed
// attempt must not wait for the app to write, and what the app writes then
// belongs to the attempt after it.
func (s *stream) pull(size int) {
	b := pool.Get(size)
	n, err := s.src.Read(b)
	s.mu.Lock()
	s.reading = false
	if n > 0 {
		s.start = append(s.start, b[:n]...)
		if !s.final {
			if len(s.start) <= Limit && Take(n) {
				s.taken += n
			} else {
				s.finalLocked()
			}
		}
	}
	if err != nil {
		s.srcErr = err
	}
	// Closed with nobody to follow, while this read was on its way.
	orphan := s.final && s.current.closed
	s.cond.Broadcast()
	s.mu.Unlock()
	_ = pool.Put(b)
	if orphan {
		_ = s.src.Close()
	}
}

func (b *body) Read(p []byte) (int, error) {
	if b.direct {
		return b.s.src.Read(p)
	}
	if len(p) == 0 {
		return 0, nil
	}
	s := b.s
	s.mu.Lock()
	defer s.mu.Unlock()
	for {
		if b.closed || s.current != b {
			return 0, io.ErrClosedPipe
		}
		if b.pos < len(s.start) {
			n := copy(p, s.start[b.pos:])
			b.pos += n
			s.dropLocked()
			return n, nil
		}
		if s.srcErr != nil {
			return 0, s.srcErr
		}
		if !s.reading {
			if s.final {
				s.dropLocked()
				b.direct = true
				s.mu.Unlock()
				n, err := s.src.Read(p)
				s.mu.Lock()
				return n, err
			}
			s.reading = true
			go s.pull(min(len(p), pullSize))
		}
		s.cond.Wait()
	}
}

func (b *body) Close() error {
	s := b.s
	s.mu.Lock()
	b.closed = true
	last := s.final && s.current == b
	s.dropLocked()
	s.cond.Broadcast()
	s.mu.Unlock()
	if last {
		return s.src.Close()
	}
	return nil
}
