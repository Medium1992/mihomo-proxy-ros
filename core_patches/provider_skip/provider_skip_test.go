package provider

import "testing"

// Один битый узел подписки не роняет остальных; подписка из одних битых —
// ошибка, как и была.
func TestProviderSkipsAnInvalidProxy(t *testing.T) {
	parse, err := NewProxiesParser("sub", nil, "", "", "", "", overrideSchema{}, "")
	if err != nil {
		t.Fatal(err)
	}
	const one, bad, two = `
  - {name: one, type: socks5, server: 127.0.0.1, port: 1080}`, `
  - {name: bad, type: no-such-type, server: 127.0.0.1, port: 1080}
  - {name: no-port, type: socks5, server: 127.0.0.1}`, `
  - {name: two, type: http, server: 127.0.0.1, port: 8080}`
	proxies, err := parse([]byte("proxies:" + one + bad + two))
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, p := range proxies {
		names = append(names, p.Name())
	}
	if len(names) != 2 || names[0] != "one" || names[1] != "two" {
		t.Errorf("the provider has %q", names)
	}
	if proxies, err := parse([]byte("proxies:" + bad)); err == nil {
		t.Errorf("a provider of invalid proxies alone gives %d", len(proxies))
	}
}
