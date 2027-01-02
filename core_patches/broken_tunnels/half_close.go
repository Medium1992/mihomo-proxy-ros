package xhttp

import "io"

// CloseWrite ends the upload and leaves the download open, in stream-one and
// stream-up, whose upload is the body of one request. packet-up has no way to
// tell the server that there is no more, and a server's Conn has nothing to
// end apart from the answer itself: those close whole, as they did. Left open
// they would wait for the server's idle timeout after every application that
// is simply gone, which looks the same from here.
func (c *Conn) CloseWrite() error {
	if body, ok := c.writer.(interface{ CloseWithError(error) error }); ok {
		return body.CloseWithError(io.EOF)
	}
	return c.Close()
}
