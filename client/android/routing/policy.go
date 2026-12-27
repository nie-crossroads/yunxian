package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"regexp"
	"strings"

	maxmind "github.com/oschwald/maxminddb-golang"
)

type domainRule struct{ Domain, Action string }
type config struct {
	Mode                string
	Lan                 bool
	Apps                map[int]string
	Domains             []domainRule
	Endpoint, PublicKey string
	Addresses           []netip.Addr
	Routes              []netip.Prefix
	DNS                 []netip.Addr
	MTU, Keepalive      int
	Probe               netip.AddrPort
}

type decision int

const (
	fallback decision = iota
	lanDirect
	appDirect
	appServer
	domainDirect
	domainServer
	cnSite
	cnIP
	global
	direct
	conflict
	reasons
)

func (d decision) local() bool {
	switch d {
	case lanDirect, appDirect, domainDirect, cnSite, cnIP, direct:
		return true
	}
	return false
}

type policy struct {
	config
	sites, exact map[string]bool
	keywords     []string
	expressions  []*regexp.Regexp
	custom       map[string]decision
	countries    *maxmind.Reader
}

var errPolicy = errors.New("invalid routing policy or regional data")

func loadPolicy(c config, sites, countries []byte) (*policy, error) {
	p := &policy{config: c}
	if c.Mode == "direct" || c.Mode == "global" {
		return p, nil
	}
	if c.Mode != "rule" {
		return nil, errPolicy
	}
	p.custom = make(map[string]decision)
	for _, r := range c.Domains {
		if r.Domain == "" || p.custom[r.Domain] != fallback {
			return nil, errPolicy
		}
		switch r.Action {
		case "server":
			p.custom[r.Domain] = domainServer
		case "direct":
			p.custom[r.Domain] = domainDirect
		default:
			return nil, errPolicy
		}
	}
	p.sites = make(map[string]bool)
	p.exact = make(map[string]bool)
	if err := p.loadSites(sites); err != nil {
		return nil, err
	}
	db, err := maxmind.FromBytes(countries)
	if err != nil {
		return nil, errPolicy
	}
	p.countries = db
	return p, nil
}

// GeoSiteList, GeoSite and Domain use only string/message and unsigned fields.
// Decode the pinned asset once, keeping only the CN category in memory.
func fields(b []byte, visit func(uint64, []byte, uint64) error) error {
	for len(b) > 0 {
		key, n := binary.Uvarint(b)
		if n <= 0 || key < 8 {
			return errPolicy
		}
		b = b[n:]
		v, n := binary.Uvarint(b)
		if n <= 0 {
			return errPolicy
		}
		b = b[n:]
		var payload []byte
		switch key & 7 {
		case 2:
			if v > uint64(len(b)) {
				return errPolicy
			}
			payload, b = b[:v], b[v:]
		case 0:
		default:
			return errPolicy
		}
		if err := visit(key>>3, payload, v); err != nil {
			return err
		}
	}
	return nil
}

func (p *policy) loadSites(b []byte) error {
	err := fields(b, func(num uint64, group []byte, _ uint64) error {
		if num != 1 {
			return nil
		}
		cn := false
		return fields(group, func(field uint64, v []byte, _ uint64) error {
			if field == 1 {
				cn = bytes.EqualFold(v, []byte("cn"))
			}
			if !cn || field != 2 {
				return nil
			}
			var kind uint64
			var name string
			if err := fields(v, func(k uint64, str []byte, n uint64) error {
				if k == 1 {
					kind = n
				}
				if k == 2 {
					name = string(str)
				}
				return nil
			}); err != nil {
				return err
			}
			if name == "" {
				return errPolicy
			}
			switch kind {
			case 0:
				p.keywords = append(p.keywords, strings.ToLower(name))
			case 1:
				r, err := regexp.Compile(name)
				if err != nil {
					return errPolicy
				}
				p.expressions = append(p.expressions, r)
			case 2:
				p.sites[strings.ToLower(name)] = true
			case 3:
				p.exact[strings.ToLower(name)] = true
			default:
				return errPolicy
			}
			return nil
		})
	})
	if err != nil || len(p.sites) == 0 {
		return errPolicy
	}
	return nil
}

func (p *policy) site(name string) decision {
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	cn := p.exact[name]
	for suffix := name; suffix != ""; {
		if d, ok := p.custom[suffix]; ok {
			return d
		}
		if p.sites[suffix] {
			cn = true
		}
		_, suffix, _ = strings.Cut(suffix, ".")
	}
	if cn {
		return cnSite
	}
	for _, k := range p.keywords {
		if strings.Contains(name, k) {
			return cnSite
		}
	}
	for _, r := range p.expressions {
		if r.MatchString(name) {
			return cnSite
		}
	}
	return fallback
}

var shared = netip.MustParsePrefix("100.64.0.0/10")

func (p *policy) route(uid int, ip netip.Addr, byName decision) decision {
	if p.Mode == "direct" {
		return direct
	}
	if p.Lan && (ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLoopback() || shared.Contains(ip) || byName == lanDirect) {
		return lanDirect
	}
	if p.Mode == "global" {
		return global
	}
	switch p.Apps[uid] {
	case "direct":
		return appDirect
	case "server":
		return appServer
	}
	if byName != fallback {
		return byName
	}
	var record struct {
		Country struct {
			ISO string `maxminddb:"iso_code"`
		} `maxminddb:"country"`
	}
	if p.countries != nil && p.countries.Lookup(net.IP(ip.AsSlice()), &record) == nil && record.Country.ISO == "CN" {
		return cnIP
	}
	return fallback
}
