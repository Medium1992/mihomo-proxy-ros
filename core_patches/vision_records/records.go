package vision

// Where the padding of a Vision writer ends: XTLS/Xray-core#7452 (3f47266d
// in v26.12.22). Upstream mihomo ends it, and goes
// on over the bare socket, at the first write that starts with an
// application data record, whole or not. A record that came in two reads
// then went out half inside the outer TLS and half after it, so what
// followed on the wire was no TLS record at all.
//
// Here the inner stream is read as TLS records across writes. The padding
// ends on the last whole application data record of a write, and the rest
// of that write follows the switch.

import (
	"bytes"

	"github.com/metacubex/mihomo/common/buf"
)

const (
	recordHeaderLen = 5
	// maxInnerRecord is TLS's largest record, RFC 5246's 2^14 + 2048. Past
	// it a header is none: the tracking was lost.
	maxInnerRecord = 1<<14 + 2048

	recordChangeCipherSpec = 0x14
	recordHandshake        = 0x16
	recordApplicationData  = 0x17
)

// innerRecords is where the inner stream stands between two writes.
type innerRecords struct {
	left   int    // bytes of the current record still to come
	typ    byte   // its type
	header []byte // the start of a record header the last write cut
}

// end takes b, the next bytes of the inner stream, and returns how many of
// them end on its last whole application data record, 0 for none. A write
// with a handshake record in it has none: neither does one with a
// ChangeCipherSpec, where Xray takes the client's Finished after it and
// sends the first request, whose length says most, without padding. Bytes
// that are not TLS records lose the tracking, and the next write is taken to
// start a record.
func (r *innerRecords) end(b []byte) int {
	lead := len(r.header)
	if lead > 0 {
		b = append(r.header, b...)
		r.header = nil
	}
	at, typ := r.left, r.typ
	end, handshake := 0, at > 0 && typ != recordApplicationData
	if at > 0 && !handshake && at <= len(b) {
		end = at
	}
	for at+recordHeaderLen <= len(b) {
		typ = b[at]
		length := int(b[at+3])<<8 | int(b[at+4])
		if typ < recordChangeCipherSpec || typ > recordApplicationData || b[at+1] != 0x03 || length > maxInnerRecord {
			*r = innerRecords{}
			return 0
		}
		handshake = handshake || typ == recordHandshake || typ == recordChangeCipherSpec
		at += recordHeaderLen + length
		if typ == recordApplicationData && at <= len(b) {
			end = at
		}
	}
	if at < len(b) {
		*r = innerRecords{header: bytes.Clone(b[at:])}
	} else {
		*r = innerRecords{left: at - len(b), typ: typ}
	}
	if handshake || end <= lead {
		return 0
	}
	return end - lead
}

// splitRecords says whether the padding ends with buffer, and cuts off what
// goes after the switch: rest, nil for nothing.
func (vc *Conn) splitRecords(buffer *buf.Buffer) (ends bool, rest *buf.Buffer) {
	end := vc.writeRecords.end(buffer.Bytes())
	if !vc.isTLS || end == 0 {
		return false, nil
	}
	if end < buffer.Len() {
		front, rear := vc.FrontHeadroom(), vc.RearHeadroom()
		rest = buf.NewSize(front + buffer.Len() - end + rear)
		rest.Resize(front, 0)
		buf.Must(buf.Error(rest.Write(buffer.From(end))))
		buffer.Truncate(end)
	}
	return true, rest
}
