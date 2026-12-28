package xhttp

import (
	"bytes"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
)

// Тело packet-up перематывается: GetBody отдаёт те же байты сколько угодно
// раз. Без тела (данные в заголовках) перематывать нечего.
func TestCoalesceDialsPacketUpGetBody(t *testing.T) {
	data := []byte("packet-up payload")
	req, err := http.NewRequest("POST", "https://example.com/xhttp", nil)
	if err != nil {
		t.Fatal(err)
	}
	cfg := &Config{Host: "example.com", Path: "/xhttp", Mode: "packet-up"}
	if err := cfg.FillPacketRequest(req, "session", "0", data); err != nil {
		t.Fatal(err)
	}
	if req.GetBody == nil {
		t.Fatal("packet-up request has no GetBody")
	}
	for i := 0; i < 2; i++ {
		body, err := req.GetBody()
		if err != nil {
			t.Fatal(err)
		}
		got, err := io.ReadAll(body)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(got, data) {
			t.Fatalf("GetBody #%d returned %q, want %q", i+1, got, data)
		}
	}

	req, err = http.NewRequest("POST", "https://example.com/xhttp", nil)
	if err != nil {
		t.Fatal(err)
	}
	cfg = &Config{Host: "example.com", Path: "/xhttp", Mode: "packet-up", UplinkDataPlacement: PlacementHeader}
	if err := cfg.FillPacketRequest(req, "session", "0", data); err != nil {
		t.Fatal(err)
	}
	if req.Body != nil || req.GetBody != nil {
		t.Fatal("packet-up request with data in headers has a body")
	}
}

// Сервер с лимитом потоков меньше, чем клиент шлёт до его SETTINGS: холодный
// залп packet-up на одном соединении отбивается с REFUSED_STREAM, и отбитые
// запросы net/http повторяет. Сессии проходят, а не висят до тайм-аута; терять
// можно только запрос, сброшенный с PROTOCOL_ERROR (см. inFlight).
func TestCoalesceDialsPacketUpLowStreamLimit(t *testing.T) {
	leakCheck(t)
	handler, err := NewServerHandler(ServerOption{
		Config: Config{Path: "/xhttp", Mode: "packet-up"},
		ConnHandler: func(conn net.Conn) {
			defer conn.Close()
			io.Copy(conn, conn)
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewUnstartedServer(handler)
	srv.EnableHTTP2 = true
	srv.Config.HTTP2 = &http.HTTP2Config{MaxConcurrentStreams: 8}
	var conns atomic.Int64
	srv.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			conns.Add(1)
		}
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)

	for round := 0; round < 3; round++ {
		conns.Store(0)
		client := standClient(t, srv.Listener.Addr().String(), "packet-up", &ReuseConfig{MaxConnections: "1"}, nil)
		failed, err := sessions(client, 80, 10*time.Second, 4<<10)
		if failed > inFlight(conns.Load()) || failed != 0 && !strings.Contains(err.Error(), "PROTOCOL_ERROR") {
			t.Fatalf("round %d: %d of 80 sessions failed over %d connections: %v", round, failed, conns.Load(), err)
		}
		client.Close()
	}
}
