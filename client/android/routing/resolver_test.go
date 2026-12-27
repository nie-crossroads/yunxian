package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

func testDNSResponse(host string, ip netip.Addr) dnsmessage.Message {
	name := dnsmessage.MustNewName(host)
	q := dnsmessage.Question{Name: name, Class: dnsmessage.ClassINET}
	ans := dnsmessage.Resource{Header: dnsmessage.ResourceHeader{Name: name, Class: q.Class, TTL: 120}}
	if ip.Is4() {
		q.Type = dnsmessage.TypeA
		ans.Body = &dnsmessage.AResource{A: ip.As4()}
	} else {
		q.Type = dnsmessage.TypeAAAA
		ans.Body = &dnsmessage.AAAAResource{AAAA: ip.As16()}
	}
	return dnsmessage.Message{
		Header:    dnsmessage.Header{ID: 42, Response: true},
		Questions: []dnsmessage.Question{q},
		Answers:   []dnsmessage.Resource{ans},
	}
}

func packDNS(t *testing.T, m dnsmessage.Message) []byte {
	t.Helper()
	data, err := m.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func testDNSRouter() *router {
	return &router{policy: &policy{
		config: config{Mode: "rule", Lan: true},
		custom: map[string]decision{"local.test": domainDirect, "remote.test": domainServer},
	}}
}

func TestDNSConnFraming(t *testing.T) {
	v4 := netip.MustParseAddr("192.0.2.5")
	v6 := netip.MustParseAddr("2001:db8::5")
	for _, network := range []string{"tcp", "udp"} {
		t.Run(network, func(t *testing.T) {
			r := testDNSRouter()
			client, peer := net.Pipe()
			defer client.Close()
			defer peer.Close()
			client.SetDeadline(time.Now().Add(2 * time.Second))
			c := &dnsConn{Conn: client, tcp: network == "tcp", r: r}
			frame := func(packet []byte) []byte {
				if !c.tcp {
					return packet
				}
				return append(binary.BigEndian.AppendUint16(nil, uint16(len(packet))), packet...)
			}
			first := frame(packDNS(t, testDNSResponse("WWW.Local.TeSt.", v4)))
			second := frame(packDNS(t, testDNSResponse("remote.test.", v6)))
			chunks := [][]byte{first, second}
			if c.tcp {
				// Split the length field and payload, then coalesce two frames.
				chunks = [][]byte{first[:1], first[1:12], append(first[12:], second...)}
			}
			go func() {
				for _, chunk := range chunks {
					if _, err := peer.Write(chunk); err != nil {
						return
					}
				}
			}()
			for j, chunk := range chunks {
				got := make([]byte, len(chunk))
				if _, err := io.ReadFull(c, got); err != nil || !bytes.Equal(got, chunk) {
					t.Fatalf("DNS bytes changed: %v", err)
				}
				if c.tcp && j < len(chunks)-1 && len(r.cache.byIP) != 0 {
					t.Fatal("partial TCP frame created an observation")
				}
			}
			if r.cache.lookup(v4) != domainDirect || r.cache.lookup(v6) != domainServer {
				t.Fatal("missing or incorrect A/AAAA decision")
			}
		})
	}
}

func TestDNSRejectsInvalidResponses(t *testing.T) {
	v4 := netip.MustParseAddr("192.0.2.8")
	v6 := netip.MustParseAddr("2001:db8::8")
	t.Run("incompleteWireData", func(t *testing.T) {
		r := testDNSRouter()
		packet := packDNS(t, testDNSResponse("local.test.", v4))
		for n := range len(packet) {
			r.observe(packet[:n])
		}
		if len(r.cache.byIP) != 0 {
			t.Fatal("partial DNS message affected routing")
		}
	})
	for _, tc := range []struct {
		name   string
		mutate func(*dnsmessage.Message)
	}{
		{"query", func(m *dnsmessage.Message) { m.Response = false }},
		{"truncated", func(m *dnsmessage.Message) { m.Truncated = true }},
		{"nxdomain", func(m *dnsmessage.Message) { m.RCode = dnsmessage.RCodeNameError }},
		{"missingQuestion", func(m *dnsmessage.Message) { m.Questions = nil }},
		{"extraQuestion", func(m *dnsmessage.Message) { m.Questions = append(m.Questions, m.Questions[0]) }},
		{"questionClass", func(m *dnsmessage.Message) { m.Questions[0].Class = dnsmessage.ClassCHAOS }},
		{"answerClass", func(m *dnsmessage.Message) { m.Answers[0].Header.Class = dnsmessage.ClassCHAOS }},
		{"unrelatedAnswer", func(m *dnsmessage.Message) { m.Answers[0].Header.Name = dnsmessage.MustNewName("other.test.") }},
		{"additionalOnly", func(m *dnsmessage.Message) { m.Additionals, m.Answers = m.Answers, nil }},
		{"otherQuestionType", func(m *dnsmessage.Message) { m.Questions[0].Type = dnsmessage.TypeMX }},
		{"unexpectedA", func(m *dnsmessage.Message) { m.Questions[0].Type = dnsmessage.TypeAAAA }},
		{"unexpectedAAAA", func(m *dnsmessage.Message) { m.Answers[0].Body = &dnsmessage.AAAAResource{AAAA: v6.As16()} }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := testDNSRouter()
			m := testDNSResponse("local.test.", v4)
			tc.mutate(&m)
			r.observe(packDNS(t, m))
			if len(r.cache.byIP) != 0 {
				t.Fatal("invalid DNS response affected routing")
			}
		})
	}
}

func TestDNSCNAMEAndTTL(t *testing.T) {
	ip := netip.MustParseAddr("192.0.2.6")
	alias := func(from, to string, ttl uint32) dnsmessage.Resource {
		return dnsmessage.Resource{
			Header: dnsmessage.ResourceHeader{Name: dnsmessage.MustNewName(from), Class: dnsmessage.ClassINET, TTL: ttl},
			Body:   &dnsmessage.CNAMEResource{CNAME: dnsmessage.MustNewName(to)},
		}
	}
	for _, tc := range []struct{ first, second, last, want uint32 }{
		{7, 30, 120, 7}, {90, 5, 60, 5}, {45, 70, 10, 10}, {900, 1000, 3600, 600},
	} {
		r := testDNSRouter()
		m := testDNSResponse("local.test.", ip)
		a := m.Answers[0]
		a.Header.Name, a.Header.TTL = dnsmessage.MustNewName("edge.test."), tc.last
		m.Answers = []dnsmessage.Resource{
			alias("LOCAL.test.", "middle.test.", tc.first),
			alias("MIDDLE.test.", "EDGE.test.", tc.second), a,
		}
		before := time.Now()
		r.observe(packDNS(t, m))
		d := time.Duration(tc.want) * time.Second
		b := r.cache.byIP[ip]
		if b.action != domainDirect || b.expires.Before(before.Add(d)) || b.expires.After(time.Now().Add(d)) {
			t.Errorf("expected original name decision with TTL %ds", tc.want)
		}
		r.cache.byIP[ip] = binding{action: domainDirect, expires: before}
		if r.cache.lookup(ip) != fallback {
			t.Fatal("expired decision still used")
		}
	}
}

func TestDNSSharedAddressConflict(t *testing.T) {
	// A fallback decision alone can take the regional direct route. It
	// cannot erase an explicit server decision on a shared CN address.
	p := loadTestPolicy(t)
	defer p.countries.Close()
	ip := netip.MustParseAddr("223.5.5.5")
	for _, names := range [][2]string{
		{"example.org.", "other.example.org."},
		{"other.example.org.", "example.org."},
		{"other.example.org.", "unmatched.invalid."},
		{"unmatched.invalid.", "other.example.org."},
	} {
		r := &router{policy: p}
		r.observe(packDNS(t, testDNSResponse(names[0], ip)))
		expires := r.cache.byIP[ip].expires
		update := testDNSResponse(names[1], ip)
		update.Answers[0].Header.TTL = 5
		r.observe(packDNS(t, update))
		if d := r.route(-1, ip, r.cache.lookup(ip)); d != conflict || d.local() {
			t.Errorf("shared address %v chose %v", names, d)
		}
		r.cache.put(ip, domainDirect, 10)
		if r.cache.lookup(ip) != conflict || r.cache.byIP[ip].expires.Before(expires) {
			t.Error("new short TTL overrode a live conflicting decision")
		}
		r.cache.byIP[ip] = binding{action: conflict, expires: time.Now().Add(-time.Second)}
		r.cache.put(ip, domainDirect, 20)
		if r.cache.lookup(ip) != domainDirect {
			t.Error("expired conflict blocked a fresh decision")
		}
	}
}
