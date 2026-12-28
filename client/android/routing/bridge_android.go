package main

/*
#include <stdint.h>
int protectSocket(uintptr_t handle, int fd);
int ownerUid(uintptr_t handle,int protocol,void *local,int localSize,int localPort,void *remote,int remoteSize,int remotePort);
*/
import "C"

import (
	"encoding/json"
	"net/netip"
	"os"
	"sync"
	"unsafe"

	"golang.org/x/sys/unix"
)

type android C.uintptr_t

func (a android) protect(fd int) bool { return C.protectSocket(C.uintptr_t(a), C.int(fd)) != 0 }
func (a android) owner(network string, src, dst netip.AddrPort) int {
	proto := unix.IPPROTO_TCP
	if network == "udp" {
		proto = unix.IPPROTO_UDP
	}
	l, r := src.Addr().AsSlice(), dst.Addr().AsSlice()
	return int(C.ownerUid(C.uintptr_t(a), C.int(proto), unsafe.Pointer(&l[0]), C.int(len(l)), C.int(src.Port()), unsafe.Pointer(&r[0]), C.int(len(r)), C.int(dst.Port())))
}

var session struct {
	sync.Mutex
	in     *ingress
	router *router
	check  healthCheck
}

//export yxStart
func yxStart(handle C.uintptr_t, fd C.int, options unsafe.Pointer, n C.int, key unsafe.Pointer, k C.int, geo unsafe.Pointer, g C.int, db unsafe.Pointer, m C.int) C.int {
	session.Lock()
	defer session.Unlock()
	if session.router != nil {
		return 1
	}
	var c config
	if err := json.Unmarshal(C.GoBytes(options, n), &c); err != nil {
		return 2
	}
	p, err := loadPolicy(c, C.GoBytes(geo, g), C.GoBytes(db, m))
	if err != nil {
		return 3
	}
	r := &router{policy: p, platform: android(handle)}
	secret := C.GoBytes(key, k)
	defer clear(secret)
	if err = r.startWG(secret); err != nil {
		r.Close()
		return 4
	}
	// Duplicate a nonblocking fd so os.File can interrupt reads during stop.
	dup, err := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		r.Close()
		return 5
	}
	if unix.SetNonblock(dup, true) != nil {
		unix.Close(dup)
		r.Close()
		return 5
	}
	f := os.NewFile(uintptr(dup), "vpn")
	in, err := newIngress(f, c.MTU, r)
	if err != nil {
		f.Close()
		r.Close()
		return 6
	}
	session.router, session.in = r, in
	return 0
}

//export yxStop
func yxStop(out *C.int64_t, capacity C.int) C.int {
	session.Lock()
	defer session.Unlock()
	var n C.int
	if session.router != nil {
		session.check.stop()
		session.in.Close()
		n = copyStats(out, capacity, session.router.counters(wgStats{}))
		session.router.Close()
		session.router = nil
		session.in = nil
	}
	return n
}

//export yxHealth
func yxHealth(command C.int) C.int {
	session.Lock()
	defer session.Unlock()
	r := session.router
	if r == nil || session.in.ctx.Err() != nil {
		return -1
	}
	switch command {
	case 0:
		return C.int(session.check.poll())
	case 1, 2:
		session.check.stop()
		if command == 2 && r.rebind() != nil {
			return -1
		}
		session.check.start(session.in.ctx, r.verifyTunnel)
	case 3:
		session.check.stop()
	default:
		return -1
	}
	return 0
}

//export yxStats
func yxStats(out *C.int64_t, capacity C.int) C.int {
	session.Lock()
	defer session.Unlock()
	if session.router == nil || session.in.ctx.Err() != nil {
		return 0
	}
	return copyStats(out, capacity, session.router.stats())
}

func copyStats(out *C.int64_t, capacity C.int, stats []int64) C.int {
	if len(stats) > int(capacity) {
		return 0
	}
	copy(unsafe.Slice((*int64)(unsafe.Pointer(out)), len(stats)), stats)
	return C.int(len(stats))
}
func main() {}
