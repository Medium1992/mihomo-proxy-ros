//go:build go1.22

package xhttp

// A failed upload ends the tunnel.
//
// The uploads of packet-up and stream-up are requests of their own. When one is lost (a status other than 200, a connection that died),
// only the next Write heard of it: an app that had sent its request and waited
// for the answer waited until a timeout of its own. Now the reads end too,
// with the upload's error, after what has already come down: the download goes
// on until its end or uploadFailQuiet without a byte. What a Write that fails
// before that does to the tunnel is up to the relay, see common/net/
// relay_tunnel.go.

import (
	"io"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/http"
)

// uploadFailQuiet is longer than the stalls of a lossy path.
var uploadFailQuiet = 5 * time.Second

// drainAccepted reads the answer to an upload to its end, for the connection
// to be used again. That of a refused one is left: it may never end, and the
// tunnel has to hear of the status. The mode takes the statuses from 200 to
// last.
func drainAccepted(resp *http.Response, last int) {
	if resp.StatusCode >= http.StatusOK && resp.StatusCode <= last {
		_, _ = io.Copy(io.Discard, resp.Body)
	}
}

// uploadWatch is a tunnel's download that hears of a failed upload.
type uploadWatch struct {
	io.ReadCloser
	// reads counts the starts and the ends of Read: odd while one waits.
	reads atomic.Uint64
	ended atomic.Bool
	quiet time.Duration // uploadFailQuiet

	mu     sync.Mutex
	err    error
	closed bool
}

func newUploadWatch(reader io.ReadCloser) *uploadWatch {
	return &uploadWatch{ReadCloser: reader, quiet: uploadFailQuiet}
}

func (w *uploadWatch) Read(b []byte) (int, error) {
	if w.ended.Load() {
		return 0, w.err
	}
	w.reads.Add(1)
	n, err := w.ReadCloser.Read(b)
	w.reads.Add(1)
	if err != nil && w.ended.Load() {
		err = w.err
	}
	return n, err
}

func (w *uploadWatch) Close() error {
	w.mu.Lock()
	w.closed = true
	w.mu.Unlock()
	return w.ReadCloser.Close()
}

// fail tells the reads that the upload failed with err.
func (w *uploadWatch) fail(err error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed || w.err != nil || err == nil {
		return
	}
	w.err = err
	go w.endQuiet()
}

// endQuiet ends the download once a Read has waited w.quiet. An app that does
// not read is not waiting for anything, what has come for it stays.
func (w *uploadWatch) endQuiet() {
	const steps = 4
	tick := time.NewTicker(w.quiet / steps)
	defer tick.Stop()
	seen, quiet := w.reads.Load(), 0
	for quiet < steps {
		<-tick.C
		if now := w.reads.Load(); now != seen || now%2 == 0 {
			seen, quiet = now, 0
		} else {
			quiet++
		}
		w.mu.Lock()
		closed := w.closed
		w.mu.Unlock()
		if closed {
			return
		}
	}
	w.ended.Store(true)
	_ = w.ReadCloser.Close() // a Read that waits returns
}
