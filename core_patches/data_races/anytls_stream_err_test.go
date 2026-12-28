package session

import (
	"net"
	"sync"
	"testing"
)

// A stream is ended by the session's reader while it is read and written. For
// go test -race.
func TestDataRacesAnyTLSStream(t *testing.T) {
	for i := 0; i < 200; i++ {
		s := newStream(1, &Session{})
		var wg sync.WaitGroup
		wg.Add(2)
		go func() { defer wg.Done(); s.closeLocally() }()
		go func() {
			defer wg.Done()
			if _, err := s.Read(make([]byte, 1)); err != net.ErrClosed {
				t.Errorf("read: %v", err)
			}
		}()
		s.dieErr.Load()
		wg.Wait()
		if _, err := s.Write([]byte("x")); err != net.ErrClosed {
			t.Fatalf("write: %v", err)
		}
	}
}
