//go:build go1.22

package xhttp

import (
	"bytes"
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/http"
	"github.com/metacubex/http/http2"
	"github.com/metacubex/http/http2/hpack"
	N "github.com/metacubex/mihomo/common/net"
)

// brokenServer speaks HTTP/2 by hand and echoes an upload into the download
// of its session, or into its own answer (stream-one).
type brokenServer struct {
	t *testing.T
	// limit is how many requests a connection serves; past them the server
	// ends it as nginx does past keepalive_requests, with a GOAWAY that names
	// the last one served.
	limit int
	// refuse is how many uploads get REFUSED_STREAM, every third one.
	refuse int
	// status answers uploads; a refused one is not echoed.
	status string
	// open leaves that answer without an end.
	open bool
	// reset, where set, ends each stream-one upload with this code once its
	// first DATA has come.
	reset http2.ErrCode
	// ends, where set, is the whole answer to a stream-one upload, sent once
	// its first DATA has come; the rest of the upload is refused, as by a
	// server whose target has ended.
	ends string
	// packetReset, where set, ends each packet with this code once it is taken.
	packetReset http2.ErrCode
	// lowers has the server take its limit of streams down before it resets
	// what it has taken: a stream over the limit may have been served.
	lowers bool
	// tail comes down after the refused upload's answer.
	tail string
	// slow sends the GOAWAY after the first DATA of what it refuses.
	slow bool
	// placement is where the client puts a packet's bytes: the body, unless
	// set, a header or a cookie.
	placement string

	mu       sync.Mutex
	packets  map[string]int // how many times each was taken
	conns    int
	uploads  int
	posts    int
	sessions map[string]*brokenSession
	queues   map[string]*UploadQueue
}

type brokenSession struct {
	down func([]byte)
	held []byte
}

// packetKey names the headers and the cookies that carry a packet.
const packetKey = "up"

// headPayload is what a packet carries outside its body.
func headPayload(fields []hpack.HeaderField) []byte {
	parts := map[string]string{}
	for _, h := range fields {
		if h.Name != "cookie" {
			parts[h.Name] = h.Value
			continue
		}
		for _, c := range strings.Split(h.Value, "; ") {
			name, value, _ := strings.Cut(c, "=")
			parts[strings.Replace(name, "_", "-", 1)] = value
		}
	}
	var all string
	for i := 0; ; i++ {
		part, ok := parts[fmt.Sprintf("%s-%d", packetKey, i)]
		if !ok {
			b, _ := base64.RawURLEncoding.DecodeString(all)
			return b
		}
		all += part
	}
}

// queue is a session's queue of packets, mihomo's own, whose reader echoes.
func (s *brokenServer) queue(session string) *UploadQueue {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.queues == nil {
		s.queues = map[string]*UploadQueue{}
	}
	q := s.queues[session]
	if q == nil {
		q = NewUploadQueue(100)
		s.queues[session] = q
		s.t.Cleanup(func() { q.Close() })
		go func() {
			b := make([]byte, 16<<10)
			for {
				n, err := q.Read(b)
				if err != nil {
					return
				}
				s.session(session, nil, b[:n])
			}
		}()
	}
	return q
}

func (s *brokenServer) dial(context.Context) (net.Conn, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	defer ln.Close()
	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		return nil, err
	}
	sc, err := ln.Accept()
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	s.conns++
	s.mu.Unlock()
	go s.serve(sc)
	return c, nil
}

func (s *brokenServer) serve(c net.Conn) {
	defer c.Close()
	if _, err := io.ReadFull(c, make([]byte, len(http2.ClientPreface))); err != nil {
		return
	}
	fr := http2.NewFramer(c, c)
	dec := hpack.NewDecoder(4096, nil)
	var (
		mu  sync.Mutex // the framer's writes
		hb  bytes.Buffer
		enc = hpack.NewEncoder(&hb)
	)
	write := func(f func()) { mu.Lock(); defer mu.Unlock(); f() }
	answer := func(stream uint32, status string, end bool) {
		write(func() {
			hb.Reset()
			enc.WriteField(hpack.HeaderField{Name: ":status", Value: status})
			fr.WriteHeaders(http2.HeadersFrameParam{StreamID: stream, BlockFragment: hb.Bytes(), EndHeaders: true, EndStream: end})
		})
	}
	write(func() {
		fr.WriteSettings(http2.Setting{ID: http2.SettingInitialWindowSize, Val: 1 << 20})
		fr.WriteWindowUpdate(0, 1<<24)
	})

	uploads := map[uint32]func([]byte){}
	answered := map[uint32]bool{} // stream-one's, before their uploads end
	ends := map[uint32]func(){}   // of the packets that go through a queue
	served, away := 0, false
	var last uint32
	refuse := func(stream uint32) {
		if !away {
			away = true
			write(func() { fr.WriteGoAway(last, http2.ErrCodeNo, nil) })
		}
	}
	reset := func(stream uint32, code http2.ErrCode) {
		write(func() {
			if s.lowers {
				fr.WriteSettings(http2.Setting{ID: http2.SettingMaxConcurrentStreams, Val: 0})
			}
			fr.WriteRSTStream(stream, code)
		})
	}
	data := func(stream uint32, b []byte, end bool) {
		if len(b) > 0 {
			uploads[stream](b)
		}
		if f := ends[stream]; end && f != nil {
			f()
		} else if end && answered[stream] {
			write(func() { fr.WriteData(stream, true, nil) })
		} else if end {
			answer(stream, "200", true)
		}
	}
	for {
		f, err := fr.ReadFrame()
		if err != nil {
			return
		}
		switch f := f.(type) {
		case *http2.SettingsFrame:
			if !f.IsAck() {
				write(func() { fr.WriteSettingsAck() })
			}
		case *http2.HeadersFrame:
			fields, _ := dec.DecodeFull(f.HeaderBlockFragment())
			if served >= s.limit || away {
				if !s.slow || f.StreamEnded() { // a GET has no DATA to wait for
					refuse(f.StreamID)
				}
				continue
			}
			var method, path string
			for _, h := range fields {
				switch h.Name {
				case ":method":
					method = h.Value
				case ":path":
					path, _, _ = strings.Cut(strings.TrimPrefix(h.Value, "/x"), "?")
					path = strings.Trim(path, "/")
				}
			}
			stream := f.StreamID
			if method != "GET" && s.refused() {
				write(func() { fr.WriteRSTStream(stream, http2.ErrCodeRefusedStream) })
				continue
			}
			served++
			last = stream
			down := func(b []byte) {
				b = bytes.Clone(b)
				write(func() {
					for len(b) > 0 {
						n := min(len(b), 16<<10)
						fr.WriteData(stream, false, b[:n])
						b = b[n:]
					}
				})
			}
			session, packet, _ := strings.Cut(path, "/")
			if method == "GET" {
				answer(stream, "200", false)
				s.session(session, down, nil)
				continue
			}
			s.mu.Lock()
			s.uploads++
			s.mu.Unlock()
			if s.status != "200" {
				answer(stream, s.status, !s.open)
				if s.tail != "" {
					s.session(session, nil, []byte(s.tail))
				}
				continue
			}
			if s.reset != 0 {
				uploads[stream] = func([]byte) {
					delete(uploads, stream)
					reset(stream, s.reset)
				}
				continue
			}
			if s.ends != "" {
				answer(stream, "200", false)
				uploads[stream] = func([]byte) {
					delete(uploads, stream)
					down([]byte(s.ends))
					write(func() {
						fr.WriteData(stream, true, nil)
						fr.WriteRSTStream(stream, http2.ErrCodeNo)
					})
				}
				continue
			}
			if session == "" { // stream-one
				answered[stream] = true
				answer(stream, "200", false)
				uploads[stream] = down
				continue
			}
			if seq, err := strconv.ParseUint(strings.Trim(packet, "/"), 10, 64); err == nil && s.packetReset != 0 {
				var payload []byte
				uploads[stream] = func(b []byte) { payload = append(payload, b...) }
				ends[stream] = func() {
					s.mu.Lock()
					if s.packets == nil {
						s.packets = map[string]int{}
					}
					s.packets[path]++
					s.mu.Unlock()
					s.queue(session).Push(Packet{Seq: seq, Payload: payload})
					reset(stream, s.packetReset)
				}
			} else {
				uploads[stream] = func(b []byte) { s.session(session, nil, b) }
			}
			if f.StreamEnded() { // the packet is in its headers
				data(stream, headPayload(fields), true)
			}
		case *http2.DataFrame:
			if uploads[f.StreamID] == nil {
				if s.slow && f.StreamID > last {
					refuse(f.StreamID)
				}
				continue
			}
			data(f.StreamID, f.Data(), f.StreamEnded())
		}
	}
}

// session gives a session's bytes to its download, whichever comes first.
func (s *brokenServer) session(id string, down func([]byte), b []byte) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions == nil {
		s.sessions = map[string]*brokenSession{}
	}
	x := s.sessions[id]
	if x == nil {
		x = &brokenSession{}
		s.sessions[id] = x
	}
	if down != nil {
		x.down = down
	}
	x.held = append(x.held, b...)
	if x.down != nil && len(x.held) > 0 {
		x.down(x.held)
		x.held = nil
	}
}

func (s *brokenServer) client(mode string) *Client {
	s.t.Helper()
	transport := func() http.RoundTripper {
		return NewTransport(s.dial, func(_ context.Context, c net.Conn, _ bool) (net.Conn, error) { return c, nil }, nil, nil, -1, 0)
	}
	client, err := NewClient(&Config{
		Host: "h.test", Path: "/x", Mode: mode, XPaddingBytes: "100", ScMinPostsIntervalMs: "1",
		UplinkDataPlacement: s.placement, UplinkDataKey: packetKey, UplinkChunkSize: "64",
		ReuseConfig: &ReuseConfig{MaxConcurrency: "100"},
	}, transport, nil, false)
	if err != nil {
		s.t.Fatal(err)
	}
	s.t.Cleanup(func() { client.Close() })
	return client
}

func (s *brokenServer) refused() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.refuse == 0 {
		return false
	}
	s.posts++
	if s.posts%3 != 0 {
		return false
	}
	s.refuse--
	return true
}

func (s *brokenServer) count() (conns, uploads int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.conns, s.uploads
}

// echoes sends a request through a new tunnel and reads its echo.
func echoes(client *Client, request string) error {
	conn, err := client.Dial(context.Background())
	if err != nil {
		return fmt.Errorf("dial: %w", err)
	}
	defer conn.Close()
	timer := time.AfterFunc(10*time.Second, func() { conn.Close() })
	defer timer.Stop()
	half := len(request) / 2
	for _, part := range []string{request[:half], request[half:]} {
		if _, err := conn.Write([]byte(part)); err != nil {
			return fmt.Errorf("write: %w", err)
		}
		time.Sleep(5 * time.Millisecond)
	}
	got := make([]byte, len(request))
	if n, err := io.ReadFull(conn, got); err != nil {
		return fmt.Errorf("%d of %d bytes, then: %w", n, len(got), err)
	}
	if string(got) != request {
		return fmt.Errorf("another echo than the request")
	}
	return nil
}

// A server behind nginx's keepalive_requests, or one that refuses what is over
// its limit of streams, costs no tunnel.
func TestBrokenTunnelsRefusedRequestGoesAgain(t *testing.T) {
	for _, c := range []struct{ mode, placement string }{
		{"stream-one", ""}, {"stream-up", ""}, {"packet-up", ""}, {"packet-up", "header"}, {"packet-up", "cookie"},
	} {
		t.Run(c.mode+c.placement, func(t *testing.T) {
			for name, s := range map[string]*brokenServer{
				"goaway":                   {limit: 9},
				"goaway after the request": {limit: 9, slow: true},
				"refused stream":           {limit: 1 << 20, refuse: 5},
			} {
				t.Run(name, func(t *testing.T) {
					t.Parallel()
					s.t, s.status, s.placement = t, "200", c.placement
					client := s.client(c.mode)
					for i := range 30 {
						if err := echoes(client, fmt.Sprintf("request %d of a tunnel", i)+strings.Repeat(".", 200)); err != nil {
							conns, uploads := s.count()
							t.Fatalf("tunnel %d: %v (%d connections, %d uploads)", i, err, conns, uploads)
						}
					}
					if conns, _ := s.count(); s.limit < 100 && conns < 3 {
						t.Errorf("%d connections: the limit of the server was not met", conns)
					}
				})
			}
		})
	}
}

// The start that goes again is whole, however the app wrote it, and what it
// writes meanwhile follows.
func TestBrokenTunnelsLargeStart(t *testing.T) {
	for _, mode := range []string{"stream-one", "stream-up"} {
		t.Run(mode, func(t *testing.T) {
			t.Parallel()
			requests := 1 // of the first tunnel
			if mode == "stream-up" {
				requests = 2
			}
			s := &brokenServer{t: t, limit: requests, slow: true, status: "200"}
			client := s.client(mode)
			if err := echoes(client, "first"); err != nil {
				t.Fatal(err)
			}
			if err := echoes(client, strings.Repeat("0123456789abcdef", 100<<10/16)); err != nil {
				t.Fatal(err)
			}
			// The GET and the upload go again each on its own. Where a dial takes
			// no time, the second one may start past the first's: a spare
			// connection, with nothing on it.
			if conns, _ := s.count(); conns != 2 && conns != requests+1 {
				t.Errorf("%d connections, want 2", conns)
			}
		})
	}
}

func setUploadFail(t *testing.T, quiet time.Duration) {
	q := uploadFailQuiet
	uploadFailQuiet = quiet
	t.Cleanup(func() { uploadFailQuiet = q })
}

// A tunnel whose upload was refused does not hang, and what the server still
// sends comes whole.
func TestBrokenTunnelsFailedUploadEndsReads(t *testing.T) {
	setUploadFail(t, 400*time.Millisecond)
	for _, mode := range []string{"stream-up", "packet-up"} {
		for _, tail := range []string{"", strings.Repeat("tail", 1000), "open", "201"} {
			t.Run(fmt.Sprintf("%s/tail=%d", mode, len(tail)), func(t *testing.T) {
				s := &brokenServer{t: t, limit: 100, status: "500", tail: tail, open: tail == "open"}
				if tail == "201" { // packets are taken with a 200 alone
					if mode == "stream-up" {
						t.Skip("takes any 2xx")
					}
					s.status, s.open = "201", true
				}
				conn, err := s.client(mode).Dial(context.Background())
				if err != nil {
					t.Fatal(err)
				}
				defer conn.Close()
				conn.Write([]byte("request"))
				start := time.Now()
				type result struct {
					got []byte
					err error
				}
				done := make(chan result, 1)
				go func() { b, err := io.ReadAll(conn); done <- result{b, err} }()
				select {
				case r := <-done:
					if string(r.got) != tail {
						t.Errorf("%d bytes came, want %d", len(r.got), len(tail))
					}
					if r.err == nil || !strings.Contains(r.err.Error(), s.status) {
						t.Errorf("the reads ended with %v, not with the upload's error", r.err)
					}
					if d := time.Since(start); d < 300*time.Millisecond || d > 3*time.Second {
						t.Errorf("the reads ended after %v", d)
					}
				case <-time.After(5 * time.Second):
					t.Fatal("the reads still wait 5 s after the server refused the upload")
				}
			})
		}
	}
}

// A tunnel's bytes that a server has taken do not reach it again, unless it
// says that it has not served them (RFC 9113, 8.7).
func TestBrokenTunnelsServedRequestGoesOnce(t *testing.T) {
	for code, again := range map[http2.ErrCode]bool{
		http2.ErrCodeProtocol: false, http2.ErrCodeInternal: false, http2.ErrCodeCancel: false, http2.ErrCodeRefusedStream: true,
	} {
		for _, lowers := range []bool{false, true} {
			t.Run(fmt.Sprintf("%v/lowers=%v", code, lowers), func(t *testing.T) {
				s := &brokenServer{t: t, limit: 100, status: "200", reset: code, lowers: lowers}
				conn, err := s.client("stream-one").Dial(context.Background())
				if err != nil {
					t.Fatal(err)
				}
				defer conn.Close()
				timer := time.AfterFunc(3*time.Second, func() { conn.Close() })
				defer timer.Stop()
				conn.Write([]byte("request"))
				if _, err := conn.Read(make([]byte, 1)); err == nil {
					t.Fatal("an answer")
				}
				if _, uploads := s.count(); (uploads > 1) != again {
					t.Errorf("the server got the request %d times", uploads)
				}
			})
		}
	}
}

// So with a packet, wherever its bytes are: not every server tells it from its
// copy by the number. The tunnel ends.
func TestBrokenTunnelsServedPacketGoesOnce(t *testing.T) {
	setUploadFail(t, 200*time.Millisecond)
	for _, placement := range []string{"body", "header", "cookie"} {
		for _, lowers := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/lowers=%v", placement, lowers), func(t *testing.T) {
				s := &brokenServer{t: t, limit: 100, status: "200", packetReset: http2.ErrCodeProtocol, lowers: lowers, placement: placement}
				s.servesOnce("packet-up")
			})
		}
	}
}

func (s *brokenServer) servesOnce(mode string) {
	t := s.t
	conn, err := s.client(mode).Dial(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	timer := time.AfterFunc(20*time.Second, func() { conn.Close() })
	defer timer.Stop()
	conn.Write([]byte("request"))
	got, err := io.ReadAll(conn)
	if string(got) != "request" || err == nil || !strings.Contains(err.Error(), "PROTOCOL_ERROR") {
		t.Errorf("the echo is %q, then: %v", got, err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.packets) != 1 {
		t.Errorf("%d packets, want 1", len(s.packets))
	}
	for packet, n := range s.packets {
		if n != 1 {
			t.Errorf("packet %s was taken %d times", packet, n)
		}
	}
}

// slowReader gives a byte each step until it is closed, the last ones after
// a stall.
type slowReader struct {
	step   time.Duration
	left   int
	stall  time.Duration
	closed chan struct{}
	once   sync.Once
}

func (r *slowReader) Read(b []byte) (int, error) {
	if r.left == 0 {
		return 0, io.EOF
	}
	step := r.step
	if r.left == 5 {
		step += r.stall
	}
	select {
	case <-time.After(step):
		r.left--
		b[0] = 'x'
		return 1, nil
	case <-r.closed:
		return 0, net.ErrClosed
	}
}

func (r *slowReader) Close() error {
	r.once.Do(func() { close(r.closed) })
	return nil
}

func TestBrokenTunnelsUploadWatch(t *testing.T) {
	setUploadFail(t, 200*time.Millisecond)
	lost := fmt.Errorf("the upload is lost")
	read := func(r *slowReader, before time.Duration) (int, error, time.Duration) {
		r.closed = make(chan struct{})
		w := newUploadWatch(r)
		start := time.Now()
		w.fail(lost)
		time.Sleep(before)
		b, err := io.ReadAll(w)
		return len(b), err, time.Since(start)
	}
	// A download that goes on comes whole and ends as it ends.
	if n, err, _ := read(&slowReader{step: 20 * time.Millisecond, left: 30}, 0); n != 30 || err != nil {
		t.Errorf("a download that goes on: %d bytes, %v", n, err)
	}
	// One that says nothing ends with the upload's error.
	if n, err, d := read(&slowReader{step: time.Hour, left: 1}, 0); n != 0 || err != lost || d > time.Second {
		t.Errorf("a silent download: %d bytes, %v after %v", n, err, d)
	}
	// So does one that has said something.
	if n, err, _ := read(&slowReader{step: 10 * time.Millisecond, left: 10, stall: 600 * time.Millisecond}, 0); n != 5 || err != lost {
		t.Errorf("a download that stalls: %d bytes, %v", n, err)
	}
	// An app that does not read is not waiting.
	if n, err, _ := read(&slowReader{step: time.Millisecond, left: 5}, 600*time.Millisecond); n != 5 || err != nil {
		t.Errorf("a stopped reader: %d bytes, %v", n, err)
	}
}

// An app that takes its answer slowly gets all of it, though the server
// refuses what it still uploads.
func TestBrokenTunnelsAnswerOutlivesTheUpload(t *testing.T) {
	setUploadFail(t, 400*time.Millisecond)
	answer := strings.Repeat("answer", 50<<10)
	for _, mode := range []string{"stream-one", "stream-up", "packet-up"} {
		t.Run(mode, func(t *testing.T) {
			t.Parallel()
			s := &brokenServer{t: t, limit: 100, status: "500", tail: answer}
			if mode == "stream-one" {
				s = &brokenServer{t: t, limit: 100, status: "200", ends: answer}
			}
			conn, err := s.client(mode).Dial(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			ln, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer ln.Close()
			app, err := net.Dial("tcp", ln.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer app.Close()
			inbound, err := ln.Accept()
			if err != nil {
				t.Fatal(err)
			}
			go N.RelayTunnel(inbound, conn)
			go func() {
				for {
					if _, err := app.Write(make([]byte, 4<<10)); err != nil {
						return
					}
					time.Sleep(time.Millisecond)
				}
			}()
			got, b := 0, make([]byte, 16<<10)
			for got < len(answer) {
				n, err := app.Read(b)
				got += n
				if err != nil {
					t.Fatalf("%d of %d bytes, then: %v", got, len(answer), err)
				}
				time.Sleep(5 * time.Millisecond)
			}
		})
	}
}
