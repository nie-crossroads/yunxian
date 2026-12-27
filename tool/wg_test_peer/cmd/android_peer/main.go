// Android USB acceptance peer. The only host socket is a loopback listener.
// ADB reverse carries a public-key exchange followed by framed WireGuard
// datagrams. The HTTP server is reachable only inside the userspace tunnel.
package main

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

const healthIP = "198.51.100.2"

func main() {
	port := flag.Int("port", 28772, "loopback TCP port for adb reverse")
	flag.Parse()
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: *port})
	if err != nil {
		log.Fatal(err)
	}
	defer listener.Close()
	fmt.Println("ANDROID_PEER_READY", listener.Addr())
	var requests atomic.Uint64
	for {
		stream, err := listener.AcceptTCP()
		if err != nil {
			log.Fatal(err)
		}
		if err := serve(stream, &requests); err != nil {
			// Never log library errors that may contain key or config data.
			fmt.Println("ANDROID_PEER_SETUP_FAILED")
		}
		fmt.Printf("ANDROID_PEER_CLOSED requests=%d\n", requests.Load())
	}
}

func serve(stream net.Conn, requests *atomic.Uint64) error {
	defer stream.Close()
	stream.SetDeadline(time.Now().Add(10 * time.Second))
	var phone [32]byte
	if _, err := io.ReadFull(stream, phone[:]); err != nil {
		return err
	}
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	tun, network, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(healthIP)}, nil, 1420)
	if err != nil {
		return err
	}
	bind := &usbBind{stream: stream, done: make(chan struct{})}
	logger := device.NewLogger(device.LogLevelSilent, "")
	logger.Verbosef = func(format string, _ ...any) {
		if format == "%v - Received handshake initiation" {
			fmt.Println("WIREGUARD_HANDSHAKE_RECEIVED")
		}
	}
	wg := device.NewDevice(tun, bind, logger)
	defer wg.Close()
	if err := wg.IpcSet(fmt.Sprintf("private_key=%x\npublic_key=%x\nallowed_ip=172.16.0.2/32\n", key.Bytes(), phone)); err != nil {
		return err
	}
	if err := wg.Up(); err != nil {
		return err
	}
	listener, err := network.ListenTCP(&net.TCPAddr{IP: net.ParseIP(healthIP), Port: 8080})
	if err != nil {
		return err
	}
	server := &http.Server{
		ReadHeaderTimeout: 5 * time.Second,
		ConnState: func(_ net.Conn, state http.ConnState) {
			if state == http.StateNew {
				fmt.Println("WIREGUARD_TCP_ACCEPTED")
			}
		},
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/health" || (r.Method != "GET" && r.Method != "HEAD") {
				http.NotFound(w, r)
				return
			}
			fmt.Printf("WIREGUARD_HTTP_204 requests=%d\n", requests.Add(1))
			w.WriteHeader(http.StatusNoContent)
		}),
	}
	go server.Serve(listener)
	defer server.Close()
	if _, err := stream.Write(key.PublicKey().Bytes()); err != nil {
		return err
	}
	stream.SetDeadline(time.Now().Add(3 * time.Minute))
	<-bind.done
	return nil
}

// usbBind exposes one point-to-point WireGuard endpoint per TCP connection.
// Open and Close are serialized by the device. Its first Close precedes Open.
type usbBind struct {
	stream net.Conn
	done   chan struct{}
	opened bool
	write  sync.Mutex
}

func (b *usbBind) BatchSize() int       { return 1 }
func (b *usbBind) SetMark(uint32) error { return nil }
func (b *usbBind) ParseEndpoint(s string) (conn.Endpoint, error) {
	return (&conn.StdNetBind{}).ParseEndpoint(s)
}

func (b *usbBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	if b.opened {
		return nil, 0, conn.ErrBindAlreadyOpen
	}
	b.opened = true
	return []conn.ReceiveFunc{b.receive}, port, nil
}

func (b *usbBind) Close() error {
	if b.opened {
		b.stream.Close()
	}
	return nil
}

func (b *usbBind) receive(bufs [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
	var length uint16
	err := binary.Read(b.stream, binary.BigEndian, &length)
	if err == nil && length != 0 && int(length) <= len(bufs[0]) {
		if _, err := io.ReadFull(b.stream, bufs[0][:length]); err == nil {
			sizes[0] = int(length)
			eps[0] = &conn.StdNetEndpoint{AddrPort: netip.MustParseAddrPort("127.0.0.1:1")}
			return 1, nil
		}
	}
	close(b.done)
	return 0, net.ErrClosed
}

func (b *usbBind) Send(bufs [][]byte, _ conn.Endpoint) error {
	b.write.Lock()
	defer b.write.Unlock()
	for _, packet := range bufs {
		if len(packet) > 65535 {
			return errors.New("oversized frame")
		}
		if err := binary.Write(b.stream, binary.BigEndian, uint16(len(packet))); err != nil {
			return err
		}
		if _, err := b.stream.Write(packet); err != nil {
			return err
		}
	}
	return nil
}
