package dns

import (
	"net"
	"net/netip"
	"testing"

	"github.com/metacubex/mihomo/component/fakeip"
	C "github.com/metacubex/mihomo/constant"
	icontext "github.com/metacubex/mihomo/context"
	R "github.com/metacubex/mihomo/rules"

	D "github.com/miekg/dns"
)

type fakeIPSrcWriter struct {
	D.ResponseWriter
	from net.Addr
	msg  *D.Msg
}

func (w *fakeIPSrcWriter) RemoteAddr() net.Addr    { return w.from }
func (w *fakeIPSrcWriter) WriteMsg(m *D.Msg) error { w.msg = m; return nil }

// Через сервер целиком: клиент из правила получает настоящий адрес, другие —
// fake-ip, а правила по домену действуют на всех.
func TestFakeIPSrcAnswersByClient(t *testing.T) {
	pool, err := fakeip.New(fakeip.Options{IPNet: netip.MustParsePrefix("198.18.0.0/16"), Size: 100})
	if err != nil {
		t.Fatal(err)
	}
	var rules []C.Rule
	for _, r := range [][3]string{{"SRC-IP-CIDR", "192.168.88.0/28", "real-ip"}, {"DOMAIN-SUFFIX", "lan", "real-ip"}, {"MATCH", "", "fake-ip"}} {
		rule, err := R.ParseRule(r[0], r[1], r[2], nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		rules = append(rules, rule)
	}
	upstream := func(_ *icontext.DNSContext, r *D.Msg) (*D.Msg, error) {
		m := new(D.Msg)
		m.SetReply(r)
		m.Answer = []D.RR{&D.A{Hdr: D.RR_Header{Name: r.Question[0].Name, Rrtype: D.TypeA, Class: D.ClassINET, Ttl: 60}, A: net.IPv4(203, 0, 113, 7)}}
		return m, nil
	}
	server := &Server{service: &Service{handler: withFakeIP(&fakeip.Skipper{Rules: rules}, pool, nil, 1)(upstream)}}
	for _, c := range []struct {
		from net.Addr
		name string
		real bool
	}{
		{&net.UDPAddr{IP: net.IPv4(192, 168, 88, 5), Port: 5353}, "example.com.", true},
		{&net.TCPAddr{IP: net.ParseIP("::ffff:192.168.88.5"), Port: 5353}, "example.com.", true},
		{&net.UDPAddr{IP: net.IPv4(192, 168, 88, 77), Port: 5353}, "example.com.", false},
		{&net.UDPAddr{IP: net.IPv4(192, 168, 88, 77), Port: 5353}, "router.lan.", true},
		{nil, "example.com.", false},
	} {
		for _, h := range []D.Handler{server.UDPHandler(), server.TCPHandler()} {
			q := new(D.Msg)
			q.SetQuestion(c.name, D.TypeA)
			w := &fakeIPSrcWriter{from: c.from}
			h.ServeDNS(w, q)
			if w.msg == nil || len(w.msg.Answer) != 1 {
				t.Fatalf("%v, %s: %v", c.from, c.name, w.msg)
			}
			if ip := w.msg.Answer[0].(*D.A).A; ip.Equal(net.IPv4(203, 0, 113, 7)) != c.real {
				t.Errorf("%v asks for %s and gets %v", c.from, c.name, ip)
			}
		}
	}
}
