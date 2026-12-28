package config

import "testing"

// SRC-IP-CIDR разрешён в dns.fake-ip-filter, остальное по-прежнему нет.
func TestFakeIPSrcRuleIsAllowed(t *testing.T) {
	rules, err := parseFakeIPRules([]string{"SRC-IP-CIDR,192.168.88.0/24,real-ip", "DOMAIN-SUFFIX,lan,real-ip", "MATCH,fake-ip"}, nil)
	if err != nil || len(rules) != 3 {
		t.Fatalf("%d rules, %v", len(rules), err)
	}
	for _, rule := range []string{"IP-CIDR,192.168.88.0/24,real-ip", "DST-PORT,53,real-ip"} {
		if _, err := parseFakeIPRules([]string{rule}, nil); err == nil {
			t.Errorf("%s is allowed", rule)
		}
	}
}
