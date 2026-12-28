//go:build go1.21

package vision

import (
	"bytes"
	"encoding/binary"
	"math/rand"
	"net"
	"testing"

	"github.com/metacubex/mihomo/common/buf"
	N "github.com/metacubex/mihomo/common/net"

	"github.com/gofrs/uuid/v5"
)

type recordSink struct {
	net.Conn
	out *bytes.Buffer
}

func (s recordSink) Write(b []byte) (int, error) { return s.out.Write(b) }

func innerRecord(typ byte, n int) []byte {
	b := make([]byte, 5+n)
	for i := range b {
		b[i] = byte(i*7 + n)
	}
	b[0], b[1], b[2] = typ, 3, 3
	binary.BigEndian.PutUint16(b[3:], uint16(n))
	return b
}

// visionEnd writes stream through a Vision writer in the given writes, the
// last length repeated, and returns where the padding ended (-1: it did
// not), the command it ended with, and what a reader puts together.
func visionEnd(t *testing.T, stream []byte, writes []int, isTLS, xtls bool) (end int, command byte, got []byte) {
	t.Helper()
	var tls, raw bytes.Buffer
	id := uuid.Must(uuid.NewV4())
	c := &Conn{ExtendedWriter: N.NewExtendedWriter(recordSink{out: &tls}), netConn: recordSink{out: &raw}, Conn: recordSink{}, writeOnceUserUUID: id.Bytes()}
	// as core_patches/data_races has them
	c.filter.innerTLS = innerTLS{isTLS: isTLS, isTLS12orAbove: true, enableXTLS: xtls}
	c.writeFilterApplicationData.Store(true)
	for i, left := 0, stream; len(left) > 0; i++ {
		n := min(writes[min(i, len(writes)-1)], len(left))
		if i%2 == 0 {
			if _, err := c.Write(bytes.Clone(left[:n])); err != nil {
				t.Fatal(err)
			}
		} else {
			b := buf.NewSize(c.FrontHeadroom() + n + c.RearHeadroom())
			b.Resize(c.FrontHeadroom(), 0)
			b.Write(left[:n])
			if err := c.WriteBuffer(b); err != nil {
				t.Fatal(err)
			}
		}
		left = left[n:]
	}
	in := tls.Bytes()
	if !bytes.Equal(in[:16], id.Bytes()) {
		t.Fatal("no UUID first")
	}
	in, end = in[16:], -1
	for len(in) > 0 {
		command = in[0]
		content, padding := int(binary.BigEndian.Uint16(in[1:])), int(binary.BigEndian.Uint16(in[3:]))
		got = append(got, in[5:5+content]...)
		in = in[5+content+padding:]
		if command != commandPaddingContinue {
			end = len(got)
			got = append(got, in...)
			break
		}
	}
	if raw.Len() > 0 && command != commandPaddingDirect {
		t.Fatal("bytes went raw without the command")
	}
	return end, command, append(got, raw.Bytes()...)
}

func TestVisionRecordsEndThePadding(t *testing.T) {
	join := func(records ...[]byte) []byte { return bytes.Join(records, nil) }
	big := innerRecord(0x17, 16401)
	finished := join(innerRecord(0x14, 1), innerRecord(0x17, 53))
	for _, c := range []struct {
		name   string
		stream []byte
		writes []int
		want   int
	}{
		{"a record in two reads", join(big, big), []int{1400, 15006, 100}, 16406},
		{"a record and a part of the next", join(big, big), []int{20000}, 16406},
		{"many reads", join(big, big, big), []int{8192}, 16406},
		{"cut inside a header", join(innerRecord(0x17, 100), big, big), []int{3, 20000}, 105 + 16406},
		{"Finished with its ChangeCipherSpec stays padded with the request", join(finished, innerRecord(0x17, 300), big), []int{64, 305, 4096}, 64 + 305},
		{"Finished alone", join(finished, innerRecord(0x17, 300)), []int{6, 58, 305}, 64},
		{"a handshake record in the write", join(innerRecord(0x16, 300), innerRecord(0x17, 80), innerRecord(0x17, 90)), []int{390, 95}, 390 + 95},
	} {
		end, command, got := visionEnd(t, c.stream, c.writes, true, true)
		if end != c.want || command != commandPaddingDirect || !bytes.Equal(got, c.stream) {
			t.Errorf("%s: ended at %d with command %d, want %d; the stream whole: %v", c.name, end, command, c.want, bytes.Equal(got, c.stream))
		}
	}
	// without XTLS the padding ends inside the outer TLS
	if end, command, got := visionEnd(t, join(big, big), []int{1400, 20000}, true, false); end != 16406 || command != commandPaddingEnd || !bytes.Equal(got, join(big, big)) {
		t.Errorf("TLS 1.2: ended at %d with command %d", end, command)
	}
	// nothing ends it where no TLS was seen
	if end, _, got := visionEnd(t, big, []int{1400}, false, false); end != -1 || !bytes.Equal(got, big) {
		t.Errorf("no TLS seen: ended at %d", end)
	}
}

func TestVisionRecordsAnyWrites(t *testing.T) {
	r := rand.New(rand.NewSource(1))
	for i := 0; i < 300; i++ {
		stream := append(innerRecord(0x16, 900), innerRecord(0x14, 1)...)
		ends := map[int]bool{}
		for j := 0; j < 18; j++ {
			n := []int{16401, 37, 9000, 1}[r.Intn(4)]
			if j >= 12 {
				n = 16401 // past any write that holds the handshake
			}
			stream = append(stream, innerRecord(0x17, n)...)
			ends[len(stream)] = true
		}
		writes := make([]int, 16)
		for j := range writes {
			writes[j] = 1 + r.Intn([]int{8, 2000, 40000}[r.Intn(3)])
		}
		end, command, got := visionEnd(t, stream, writes, true, true)
		if !ends[end] || command != commandPaddingDirect || !bytes.Equal(got, stream) {
			t.Fatalf("writes %v: ended at %d with command %d, the stream whole: %v", writes, end, command, bytes.Equal(got, stream))
		}
	}
}
