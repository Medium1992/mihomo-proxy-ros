package gun

import "io"

// CloseWrite ends the request's body and leaves its answer open: an
// application that has sent all it had and waits (curl of a request with a
// body, nc, a backup over ssh) gets the answer. With no CloseWrite here the
// copy loop closed the tunnel whole, and the answer was lost. A server's Conn
// has no body of its own to end.
func (g *Conn) CloseWrite() error {
	if body, ok := g.writer.(interface{ CloseWithError(error) error }); ok {
		return body.CloseWithError(io.EOF)
	}
	return g.Close()
}
