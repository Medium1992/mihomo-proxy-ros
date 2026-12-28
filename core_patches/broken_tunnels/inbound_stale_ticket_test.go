//go:build go1.22

package inbound_test

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"io"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/http"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/common/replay"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener/inbound"
	"github.com/metacubex/mihomo/transport/vless/encryption"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// A client that holds a 0-RTT ticket of a server that was restarted loses no
// request: a full handshake, the ticket, the restart, then a request on the
// stale ticket and one after it (the scenario of XTLS/Xray-core#7693), here
// through every XOR mode, transport and with Vision.
func TestStaleTicketVless(t *testing.T) {
	seed, client, _, err := encryption.GenMLKEM768("")
	require.NoError(t, err)
	private, password, _, err := encryption.GenX25519("")
	require.NoError(t, err)
	// Nothing stays counted as kept once all tunnels have ended.
	t.Cleanup(func() {
		assert.Eventually(t, func() bool {
			if !replay.Take(replay.Total) {
				return false
			}
			replay.Give(replay.Total)
			return true
		}, 5*time.Second, 20*time.Millisecond, "replay counts more than is kept")
	})
	for _, mode := range []string{"native", "xorpub", "random"} {
		for _, network := range []string{"tcp", "ws", "grpc", "xhttp"} {
			for _, flow := range []string{"", "xtls-rprx-vision"} {
				t.Run(mode+"/"+network+"/"+flow, func(t *testing.T) {
					t.Parallel()
					in := inbound.VlessOption{Decryption: "mlkem768x25519plus." + mode + ".600s." + private + "." + seed}
					out := outbound.VlessOption{
						Encryption: "mlkem768x25519plus." + mode + ".0rtt." + password + "." + client,
						Network:    network,
						Flow:       flow,
					}
					switch network {
					case "ws":
						in.WsPath = "/ws"
						out.WSOpts = outbound.WSOptions{Path: "/ws"}
					case "grpc":
						in.GrpcServiceName = "GunService"
						out.GrpcOpts = outbound.GrpcOptions{GrpcServiceName: "GunService"}
					case "xhttp":
						in.XHTTPConfig = inbound.XHTTPConfig{Path: "/x"}
						out.XHTTPOpts = outbound.XHTTPOptions{Path: "/x", Mode: "packet-up"}
					}
					testStaleTicket(t, in, out)
				})
			}
		}
	}
}

func testStaleTicket(t *testing.T, inOptions inbound.VlessOption, outOptions outbound.VlessOption) {
	tunnel := NewHttpTestTunnel()
	defer tunnel.Close()
	listen := func(port string) *inbound.Vless {
		options := inOptions
		options.BaseOption = inbound.BaseOption{NameStr: "vless_inbound", Listen: "127.0.0.1", Port: port}
		options.Users = []inbound.VlessUser{{Username: "test", UUID: userUUID, Flow: "xtls-rprx-vision"}}
		in, err := inbound.NewVless(&options)
		require.NoError(t, err)
		require.NoError(t, in.Listen(tunnel))
		return in
	}
	server := listen("0")
	addr, err := netip.ParseAddrPort(server.Address())
	require.NoError(t, err)

	outOptions.Name = "vless_outbound"
	outOptions.Server = addr.Addr().String()
	outOptions.Port = int(addr.Port())
	outOptions.UUID = userUUID
	outOptions.DialerForAPI = tunnel.NewDialer()
	outOptions.TunnelForAPI = tunnel
	client, err := outbound.NewVless(outOptions)
	require.NoError(t, err)
	defer client.Close()

	// The first request leaves the ticket, the others use it.
	tunnel.DoSequentialTest(t, client)
	for range 2 {
		require.NoError(t, server.Close())
		server = listen(addr.String()[len(addr.Addr().String())+1:])
		tunnel.DoSequentialTest(t, client)
	}
	// All of a burst hold the stale ticket.
	require.NoError(t, server.Close())
	server = listen(addr.String()[len(addr.Addr().String())+1:])
	defer server.Close()
	burst.Lock() // what is kept for all tunnels has a limit
	defer burst.Unlock()
	var wg sync.WaitGroup
	for range 40 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			assert.NoError(t, post(client, 16<<10))
		}()
	}
	wg.Wait()
}

var burst sync.Mutex

func post(client C.ProxyAdapter, size int) error {
	conn, err := client.DialContext(context.Background(), &C.Metadata{NetWork: C.TCP, DstIP: remoteAddr, DstPort: 80})
	if err != nil {
		return err
	}
	defer conn.Close()
	timer := time.AfterFunc(20*time.Second, func() { conn.Close() })
	defer timer.Stop()
	req, err := http.NewRequest(http.MethodPost, fmt.Sprintf("http://%s%s?size=%d", remoteAddr, httpPath, size), bytes.NewReader(httpData[:size]))
	if err != nil {
		return err
	}
	if err = req.Write(conn); err != nil {
		return fmt.Errorf("write: %w", err)
	}
	resp, err := http.ReadResponse(bufio.NewReader(conn), req)
	if err != nil {
		return fmt.Errorf("answer: %w", err)
	}
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	if !bytes.Equal(data, httpData[:size]) {
		return fmt.Errorf("%d bytes of another answer", len(data))
	}
	return nil
}
