//go:build go1.22

package vision

import (
	"bytes"
	"io"
	"math/rand"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/common/buf"
	N "github.com/metacubex/mihomo/common/net"

	"github.com/gofrs/uuid/v5"
	"github.com/metacubex/sing/common/network"
)

// sharedRecord is an inner TLS record of n bytes.
func sharedRecord(typ byte, n int) []byte {
	b := make([]byte, 5+n)
	for i := range b {
		b[i] = byte(i*7 + n)
	}
	b[0], b[1], b[2], b[3], b[4] = typ, 3, 3, byte(n>>8), byte(n)
	return b
}

// Past the hellos both directions of a connection go at once, over the switch
// to direct copy too, while its headroom and its upstream are asked for.
// go test -race tells more of it than the bytes do.
func TestDataRacesVision(t *testing.T) {
	hello := func(typ byte) []byte { // enough for the filter to know TLS 1.3
		b := sharedRecord(0x16, 200)
		b[5], b[43] = typ, 0
		b[44], b[45] = 0x13, 0x01
		copy(b[60:], tls13SupportedVersions)
		return b
	}
	stream := func(seed int64) (b []byte) {
		r := rand.New(rand.NewSource(seed))
		for range 40 {
			b = append(b, sharedRecord(0x17, 1+r.Intn(4000))...)
		}
		return b
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	for i := range 20 {
		id := uuid.Must(uuid.NewV4())
		one, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		two, err := ln.Accept()
		if err != nil {
			t.Fatal(err)
		}
		deadline := time.Now().Add(20 * time.Second)
		one.SetDeadline(deadline)
		two.SetDeadline(deadline)
		// one connection stands for the outer TLS and what is under it
		end := func(c net.Conn) *Conn {
			v := &Conn{Conn: c, netConn: c, ExtendedReader: N.NewExtendedReader(c), ExtendedWriter: N.NewExtendedWriter(c), userUUID: id, writeOnceUserUUID: id.Bytes()}
			v.start()
			return v
		}
		a, b := end(one), end(two)
		up, down := stream(int64(i)), stream(int64(-i-1))
		var wg sync.WaitGroup
		send := func(c *Conn, s []byte) {
			defer wg.Done()
			for len(s) > 0 {
				n := min(len(s), 3000)
				p := buf.NewSize(network.CalculateFrontHeadroom(c) + n + network.CalculateRearHeadroom(c))
				p.Resize(network.CalculateFrontHeadroom(c), 0)
				p.Write(s[:n])
				if err := c.WriteBuffer(p); err != nil {
					t.Errorf("write: %v", err)
					return
				}
				s = s[n:]
			}
		}
		receive := func(c *Conn, want []byte) {
			got := make([]byte, len(want))
			if _, err := io.ReadFull(c, got); err != nil || !bytes.Equal(got, want) {
				t.Errorf("read: %v, the stream whole: %v", err, bytes.Equal(got, want))
			}
			c.ReaderReplaceable()
			c.NeedHandshake()
		}
		wg.Add(2)
		client, server := hello(tlsHandshakeTypeClientHello), hello(tlsHandshakeTypeServerHello)
		go send(a, client)
		receive(b, client)
		go send(b, server)
		receive(a, server)
		wg.Wait()
		wg.Add(4)
		go send(a, up)
		go func() { defer wg.Done(); receive(a, down) }()
		go send(b, down)
		go func() { defer wg.Done(); receive(b, up) }()
		wg.Wait()
		if !a.WriterReplaceable() || !b.WriterReplaceable() {
			t.Error("no direct copy: the filter did not see TLS 1.3")
		}
		a.Close()
		b.Close()
	}
}
