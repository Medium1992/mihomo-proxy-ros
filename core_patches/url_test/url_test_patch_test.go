package adapter

import (
	"context"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
)

// With unified-delay, a second HEAD that does not come leaves the delay of
// the first answer, not the time spent waiting for the second
// (core_patches/url_test).
func TestURLTestUnifiedDelaySecondStalls(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) > 1 {
			<-r.Context().Done() // the client gives up
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()
	saved := UnifiedDelay.Load()
	UnifiedDelay.Store(true)
	defer UnifiedDelay.Store(saved)

	proxy := NewProxy(outbound.NewDirect())
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	delay, err := proxy.URLTest(ctx, srv.URL+"/generate_204", nil)
	if err != nil {
		t.Fatal(err)
	}
	if delay == 0 || delay > 2000 {
		t.Fatalf("delay %d ms: the stalled second HEAD was counted", delay)
	}
}
