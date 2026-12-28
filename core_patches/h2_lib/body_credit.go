package PACKAGE

// takeUnread is what a closed body still held, once: the library counts it
// anew for each Close, and the server got the connection's credit twice.
func (b PREFIXtransportResponseBody) takeUnread() int {
	p := &b.cs.bufPipe
	p.mu.Lock()
	defer p.mu.Unlock()
	n := p.unread
	p.unread = 0
	return n
}
