package session

import "sync/atomic"

// streamErr is why a stream ended. The session's reader sets it while the
// stream is read and written; upstream keeps it in a plain field, and half of
// an interface may be seen.
type streamErr struct{ p atomic.Pointer[error] }

func (e *streamErr) Store(err error) { e.p.Store(&err) }

func (e *streamErr) Load() error {
	if p := e.p.Load(); p != nil {
		return *p
	}
	return nil
}
