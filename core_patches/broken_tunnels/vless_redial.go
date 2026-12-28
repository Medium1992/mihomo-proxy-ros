package outbound

import (
	"context"
	"net"
)

// redialTransport opens another connection to the server, up to where the
// VLESS encryption begins: for a request that goes again, see
// transport/vless/encryption/encryption_replay.go.
func (v *Vless) redialTransport(ctx context.Context) (net.Conn, error) {
	c, err := v.dialContext(ctx)
	if err != nil {
		return nil, err
	}
	conn, err := v.StreamConnContext(ctx, c, nil)
	if err != nil {
		_ = c.Close()
		return nil, err
	}
	return conn, nil
}
