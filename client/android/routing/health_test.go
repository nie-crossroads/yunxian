package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"testing"
	"time"
)

func TestHealthUsesTunnelEvenWithDirectPolicy(t *testing.T) {
	dst := netip.MustParseAddrPort("198.51.100.2:8080")
	r := &router{policy: &policy{config: config{Mode: "rule", Probe: dst}}}
	r.cache.put(dst.Addr(), domainDirect, 60)
	if !errors.Is(r.verifyTunnel(t.Context()), errSocket) || !errors.Is(r.rebind(), errSocket) {
		t.Fatal("cannot verify or rebind without a tunnel")
	}
	r.exit = virtualExit(t, dst.Addr())
	l, err := r.exit.ListenTCP(net.TCPAddrFromAddrPort(dst))
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	before := r.stats()
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	if err := r.verifyTunnel(ctx); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(before, r.stats()) {
		t.Fatal("health check counted as user traffic")
	}
}

func TestProbeReplacementJoinsCancelledDial(t *testing.T) {
	var check healthCheck
	defer check.stop()
	started, stopped := make(chan struct{}), make(chan struct{})
	check.start(t.Context(), func(ctx context.Context) error {
		close(started)
		<-ctx.Done()
		close(stopped)
		return nil // deliberately late success
	})
	<-started
	if check.poll() != 0 {
		t.Fatal("expected pending")
	}
	check.start(t.Context(), func(ctx context.Context) error { return errSocket })
	select {
	case <-stopped:
	default:
		t.Fatal("stale dial still running")
	}
	wait := func() int {
		deadline := time.Now().Add(time.Second)
		for time.Now().Before(deadline) {
			if result := check.poll(); result != 0 {
				return result
			}
			time.Sleep(time.Millisecond)
		}
		t.Fatal("check did not finish")
		return 0
	}
	if wait() != -1 {
		t.Fatal("stale success reached the new check")
	}
	check.start(t.Context(), func(ctx context.Context) error { return nil })
	if wait() < 1 || check.poll() != -1 {
		t.Fatal("result was not consumed exactly once")
	}
}
