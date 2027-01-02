//go:build go1.22

package encryption

import (
	"context"
	"io"
	"net"
	"testing"
	"time"
)

// The end of an upload passes the encryption, 0-RTT or not, and a server that
// no longer knows the ticket gets it with the request that goes again.
func TestBrokenTunnelsEncryptionHalfClose(t *testing.T) {
	for _, mode := range []string{"native", "random"} {
		private, password, _, err := GenX25519("")
		if err != nil {
			t.Fatal(err)
		}
		secret := "mlkem768x25519plus." + mode + ".600s." + private
		s, err := NewServer(secret)
		if err != nil {
			t.Fatal(err)
		}
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		servers := make(chan *ServerInstance, 8)
		go func() {
			for {
				conn, err := ln.Accept()
				if err != nil {
					return
				}
				go func(s *ServerInstance) {
					defer conn.Close()
					c, err := s.Handshake(conn, nil)
					if err != nil {
						return
					}
					request, err := io.ReadAll(c) // until the end of the upload
					if err == nil {
						_, _ = c.Write(append([]byte("got "), request...))
					}
				}(<-servers)
			}
		}()
		client, err := NewClient("mlkem768x25519plus." + mode + ".0rtt." + password)
		if err != nil {
			t.Fatal(err)
		}
		dial := func() (net.Conn, error) { return net.Dial("tcp", ln.Addr().String()) }
		for _, name := range []string{"full handshake", "0-RTT", "stale ticket"} {
			if name == "stale ticket" {
				fresh, err := NewServer(secret)
				if err != nil {
					t.Fatal(err)
				}
				s = fresh
				servers <- s
			}
			servers <- s
			raw, err := dial()
			if err != nil {
				t.Fatal(err)
			}
			raw.SetDeadline(time.Now().Add(10 * time.Second))
			c, err := client.HandshakeRedial(raw, func(ctx context.Context) (net.Conn, error) { return dial() })
			if err != nil {
				t.Fatalf("%s, %s: %v", mode, name, err)
			}
			if _, err = c.Write([]byte(name)); err != nil {
				t.Fatalf("%s, %s: write: %v", mode, name, err)
			}
			if err = c.CloseWrite(); err != nil {
				t.Fatalf("%s, %s: CloseWrite: %v", mode, name, err)
			}
			c.SetDeadline(time.Now().Add(10 * time.Second))
			got, err := io.ReadAll(c)
			if string(got) != "got "+name {
				t.Errorf("%s, %s: %q, %v", mode, name, got, err)
			}
			c.Close()
		}
	}
}
