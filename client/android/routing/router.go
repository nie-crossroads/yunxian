package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

type platform interface {
	protect(int) bool
	owner(string, netip.AddrPort, netip.AddrPort) int
}

type router struct {
	*policy
	platform
	cache    observations
	wg       *device.Device
	exit     *netstack.Net
	metersMu sync.Mutex
	meters   map[int]*byteCounter
	hits     [reasons]atomic.Int64
	verified atomic.Bool
}

var errSocket = errors.New("outbound socket unavailable")

type protectedBind struct {
	conn.Bind
	platform
}

func (b *protectedBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	fns, port, err := b.Bind.Open(port)
	if err != nil {
		return nil, 0, err
	}
	peek, ok := b.Bind.(conn.PeekLookAtSocketFd)
	if ok {
		f4, e4 := peek.PeekLookAtSocketFd4()
		f6, e6 := peek.PeekLookAtSocketFd6()
		if e4 == nil && e6 == nil && b.protect(f4) && b.protect(f6) {
			return fns, port, nil
		}
	}
	b.Bind.Close()
	return nil, 0, errSocket
}
func (r *router) startWG(secret []byte) error {
	if r.Mode == "direct" {
		return nil
	}
	remote, err := netip.ParseAddrPort(r.Endpoint)
	pub, decodeErr := base64.StdEncoding.DecodeString(r.PublicKey)
	if err != nil || decodeErr != nil || len(secret) != 32 || len(pub) != 32 || len(r.Routes) == 0 {
		return errPolicy
	}
	tun, exit, err := netstack.CreateNetTUN(r.Addresses, nil, r.MTU)
	if err != nil {
		return err
	}
	r.exit = exit
	r.wg = device.NewDevice(tun, &protectedBind{conn.NewDefaultBind(), r.platform}, device.NewLogger(device.LogLevelSilent, ""))
	// The official userspace configuration API accepts an in-memory reader.
	// Keep the private key out of JNI strings, files and diagnostics.
	buf := make([]byte, 0, 512+len(r.Routes)*64)
	buf = append(buf, "private_key="...)
	buf = hex.AppendEncode(buf, secret)
	buf = append(buf, "\nreplace_peers=true\npublic_key="...)
	buf = hex.AppendEncode(buf, pub)
	buf = append(buf, "\nendpoint="+remote.String()+"\npersistent_keepalive_interval="+strconv.Itoa(r.Keepalive)+"\n"...)
	for _, route := range r.Routes {
		buf = append(buf, "allowed_ip="+route.String()+"\n"...)
	}
	defer clear(buf)
	if err = r.wg.IpcSetOperation(bytes.NewReader(buf)); err != nil {
		return err
	}
	return r.wg.Up()
}

func (r *router) Close() {
	if r.wg != nil {
		r.wg.Close()
	}
	if r.countries != nil {
		r.countries.Close()
	}
}

// Keep completed short flows in their UID's cumulative totals until shutdown.
// Resolve the owner once per flow, including global/direct and empty policies.
const maxMeters = 2048

func (r *router) meter(uid int) *byteCounter {
	r.metersMu.Lock()
	defer r.metersMu.Unlock()
	if r.meters == nil {
		r.meters = make(map[int]*byteCounter)
	}
	if m := r.meters[uid]; m != nil {
		return m
	}
	if uid < 0 || len(r.meters) >= maxMeters-1 {
		uid = -1
	}
	if r.meters[uid] == nil {
		r.meters[uid] = &byteCounter{}
	}
	return r.meters[uid]
}

func (r *router) Dial(ctx context.Context, network string, src, dst netip.AddrPort) (*routedConn, error) {
	uid := r.owner(network, src, dst)
	dns := dst.Port() == 53 && slices.Contains(r.DNS, dst.Addr())
	d := r.route(uid, dst.Addr(), r.cache.lookup(dst.Addr()))
	// Verification must reach the actual WireGuard peer even for CN probes.
	checking := !r.verified.Load() && r.Mode != "direct" && dst == r.Probe && network == "tcp"
	if checking {
		d = global
	}
	var c net.Conn
	var err error
	if d.local() {
		dialer := net.Dialer{Control: func(_, _ string, rc syscall.RawConn) error {
			ok := false
			if e := rc.Control(func(fd uintptr) { ok = r.protect(int(fd)) }); e != nil {
				return e
			}
			if !ok {
				return errSocket
			}
			return nil
		}}
		c, err = dialer.DialContext(ctx, network, dst.String())
	} else {
		// No direct fallback is permitted for server decisions.
		if r.exit == nil {
			return nil, errSocket
		}
		c, err = r.exit.DialContext(ctx, network, dst.String())
	}
	if err != nil {
		return nil, err
	}
	if !checking {
		r.hits[d].Add(1)
	}
	if dns && r.Mode == "rule" {
		c = &dnsConn{Conn: c, r: r, tcp: network == "tcp"}
	}
	return &routedConn{c, r.meter(uid)}, nil
}

type wgStats struct{ handshake, received int64 }

func (s *wgStats) Write(b []byte) (int, error) {
	for line := range bytes.Lines(b) {
		k, v, ok := bytes.Cut(bytes.TrimSpace(line), []byte("="))
		if !ok {
			continue
		}
		switch string(k) {
		case "last_handshake_time_sec":
			s.handshake, _ = strconv.ParseInt(string(v), 10, 64)
		case "rx_bytes":
			s.received, _ = strconv.ParseInt(string(v), 10, 64)
		}
	}
	return len(b), nil
}
func (r *router) stats() []int64 {
	var info wgStats
	if r.wg != nil {
		if r.wg.IpcGetOperation(&info) != nil {
			return nil
		}
		if info.handshake > 0 && info.received > 0 {
			r.verified.Store(true)
		}
	}
	return r.counters(info)
}

// JNI format: totals, WireGuard fields, hit count, hits, then UID/rx/tx
// triples. Derive totals from the exact same reads as the app breakdown.
func (r *router) counters(info wgStats) []int64 {
	r.metersMu.Lock()
	defer r.metersMu.Unlock()
	out := make([]int64, 5, 5+int(reasons)+3*len(r.meters))
	out[2], out[3], out[4] = info.handshake*1000, info.received, int64(reasons)
	for i := range r.hits {
		out = append(out, r.hits[i].Load())
	}
	for uid, meter := range r.meters {
		rx, tx := meter.rx.Load(), meter.tx.Load()
		if rx == 0 && tx == 0 {
			continue
		}
		out[0] += rx
		out[1] += tx
		out = append(out, int64(uid), rx, tx)
	}
	return out
}
