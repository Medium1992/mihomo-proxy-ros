//go:build go1.22

package gun

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"

	"github.com/metacubex/http/http2"
	"github.com/metacubex/http/http2/hpack"
	N "github.com/metacubex/mihomo/common/net"
)

// The server ends the stream with its answer while the app still uploads, as
// one whose target has ended: the app gets the whole answer, however slowly it
// takes it.
func TestBrokenTunnelsGunAnswerOutlivesTheUpload(t *testing.T) {
	answer := bytes.Repeat([]byte("answer"), 50<<10)
	conn := dialGun(t, func(fr *http2.Framer, stream uint32) {
		var headers bytes.Buffer
		hpack.NewEncoder(&headers).WriteField(hpack.HeaderField{Name: ":status", Value: "200"})
		fr.WriteHeaders(http2.HeadersFrameParam{StreamID: stream, BlockFragment: headers.Bytes(), EndHeaders: true})
		for b := answer; len(b) > 0; {
			n := min(len(b), 8<<10)
			message := append([]byte{0, 0, 0, 0, 0, 0x0A}, binary.AppendUvarint(nil, uint64(n))...)
			binary.BigEndian.PutUint32(message[1:], uint32(len(message)-5+n))
			fr.WriteData(stream, false, append(message, b[:n]...))
			b = b[n:]
		}
		fr.WriteData(stream, true, nil)
		fr.WriteRSTStream(stream, http2.ErrCodeNo)
	})
	app, inbound := net.Pipe()
	defer app.Close()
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
}

// dialGun opens a tunnel to a server that does serve once the tunnel's first
// DATA has come.
func dialGun(t *testing.T, serve func(fr *http2.Framer, stream uint32)) net.Conn {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		io.ReadFull(c, make([]byte, len(http2.ClientPreface)))
		fr := http2.NewFramer(c, c)
		fr.WriteSettings()
		for served := false; ; {
			f, err := fr.ReadFrame()
			if err != nil {
				return
			}
			switch f := f.(type) {
			case *http2.SettingsFrame:
				if !f.IsAck() {
					fr.WriteSettingsAck()
				}
			case *http2.DataFrame:
				if !served {
					served = true
					serve(fr, f.StreamID)
				}
			}
		}
	}()
	transport := NewTransport(func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, ln.Addr().String())
	}, nil, &Config{Host: "h.test"})
	t.Cleanup(func() { transport.Close() })
	conn, err := transport.Dial()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return conn
}
