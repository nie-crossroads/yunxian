package main

import (
	"encoding/binary"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// Only the routing decision is retained. A shared address with incompatible
// policies cannot safely bypass the server based on a previous DNS response.
type binding struct {
	action  decision
	expires time.Time
}
type observations struct {
	sync.Mutex
	byIP map[netip.Addr]binding
}

func (o *observations) lookup(ip netip.Addr) decision {
	o.Lock()
	defer o.Unlock()
	if b, ok := o.byIP[ip]; ok && time.Now().Before(b.expires) {
		return b.action
	}
	return fallback
}
func (o *observations) put(ip netip.Addr, d decision, ttl uint32) {
	now := time.Now()
	expires := now.Add(time.Second * time.Duration(min(600, max(1, ttl))))
	o.Lock()
	defer o.Unlock()
	if o.byIP == nil {
		o.byIP = make(map[netip.Addr]binding)
	}
	if old, ok := o.byIP[ip]; ok && now.Before(old.expires) && d != old.action {
		d = conflict
		if expires.Before(old.expires) {
			expires = old.expires
		}
	}
	if len(o.byIP) >= 8192 {
		for k, v := range o.byIP {
			if !now.Before(v.expires) {
				delete(o.byIP, k)
			}
		}
		if len(o.byIP) >= 8192 {
			for k := range o.byIP {
				delete(o.byIP, k)
				break
			}
		}
	}
	o.byIP[ip] = binding{d, expires}
}
func (r *router) observe(packet []byte) {
	var m dnsmessage.Message
	if m.Unpack(packet) != nil || !m.Response || m.Truncated || m.RCode != dnsmessage.RCodeSuccess || len(m.Questions) != 1 {
		return
	}
	q := m.Questions[0]
	if q.Class != dnsmessage.ClassINET || (q.Type != dnsmessage.TypeA && q.Type != dnsmessage.TypeAAAA) {
		return
	}
	host := strings.ToLower(q.Name.String())
	d := r.site(host)
	if r.Lan && (strings.HasSuffix(host, ".local.") || strings.HasSuffix(host, ".lan.") || strings.HasSuffix(host, ".home.arpa.")) {
		d = lanDirect
	}
	// Only use the queried name and its CNAME chain. Ignore unrelated answer records.
	names := map[string]uint32{host: 600}
	for _, ans := range m.Answers {
		maxAge, known := names[strings.ToLower(ans.Header.Name.String())]
		if ans.Header.Class != dnsmessage.ClassINET || !known {
			continue
		}
		ttl := min(maxAge, ans.Header.TTL)
		switch v := ans.Body.(type) {
		case *dnsmessage.CNAMEResource:
			names[strings.ToLower(v.CNAME.String())] = ttl
		case *dnsmessage.AResource:
			if q.Type == dnsmessage.TypeA {
				r.cache.put(netip.AddrFrom4(v.A), d, ttl)
			}
		case *dnsmessage.AAAAResource:
			if q.Type == dnsmessage.TypeAAAA {
				r.cache.put(netip.AddrFrom16(v.AAAA), d, ttl)
			}
		}
	}
}

type dnsConn struct {
	net.Conn
	r      *router
	tcp    bool
	buffer []byte
}

func (c *dnsConn) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	if n > 0 && !c.tcp {
		c.r.observe(b[:n])
	}
	if n > 0 && c.tcp {
		c.buffer = append(c.buffer, b[:n]...)
		for len(c.buffer) >= 2 {
			end := int(binary.BigEndian.Uint16(c.buffer)) + 2
			if len(c.buffer) < end {
				break
			}
			c.r.observe(c.buffer[2:end])
			c.buffer = c.buffer[end:]
		}
	}
	return n, err
}
func (c *dnsConn) CloseWrite() error {
	if half, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return half.CloseWrite()
	}
	return c.Close()
}
