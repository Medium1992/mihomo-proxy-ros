//go:build go1.22

package replay

import (
	"bytes"
	"errors"
	"io"
	"testing"
	"time"

	"github.com/metacubex/http"
)

// tripper is a transport of so many attempts, each given the request's body.
type tripper struct {
	attempts []func(body io.ReadCloser) error
}

func (t *tripper) RoundTrip(req *http.Request) (*http.Response, error) {
	body := req.Body
	for i, attempt := range t.attempts {
		if i > 0 {
			var err error
			if body, err = req.GetBody(); err != nil {
				return nil, err
			}
		}
		if err := attempt(body); err == nil {
			return &http.Response{StatusCode: 200, Body: http.NoBody}, nil
		}
	}
	return nil, errors.New("refused")
}

var errRefused = errors.New("refused")

func request(body io.ReadCloser) *http.Request {
	req, _ := http.NewRequest("POST", "https://h.test/", body)
	return req
}

func within(t *testing.T, what string, f func()) {
	t.Helper()
	done := make(chan struct{})
	go func() { defer close(done); f() }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal(what, ": still waiting after 5 s")
	}
}

func noneKept(t *testing.T) {
	t.Helper()
	if n := kept.Load(); n != 0 {
		t.Errorf("%d bytes counted as kept after the end", n)
	}
}

func TestReplayGivesTheStartAgain(t *testing.T) {
	pr, pw := io.Pipe()
	rest := make(chan io.ReadCloser, 1)
	rt := &tripper{attempts: []func(io.ReadCloser) error{
		func(b io.ReadCloser) error {
			io.ReadFull(b, make([]byte, 3))
			// The refused attempt's writer waits for the app when it is told.
			ended := make(chan struct{})
			go func() { defer close(ended); io.ReadAll(b) }()
			time.Sleep(20 * time.Millisecond)
			b.Close()
			<-ended
			return errRefused
		},
		func(b io.ReadCloser) error {
			b.Close()
			return errRefused
		},
		func(b io.ReadCloser) error { rest <- b; return nil },
	}}
	go func() {
		pw.Write([]byte("hello, "))
		time.Sleep(50 * time.Millisecond)
		pw.Write([]byte("world"))
		pw.Close()
	}()
	within(t, "the request", func() {
		if _, err := RoundTrip(rt, request(pr)); err != nil {
			t.Error(err)
			return
		}
		got, err := io.ReadAll(<-rest)
		if string(got) != "hello, world" || err != nil {
			t.Errorf("the last attempt sent %q, %v", got, err)
		}
	})
	noneKept(t)
}

func TestReplayOverTheLimit(t *testing.T) {
	const size = Limit + 100<<10
	want := bytes.Repeat([]byte("0123456789abcdef"), size/16)
	pr, pw := io.Pipe()
	go func() { pw.Write(want); pw.Close() }()
	var again error
	rt := &tripper{attempts: []func(io.ReadCloser) error{func(b io.ReadCloser) error {
		got, err := io.ReadAll(b)
		if !bytes.Equal(got, want) || err != nil {
			t.Errorf("sent %d of %d bytes, %v", len(got), len(want), err)
		}
		return errRefused
	}, func(io.ReadCloser) error { return nil }}}
	within(t, "the request", func() { _, again = RoundTrip(rt, request(pr)) })
	if !errors.Is(again, errGone) {
		t.Errorf("a start past the limit was sent again: %v", again)
	}
	noneKept(t)
}

func TestReplayTotal(t *testing.T) {
	if !Take(Total) {
		t.Fatal("nothing is kept, and Total is refused")
	}
	defer noneKept(t)
	defer Give(Total)
	pr, pw := io.Pipe()
	go func() { pw.Write([]byte("abc")); pw.Close() }()
	rt := &tripper{attempts: []func(io.ReadCloser) error{func(b io.ReadCloser) error {
		if got, _ := io.ReadAll(b); string(got) != "abc" {
			t.Errorf("sent %q", got)
		}
		return errRefused
	}, func(io.ReadCloser) error { return nil }}}
	if _, err := RoundTrip(rt, request(pr)); !errors.Is(err, errGone) {
		t.Errorf("kept past the total: %v", err)
	}
}

// A request that failed, and one whose body the transport closes, end the
// app's writes, which nobody would read.
func TestReplayEndsTheWriter(t *testing.T) {
	for name, attempt := range map[string]func(io.ReadCloser) error{
		"failed": func(io.ReadCloser) error { return errRefused },
		"closed": func(b io.ReadCloser) error { b.Close(); return nil },
		"closed in a read": func(b io.ReadCloser) error {
			go b.Read(make([]byte, 10))
			time.Sleep(20 * time.Millisecond)
			b.Close()
			return nil
		},
		"closed later": func(b io.ReadCloser) error {
			time.AfterFunc(20*time.Millisecond, func() { b.Close() })
			return nil
		},
	} {
		t.Run(name, func(t *testing.T) {
			pr, pw := io.Pipe()
			RoundTrip(&tripper{attempts: []func(io.ReadCloser) error{attempt}}, request(pr))
			within(t, "a write", func() {
				for {
					if _, err := pw.Write([]byte("x")); err != nil {
						return
					}
				}
			})
			noneKept(t)
		})
	}
}

// Once answered, the body is read as it is: no copy, no goroutine.
func TestReplayAfterTheAnswer(t *testing.T) {
	pr, pw := io.Pipe()
	var body io.ReadCloser
	RoundTrip(&tripper{attempts: []func(io.ReadCloser) error{func(b io.ReadCloser) error { body = b; return nil }}}, request(pr))
	line := []byte("0123456789")
	go func() {
		for range 1000 {
			pw.Write(line)
		}
		pw.Close()
	}()
	b := make([]byte, 100)
	if allocs := testing.AllocsPerRun(500, func() { body.Read(b) }); allocs > 0 {
		t.Errorf("%v allocations a read", allocs)
	}
	if got, err := io.ReadAll(body); err != nil || len(got) != (1000-501)*10 {
		t.Errorf("%d bytes left, %v", len(got), err)
	}
	noneKept(t)
}

// However a tunnel ends, what it kept is counted no more: or the process
// would run out of Total, and no request would go again.
func TestReplayGivesBackWhateverTheEnd(t *testing.T) {
	read := func(b io.ReadCloser, n int) { io.ReadFull(b, make([]byte, n)) }
	waiting := func(b io.ReadCloser) chan struct{} {
		done := make(chan struct{})
		go func() { defer close(done); io.ReadAll(b) }()
		time.Sleep(20 * time.Millisecond)
		return done
	}
	var last io.ReadCloser
	var ended chan struct{}
	for name, c := range map[string]struct {
		attempts []func(io.ReadCloser) error
		after    func(app *io.PipeWriter)
	}{
		"answered in a read, then the app ends": {
			attempts: []func(io.ReadCloser) error{func(b io.ReadCloser) error { read(b, 5); ended = waiting(b); return nil }},
			after:    func(app *io.PipeWriter) { app.Close(); <-ended },
		},
		"answered in a read, then closed": {
			attempts: []func(io.ReadCloser) error{func(b io.ReadCloser) error { read(b, 5); ended = waiting(b); last = b; return nil }},
			after:    func(*io.PipeWriter) { last.Close(); <-ended },
		},
		"answered before the start was sent again": {
			attempts: []func(io.ReadCloser) error{
				func(b io.ReadCloser) error { read(b, 5); return errRefused },
				func(b io.ReadCloser) error { read(b, 2); last = b; return nil },
			},
			after: func(*io.PipeWriter) { last.Close() },
		},
		"failed before the start was sent again": {
			attempts: []func(io.ReadCloser) error{
				func(b io.ReadCloser) error { read(b, 5); return errRefused },
				func(b io.ReadCloser) error { read(b, 2); b.Close(); return errRefused },
			},
			after: func(*io.PipeWriter) {},
		},
		"failed in a read": {
			attempts: []func(io.ReadCloser) error{func(b io.ReadCloser) error {
				read(b, 5)
				ended = waiting(b)
				b.Close()
				<-ended
				return errRefused
			}},
			after: func(*io.PipeWriter) {},
		},
	} {
		t.Run(name, func(t *testing.T) {
			pr, pw := io.Pipe()
			go pw.Write([]byte("hello"))
			within(t, "the tunnel", func() {
				RoundTrip(&tripper{attempts: c.attempts}, request(pr))
				c.after(pw)
			})
			noneKept(t)
		})
	}
}
