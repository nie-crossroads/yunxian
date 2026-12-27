package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync/atomic"
	"testing"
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
)

// Another in-memory IP stack stands in for Android. Only raw IP packets
// cross Read/Write and no socket is opened on the host.
type phoneTUN struct {
	ctx    context.Context
	cancel context.CancelFunc
	link   *channel.Endpoint
	stack  *stack.Stack
	drop   chan struct{}
}

func (p *phoneTUN) Read(b []byte) (int, error) {
	pkt := p.link.ReadContext(p.ctx)
	if pkt == nil {
		return 0, io.EOF
	}
	defer pkt.DecRef()
	v := pkt.ToView()
	defer v.Release()
	return copy(b, v.AsSlice()), nil
}

func (p *phoneTUN) Write(b []byte) (int, error) {
	if p.drop != nil {
		select {
		case p.drop <- struct{}{}:
		default:
		}
		return len(b), nil
	}
	proto := ipv4.ProtocolNumber
	if b[0]>>4 == 6 {
		proto = ipv6.ProtocolNumber
	}
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(b)})
	defer pkt.DecRef()
	p.link.InjectInbound(proto, pkt)
	return len(b), nil
}

func (p *phoneTUN) Close() error {
	p.cancel()
	return nil
}

type ingressRouter struct {
	dial func(context.Context, string, netip.AddrPort, netip.AddrPort) (net.Conn, error)
	rx   atomic.Int64
	tx   atomic.Int64
}

func (r *ingressRouter) Dial(ctx context.Context, network string, src, dst netip.AddrPort) (net.Conn, error) {
	return r.dial(ctx, network, src, dst)
}

func (r *ingressRouter) Count(rx, tx int) {
	r.rx.Add(int64(rx))
	r.tx.Add(int64(tx))
}

func testIngress(t *testing.T, router *ingressRouter, drop chan struct{}) (*phoneTUN, *ingress) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	p := &phoneTUN{ctx, cancel, channel.New(128, 1280, ""), s, drop}
	t.Cleanup(func() {
		p.Close()
		s.Destroy()
		p.link.Close()
	})
	if err := s.CreateNIC(1, p.link); err != nil {
		t.Fatal(err)
	}
	for proto, local := range map[tcpip.NetworkProtocolNumber]string{
		ipv4.ProtocolNumber: "172.16.0.2", ipv6.ProtocolNumber: "fd00::2",
	} {
		addr := tcpip.AddrFromSlice(netip.MustParseAddr(local).AsSlice())
		pa := tcpip.ProtocolAddress{Protocol: proto, AddressWithPrefix: addr.WithPrefix()}
		if err := s.AddProtocolAddress(1, pa, stack.AddressProperties{}); err != nil {
			t.Fatal(err)
		}
	}
	s.AddRoute(tcpip.Route{Destination: header.IPv4EmptySubnet, NIC: 1})
	s.AddRoute(tcpip.Route{Destination: header.IPv6EmptySubnet, NIC: 1})
	i, err := newIngress(p, 1280, router)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(i.Close)
	return p, i
}

func (p *phoneTUN) dial(ctx context.Context, network string, dst netip.AddrPort) (net.Conn, error) {
	addr := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFromSlice(dst.Addr().AsSlice()), Port: dst.Port()}
	proto := ipv4.ProtocolNumber
	if dst.Addr().Is6() {
		proto = ipv6.ProtocolNumber
	}
	if network == "tcp" {
		return gonet.DialContextTCP(ctx, p.stack, addr, proto)
	}
	return gonet.DialUDP(p.stack, nil, &addr, proto)
}

// A pair of pipes lets the test peer receive a FIN before writing its reply.
type halfPipe struct {
	net.Conn
	writer net.Conn
}

func (p halfPipe) Write(b []byte) (int, error) { return p.writer.Write(b) }
func (p halfPipe) CloseWrite() error           { return p.writer.Close() }
func (p halfPipe) Close() error                { return errors.Join(p.Conn.Close(), p.CloseWrite()) }

func TestIngressForward(t *testing.T) {
	for _, tc := range []struct{ network, address string }{
		{"tcp", "198.51.100.2:443"},
		{"tcp", "[2001:db8::22]:53"},
		{"udp", "198.51.100.53:53"},
		{"udp", "[2001:db8::44]:443"},
	} {
		t.Run(tc.network+"/"+tc.address, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			deadline, _ := ctx.Deadline()
			dst := netip.MustParseAddrPort(tc.address)
			in, sender := net.Pipe()
			out, receiver := net.Pipe()
			peer := halfPipe{receiver, sender}
			defer peer.Close()
			receiver.SetReadDeadline(deadline)
			sender.SetWriteDeadline(deadline)
			from := make(chan netip.AddrPort, 1)
			router := &ingressRouter{dial: func(_ context.Context, network string, src, to netip.AddrPort) (net.Conn, error) {
				if network != tc.network || to != dst {
					t.Error("wrong network or target")
				}
				select {
				case from <- src:
					return halfPipe{in, out}, nil
				default:
					t.Error("duplicate flow")
					return nil, net.ErrClosed
				}
			}}
			phone, i := testIngress(t, router, nil)
			app, err := phone.dial(ctx, tc.network, dst)
			if err != nil {
				t.Fatal(err)
			}
			defer app.Close()
			app.SetDeadline(deadline)
			request := bytes.Repeat([]byte{0x26}, 4096) // larger than MTU
			reply := []byte("response")
			if _, err := app.Write(request); err != nil {
				t.Fatal(err)
			}
			var received []byte
			if tc.network == "tcp" {
				if err := app.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
					t.Fatal(err)
				}
				received, err = io.ReadAll(peer)
			} else {
				// A second datagram on the same tuple must remain distinct.
				if _, err := app.Write([]byte("second")); err != nil {
					t.Fatal(err)
				}
				received = make([]byte, len(request)+32)
				n, readErr := peer.Read(received)
				received, err = received[:n], readErr
			}
			if err != nil || !bytes.Equal(received, request) {
				t.Fatalf("uplink length %d, error %v", len(received), err)
			}
			if tc.network == "udp" {
				var second [64]byte
				n, err := peer.Read(second[:])
				if err != nil || string(second[:n]) != "second" {
					t.Fatalf("second datagram length %d, error %v", n, err)
				}
				request = append(request, "second"...)
			}
			if src := <-from; src.String() != app.LocalAddr().String() {
				t.Error("lost Android source socket")
			}
			if _, err := peer.Write(reply); err != nil {
				t.Fatal(err)
			}
			if tc.network == "tcp" {
				peer.CloseWrite()
				received, err = io.ReadAll(app)
			} else {
				received = make([]byte, len(reply))
				_, err = io.ReadFull(app, received)
			}
			if err != nil || !bytes.Equal(received, reply) {
				t.Fatalf("downlink length %d, error %v", len(received), err)
			}
			i.Close()
			if router.rx.Load() != int64(len(reply)) || router.tx.Load() != int64(len(request)) {
				t.Errorf("bad counters rx=%d tx=%d", router.rx.Load(), router.tx.Load())
			}
			if phone.ctx.Err() == nil {
				t.Error("TUN not closed")
			}
		})
	}
}

func TestIngressFailedDialResetsTCP(t *testing.T) {
	phone, _ := testIngress(t, &ingressRouter{dial: func(context.Context, string, netip.AddrPort, netip.AddrPort) (net.Conn, error) {
		return nil, net.ErrClosed
	}}, nil)
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	_, err := phone.dial(ctx, "tcp", netip.MustParseAddrPort("198.51.100.2:443"))
	if err == nil || ctx.Err() != nil {
		t.Fatal("expected immediate TCP rejection")
	}
}

func TestIngressCancel(t *testing.T) {
	for _, phase := range []string{"dial", "handshake"} {
		t.Run(phase, func(t *testing.T) {
			ready := make(chan struct{}, 1)
			upstream, peer := net.Pipe()
			defer peer.Close()
			defer upstream.Close()
			phone, i := testIngress(t, &ingressRouter{dial: func(ctx context.Context, _ string, _, _ netip.AddrPort) (net.Conn, error) {
				if phase == "dial" {
					ready <- struct{}{}
					<-ctx.Done()
					return nil, ctx.Err()
				}
				return upstream, nil
			}}, ready) // drop SYN-ACK to keep CreateEndpoint pending
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			dialDone := make(chan struct{})
			go func() {
				defer close(dialDone)
				phone.dial(ctx, "tcp", netip.MustParseAddrPort("198.51.100.2:443"))
			}()
			select {
			case <-ready:
			case <-time.After(2 * time.Second):
				t.Fatal("did not start")
			}
			started := time.Now()
			i.Close()
			if time.Since(started) > time.Second {
				t.Fatal("slow cancellation")
			}
			cancel()
			<-dialDone
			if phase == "handshake" {
				peer.SetReadDeadline(time.Now().Add(time.Second))
				if _, err := peer.Read(make([]byte, 1)); err != io.EOF {
					t.Fatalf("outbound not closed: %v", err)
				}
			}
		})
	}
}

func TestIngressIdle(t *testing.T) {
	if flowIdle(true, 53) >= flowIdle(true, 443) || flowIdle(false, 53) >= flowIdle(false, 443) {
		t.Fatal("DNS idle timeout should be shorter")
	}
	app, local := net.Pipe()
	remote, peer := net.Pipe()
	defer app.Close()
	defer peer.Close()
	i := &ingress{ctx: t.Context(), router: &ingressRouter{}}
	go i.relay(local, remote, true, 20*time.Millisecond)
	for _, c := range []net.Conn{app, peer} {
		c.SetReadDeadline(time.Now().Add(time.Second))
		if _, err := c.Read(make([]byte, 1)); err != io.EOF {
			t.Fatalf("idle flow open: %v", err)
		}
	}
}
