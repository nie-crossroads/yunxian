package main

import (
	"bytes"
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

type testPlatform struct {
	uid       int
	src, dst  netip.AddrPort
	network   string
	reject    bool
	protected []int
}

func (p *testPlatform) protect(fd int) bool {
	p.protected = append(p.protected, fd)
	return !p.reject
}

func (p *testPlatform) owner(network string, src, dst netip.AddrPort) int {
	p.network, p.src, p.dst = network, src, dst
	return p.uid
}

// The exit stack loops local traffic back internally. No physical interface,
// Android VPN permissions, remote peer or real WireGuard identity is needed.
func virtualExit(t *testing.T, ip netip.Addr) *netstack.Net {
	t.Helper()
	tun, exit, err := netstack.CreateNetTUN([]netip.Addr{ip}, nil, 1280)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { tun.Close() })
	return exit
}

func exchangeUDP(t *testing.T, client net.Conn, server net.PacketConn, query, response []byte) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	client.SetDeadline(deadline)
	server.SetDeadline(deadline)
	if _, err := client.Write(query); err != nil {
		t.Fatal(err)
	}
	var b [2048]byte
	n, addr, err := server.ReadFrom(b[:])
	if err != nil || !bytes.Equal(query, b[:n]) {
		t.Fatalf("missing UDP request on selected exit: %v", err)
	}
	if _, err := server.WriteTo(response, addr); err != nil {
		t.Fatal(err)
	}
	n, err = client.Read(b[:])
	if err != nil || !bytes.Equal(response, b[:n]) {
		t.Fatalf("missing UDP response: %v", err)
	}
}

func TestRouterSelectsRealUDPExit(t *testing.T) {
	// Bind the same destination in two independent network stacks. A hit
	// counter alone cannot tell whether the selected exit received traffic.
	local, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	dst := local.LocalAddr().(*net.UDPAddr).AddrPort()
	src := netip.MustParseAddrPort("172.16.0.2:42312")
	exit := virtualExit(t, dst.Addr())
	server, err := exit.ListenUDPAddrPort(dst)
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	for _, tc := range []struct {
		name, mode   string
		uid          int
		byName, want decision
		local        bool
	}{
		{"uidDirect", "rule", 10, domainServer, appDirect, true},
		{"uidServer", "rule", 20, domainDirect, appServer, false},
		{"domainDirect", "rule", 30, domainDirect, domainDirect, true},
		{"domainServer", "rule", 30, domainServer, domainServer, false},
		{"unmatched", "rule", -1, fallback, fallback, false},
		{"conflict", "rule", 30, conflict, conflict, false},
		{"global", "global", 10, domainDirect, global, false},
		{"direct", "direct", 20, domainServer, direct, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			phone := &testPlatform{uid: tc.uid}
			r := testDNSRouter()
			r.platform, r.exit = phone, exit
			r.Mode, r.Lan = tc.mode, false
			r.Apps = map[int]string{10: "direct", 20: "server"}
			if tc.byName == domainDirect || tc.byName == conflict {
				r.observe(packDNS(t, testDNSResponse("local.test.", dst.Addr())))
			}
			if tc.byName == domainServer || tc.byName == conflict {
				r.observe(packDNS(t, testDNSResponse("remote.test.", dst.Addr())))
			}
			c, err := r.Dial(t.Context(), "udp", src, dst)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			if tc.mode == "rule" && (phone.network != "udp" || phone.src != src || phone.dst != dst) {
				t.Fatal("UID lookup used wrong socket tuple")
			}
			if tc.local {
				exchangeUDP(t, c, local, []byte(tc.name), []byte("direct"))
			} else {
				exchangeUDP(t, c, server, []byte(tc.name), []byte("via tunnel"))
			}
			if (len(phone.protected) == 1) != tc.local || len(phone.protected) > 1 {
				t.Error("unexpected socket protection")
			}
			stats := r.stats()
			for d := fallback; d < reasons; d++ {
				var want int64
				if d == tc.want {
					want = 1
				}
				if stats[5+d] != want {
					t.Fatalf("wrong hit count for decision %d", d)
				}
			}
		})
	}
}

func TestRouterObservesOnlyConfiguredDNS(t *testing.T) {
	ip := netip.MustParseAddr("198.51.100.53")
	exit := virtualExit(t, ip)
	answerIP := netip.MustParseAddr("192.0.2.11")
	response := testDNSResponse("local.test.", answerIP)
	query := response
	query.Response, query.Answers = false, nil
	for _, tc := range []struct {
		name, mode          string
		port                uint16
		configured, observe bool
	}{
		{"resolver", "rule", 53, true, true},
		{"otherAddress", "rule", 53, false, false},
		{"otherPort", "rule", 5353, true, false},
		{"global", "global", 53, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := testDNSRouter()
			r.exit = exit
			r.platform = &testPlatform{reject: true}
			r.Mode = tc.mode
			if tc.configured {
				r.DNS = []netip.Addr{ip}
			}
			dst := netip.AddrPortFrom(ip, tc.port)
			server, err := exit.ListenUDPAddrPort(dst)
			if err != nil {
				t.Fatal(err)
			}
			defer server.Close()
			client, err := r.Dial(t.Context(), "udp", netip.MustParseAddrPort("172.16.0.2:41234"), dst)
			if err != nil {
				t.Fatal(err)
			}
			defer client.Close()
			exchangeUDP(t, client, server, packDNS(t, query), packDNS(t, response))
			if (r.cache.lookup(answerIP) == domainDirect) != tc.observe {
				t.Fatal("wrong DNS observation scope")
			}
		})
	}
}

func TestRouterNoFallbackBetweenExits(t *testing.T) {
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	dst := listener.Addr().(*net.TCPAddr).AddrPort()
	src := netip.MustParseAddrPort("172.16.0.2:43111")
	p := &testPlatform{}
	r := &router{platform: p, policy: &policy{config: config{Mode: "rule", Probe: dst}}}
	r.cache.put(dst.Addr(), domainDirect, 60)
	// Even a direct domain must verify through the actual configured peer.
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	if _, err := r.Dial(ctx, "tcp", src, dst); !errors.Is(err, errSocket) || len(p.protected) != 0 {
		t.Fatal("probe bypassed the unavailable WireGuard exit")
	}
	r.verified.Store(true)
	c, err := r.Dial(ctx, "tcp", src, dst)
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	if len(p.protected) != 1 || r.hits[domainDirect].Load() != 1 {
		t.Fatal("normal direct connection was not protected")
	}
	r.Apps = map[int]string{p.uid: "server"}
	for _, network := range []string{"tcp", "udp"} {
		if _, err := r.Dial(ctx, network, src, dst); !errors.Is(err, errSocket) || len(p.protected) != 1 {
			t.Fatal("server path fell back to a direct socket")
		}
	}
	// Conversely, a failed protect() must block direct traffic even with an available exit.
	r.Mode = "direct"
	r.exit = virtualExit(t, dst.Addr())
	p.reject = true
	for _, network := range []string{"tcp", "udp"} {
		if _, err := r.Dial(ctx, network, src, dst); !errors.Is(err, errSocket) || r.hits[direct].Load() != 0 {
			t.Fatal("unprotected direct traffic escaped or switched exits")
		}
	}
}

type testBind struct {
	conn.Bind
	closed bool
}

func (b *testBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) { return nil, port, nil }
func (b *testBind) Close() error {
	b.closed = true
	return nil
}
func (b *testBind) PeekLookAtSocketFd4() (int, error) { return 40, nil }
func (b *testBind) PeekLookAtSocketFd6() (int, error) { return 60, nil }

func TestRouterProtectsWireGuardSockets(t *testing.T) {
	b, p := &testBind{}, &testPlatform{}
	bind := &protectedBind{Bind: b, platform: p}
	if _, port, err := bind.Open(12345); err != nil || port != 12345 || b.closed || len(p.protected) != 2 || p.protected[0] != 40 || p.protected[1] != 60 {
		t.Fatal("WireGuard sockets were not both protected")
	}
	p.reject = true
	if _, _, err := bind.Open(12345); !errors.Is(err, errSocket) || !b.closed {
		t.Fatal("unprotected socket remained open")
	}
}

func TestMeterSnapshotKeepsShortFlowsAndBoundsOwners(t *testing.T) {
	r := &router{}
	for _, uid := range []int{3401, 3402, 3401, -1} {
		m := r.meter(uid)
		m.tx.Add(1)
		m.rx.Add(10)
	}
	check := func() {
		s := r.stats()
		if s[0] != 40 || s[1] != 4 || s[4] != int64(reasons) {
			t.Fatalf("bad totals: %v", s)
		}
		rows := map[int64][2]int64{}
		for i := 5 + int(s[4]); i < len(s); i += 3 {
			rows[s[i]] = [2]int64{s[i+1], s[i+2]}
		}
		if len(rows) != 3 || rows[3401] != [2]int64{20, 2} || rows[3402] != [2]int64{10, 1} || rows[-1] != [2]int64{10, 1} {
			t.Fatalf("bad breakdown: %v", rows)
		}
	}
	check()
	check()
	for uid := 0; uid < maxMeters*2; uid++ {
		r.meter(uid)
	}
	if len(r.meters) > maxMeters || r.meter(99999) != r.meter(-1) {
		t.Fatal("too many owners or missing shared overflow bucket")
	}
	check()
}

func TestNoAppRulesStillResolveOwner(t *testing.T) {
	local, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	dst := local.LocalAddr().(*net.UDPAddr).AddrPort()
	r := &router{platform: &testPlatform{uid: 4321}, policy: &policy{config: config{Mode: "direct"}}}
	c, err := r.Dial(t.Context(), "udp", netip.MustParseAddrPort("172.16.0.2:1234"), dst)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if c.meter != r.meter(4321) {
		t.Fatal("missing owner without app rules")
	}
}
