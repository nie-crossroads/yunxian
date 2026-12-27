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
	rx, tx   atomic.Int64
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

func (r *router) Count(rx, tx int) { r.rx.Add(int64(rx)); r.tx.Add(int64(tx)) }

func (r *router) Dial(ctx context.Context, network string, src, dst netip.AddrPort) (net.Conn, error) {
	uid := -1
	if len(r.Apps) > 0 {
		uid = r.owner(network, src, dst)
	}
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
		return &dnsConn{Conn: c, r: r, tcp: network == "tcp"}, nil
	}
	return c, nil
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
	out := []int64{r.rx.Load(), r.tx.Load(), info.handshake * 1000, info.received}
	for i := range r.hits {
		out = append(out, r.hits[i].Load())
	}
	return out
}
