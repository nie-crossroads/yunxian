package main

import (
	"net/netip"
	"os"
	"testing"
)

func loadTestPolicy(t *testing.T) *policy {
	t.Helper()
	read := func(name string) []byte {
		b, err := os.ReadFile("../../assets/core/" + name)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	p, err := loadPolicy(config{Mode: "rule", Lan: true, Apps: map[int]string{1: "direct", 2: "server"}, Domains: []domainRule{{"example.org", "direct"}, {"other.example.org", "server"}, {"baidu.com", "server"}}}, read("geodata/geosite.dat"), read("country.mmdb"))
	if err != nil {
		t.Fatal(err)
	}
	return p
}
func TestRulePriority(t *testing.T) {
	p := loadTestPolicy(t)
	for _, c := range []struct {
		uid      int
		ip, name string
		want     decision
	}{
		{2, "192.168.0.3", "", lanDirect}, {1, "8.8.8.8", "other.example.org", appDirect},
		{2, "8.8.8.8", "example.org", appServer}, {3, "8.8.8.8", "www.example.org", domainDirect},
		{3, "8.8.8.8", "x.other.example.org", domainServer}, {3, "8.8.8.8", "www.baidu.com", domainServer},
		{3, "8.8.8.8", "www.qq.com", cnSite}, {3, "223.5.5.5", "", cnIP}, {3, "8.8.8.8", "notexample.org", fallback},
	} {
		if got := p.route(c.uid, netip.MustParseAddr(c.ip), p.site(c.name)); got != c.want {
			t.Errorf("%v got %v", c, got)
		}
	}
	p.Lan = false
	p.Mode = "global"
	if p.route(1, netip.MustParseAddr("10.0.0.2"), domainDirect) != global {
		t.Fatal("global")
	}
	p.Mode = "direct"
	if p.route(2, netip.MustParseAddr("8.8.8.8"), domainServer) != direct {
		t.Fatal("direct")
	}
}
func TestGeoRequired(t *testing.T) {
	if _, err := loadPolicy(config{Mode: "rule"}, nil, nil); err == nil {
		t.Fatal("empty data accepted")
	}
}
