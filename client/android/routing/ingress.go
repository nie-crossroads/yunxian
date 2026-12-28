package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

// Dial receives the original Android socket tuple. Its context covers setup
// only. Independent flows can dial concurrently.
type flowRouter interface {
	Dial(ctx context.Context, network string, src, dst netip.AddrPort) (*routedConn, error)
}

type byteCounter struct {
	rx, tx atomic.Int64
}

type routedConn struct {
	net.Conn
	meter *byteCounter
}

type ingress struct {
	tun    io.ReadWriteCloser
	router flowRouter
	stack  *stack.Stack
	link   *channel.Endpoint
	ctx    context.Context
	cancel context.CancelFunc

	once    sync.Once
	pumps   sync.WaitGroup
	mu      sync.Mutex
	active  int
	drained chan struct{}
}

// On success ingress owns tun. Android supplies a nonblocking, pollable
// os.File so closing the descriptor interrupts the outstanding Read or Write.
func newIngress(tun io.ReadWriteCloser, mtu int, router flowRouter) (*ingress, error) {
	if tun == nil || router == nil || mtu < 576 || mtu > 65535 {
		return nil, errors.New("invalid TUN parameters")
	}
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	link := channel.New(512, uint32(mtu), "")
	// The in-memory NIC terminates connections for arbitrary destinations
	// and sends the replies back to Android using their original addresses.
	const nic = 1
	sack := tcpip.TCPSACKEnabled(true)
	for _, err := range []tcpip.Error{
		s.CreateNIC(nic, link),
		s.SetPromiscuousMode(nic, true),
		s.SetSpoofing(nic, true),
		s.SetTransportProtocolOption(tcp.ProtocolNumber, &sack),
	} {
		if err != nil {
			s.Destroy()
			link.Close()
			return nil, errors.New(err.String())
		}
	}
	s.AddRoute(tcpip.Route{Destination: header.IPv4EmptySubnet, NIC: nic})
	s.AddRoute(tcpip.Route{Destination: header.IPv6EmptySubnet, NIC: nic})
	ctx, cancel := context.WithCancel(context.Background())
	i := &ingress{tun: tun, router: router, stack: s, link: link, ctx: ctx, cancel: cancel, drained: make(chan struct{})}
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, tcp.NewForwarder(s, 0, 128, i.acceptTCP).HandlePacket)
	s.SetTransportProtocolHandler(udp.ProtocolNumber, udp.NewForwarder(s, i.acceptUDP).HandlePacket)
	i.pumps.Add(2)
	go i.pump(i.readTUN)
	go i.pump(i.writeTUN)
	return i, nil
}

func (i *ingress) pump(run func()) {
	defer i.Close()
	defer i.pumps.Done()
	run()
}

func (i *ingress) readTUN() {
	buf := make([]byte, 65535)
	for {
		n, err := i.tun.Read(buf)
		if err != nil || n == 0 {
			return
		}
		var proto tcpip.NetworkProtocolNumber
		switch buf[0] >> 4 {
		case 4:
			proto = ipv4.ProtocolNumber
		case 6:
			proto = ipv6.ProtocolNumber
		default:
			continue
		}
		pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(buf[:n])})
		i.link.InjectInbound(proto, pkt)
		pkt.DecRef()
	}
}

func (i *ingress) writeTUN() {
	for {
		pkt := i.link.ReadContext(i.ctx)
		if pkt == nil {
			return
		}
		view := pkt.ToView()
		pkt.DecRef()
		size := view.Size()
		n, err := i.tun.Write(view.AsSlice())
		view.Release()
		if err != nil || n != size {
			return
		}
	}
}

// TCP invokes its callback asynchronously, even after the last InjectInbound.
// Serialize admission with cancellation and bound buffers held by idle flows.
func (i *ingress) admit() bool {
	i.mu.Lock()
	defer i.mu.Unlock()
	if i.ctx.Err() != nil || i.active >= 512 {
		return false
	}
	i.active++
	return true
}

func (i *ingress) release() {
	i.mu.Lock()
	defer i.mu.Unlock()
	i.active--
	if i.active == 0 && i.ctx.Err() != nil {
		close(i.drained)
	}
}

func (i *ingress) Close() {
	i.once.Do(func() {
		i.mu.Lock()
		i.cancel()
		if i.active == 0 {
			close(i.drained)
		}
		i.mu.Unlock()
		i.tun.Close()
		i.pumps.Wait()
		// A TCP CreateEndpoint can be registering or waiting for the last
		// ACK during shutdown. It has no context, so abort outstanding
		// endpoints until all admitted callbacks have returned.
		tick := time.NewTicker(10 * time.Millisecond)
		defer tick.Stop()
		for {
			select {
			case <-i.drained:
				i.stack.Destroy()
				i.link.Close()
				return
			case <-tick.C:
				for _, ep := range i.stack.RegisteredEndpoints() {
					ep.Abort()
				}
			}
		}
	})
}

func (i *ingress) dial(network string, id stack.TransportEndpointID) (*routedConn, error) {
	// gVisor sees the application's socket as the remote endpoint.
	src, _ := netip.AddrFromSlice(id.RemoteAddress.AsSlice())
	dst, _ := netip.AddrFromSlice(id.LocalAddress.AsSlice())
	ctx, cancel := context.WithTimeout(i.ctx, 15*time.Second)
	defer cancel()
	return i.router.Dial(ctx, network, netip.AddrPortFrom(src, id.RemotePort), netip.AddrPortFrom(dst, id.LocalPort))
}

func (i *ingress) acceptTCP(req *tcp.ForwarderRequest) {
	if !i.admit() {
		req.Complete(i.ctx.Err() == nil)
		return
	}
	defer i.release()
	id := req.ID()
	// Defer SYN-ACK until the route succeeds. A rejected destination must
	// not pass a TCP reachability check just because our proxy is running.
	remote, err := i.dial("tcp", id)
	if err != nil {
		req.Complete(true)
		return
	}
	var queue waiter.Queue
	ep, terr := req.CreateEndpoint(&queue)
	req.Complete(terr != nil)
	if terr != nil {
		remote.Close()
		return
	}
	i.relay(gonet.NewTCPConn(&queue, ep), remote, false, flowIdle(false, id.LocalPort))
}

func (i *ingress) acceptUDP(req *udp.ForwarderRequest) {
	if !i.admit() {
		return
	}
	// Register synchronously. Further datagrams on this tuple must queue
	// on the same connected endpoint while the outbound dial is pending.
	var queue waiter.Queue
	ep, err := req.CreateEndpoint(&queue)
	if err != nil {
		i.release()
		return
	}
	id := req.ID()
	go func() {
		defer i.release()
		remote, err := i.dial("udp", id)
		if err != nil {
			ep.Close()
			return
		}
		i.relay(gonet.NewUDPConn(&queue, ep), remote, true, flowIdle(true, id.LocalPort))
	}()
}

func flowIdle(datagram bool, port uint16) time.Duration {
	switch {
	case port == 53:
		return 15 * time.Second
	case datagram:
		return 90 * time.Second
	default:
		return 15 * time.Minute
	}
}

func (i *ingress) relay(app net.Conn, flow *routedConn, datagram bool, idle time.Duration) {
	remote := flow.Conn // Preserve optional CloseWrite on the underlying TCP socket.
	closeBoth := sync.OnceFunc(func() {
		app.Close()
		remote.Close()
	})
	defer closeBoth()
	stop := context.AfterFunc(i.ctx, closeBoth)
	defer stop()
	timer := time.AfterFunc(idle, closeBoth)
	defer timer.Stop()
	var halfClosed atomic.Bool
	renew := func() {
		if halfClosed.Load() {
			timer.Reset(min(idle, 30*time.Second))
		} else {
			timer.Reset(idle)
		}
	}

	copyFlow := func(dst, src net.Conn, upload bool) {
		size := 16 * 1024
		if datagram {
			size = 65535 // one read and one write per complete UDP datagram
		}
		buf := make([]byte, size)
		for {
			n, err := src.Read(buf)
			if n > 0 || (datagram && err == nil) {
				w, writeErr := dst.Write(buf[:n])
				if upload {
					flow.meter.tx.Add(int64(w))
				} else {
					flow.meter.rx.Add(int64(w))
				}
				if writeErr != nil || w != n {
					break
				}
				renew()
			}
			if err == nil {
				continue
			}
			if !datagram && err == io.EOF {
				if c, ok := dst.(interface{ CloseWrite() error }); ok && c.CloseWrite() == nil {
					halfClosed.Store(true)
					renew()
					return
				}
			}
			break
		}
		closeBoth()
	}
	done := make(chan struct{})
	go func() {
		copyFlow(remote, app, true)
		close(done)
	}()
	copyFlow(app, remote, false)
	<-done
}
