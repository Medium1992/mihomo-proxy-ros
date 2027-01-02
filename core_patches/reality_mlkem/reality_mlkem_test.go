package outbound

import (
	"testing"

	"github.com/metacubex/mihomo/common/structure"
)

const mlkemTestKey = "Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBrjqnAw"

func TestRealityMLKEMDefault(t *testing.T) {
	decoder := structure.NewDecoder(structure.Option{TagName: "proxy", WeaklyTypedInput: true, KeyReplacer: structure.DefaultKeyReplacer})
	for name, c := range map[string]struct {
		value any
		want  bool
	}{"absent": {nil, true}, "true": {true, true}, "false": {false, false}} {
		opts := map[string]any{"public-key": mlkemTestKey}
		if c.value != nil {
			opts["support-x25519mlkem768"] = c.value
		}
		// as a proxy has it, and as the download-settings of XHTTP do
		var option struct {
			Node     RealityOptions  `proxy:"reality-opts,omitempty"`
			Download *RealityOptions `proxy:"download,omitempty"`
		}
		if err := decoder.Decode(map[string]any{"reality-opts": opts, "download": opts}, &option); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		for _, o := range []RealityOptions{option.Node, *option.Download} {
			config, err := o.Parse()
			if err != nil {
				t.Fatalf("%s: %v", name, err)
			}
			if config.SupportX25519MLKEM768 != c.want {
				t.Errorf("%s: X25519MLKEM768 offered: %v, want %v", name, config.SupportX25519MLKEM768, c.want)
			}
		}
	}
}
