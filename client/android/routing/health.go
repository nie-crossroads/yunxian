package main

import (
	"context"
	"time"
)

// Internal health checks bypass application routing and accounting. Only the
// existing WireGuard netstack can reach the configured tunnel probe here.
func (r *router) verifyTunnel(ctx context.Context) error {
	if r.exit == nil || !r.Probe.IsValid() {
		return errSocket
	}
	c, err := r.exit.DialContextTCPAddrPort(ctx, r.Probe)
	if err != nil {
		return err
	}
	c.Close()
	return ctx.Err()
}

func (r *router) rebind() error {
	if r.wg == nil {
		return errSocket
	}
	// Reopen just the protected UDP transport. The Android TUN, netstack,
	// keys, policy, application counters and active session stay in place.
	return r.wg.BindUpdate()
}

// One flight per session. Control calls are serialized, the dial runs off the
// Android worker. Always join the flight before tearing down its netstack.
type healthCheck struct {
	cancel context.CancelFunc
	done   chan int
}

func (h *healthCheck) stop() {
	if h.cancel != nil {
		h.cancel()
		<-h.done
		h.cancel, h.done = nil, nil
	}
}

func (h *healthCheck) start(parent context.Context, dial func(context.Context) error) {
	h.stop()
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	done := make(chan int, 1)
	h.cancel, h.done = cancel, done
	go func() {
		defer cancel()
		start := time.Now()
		err := dial(ctx)
		if err != nil || ctx.Err() != nil {
			done <- -1
			return
		}
		done <- max(1, int(time.Since(start).Milliseconds()))
	}()
}

// Negative means failed, zero pending, positive is verified latency in ms.
func (h *healthCheck) poll() int {
	if h.done == nil {
		return -1
	}
	select {
	case result := <-h.done:
		h.cancel, h.done = nil, nil
		return result
	default:
		return 0
	}
}
