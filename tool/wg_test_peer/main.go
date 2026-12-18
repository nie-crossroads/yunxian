// Controlled userspace WireGuard exit used only by the phase-2 acceptance
// harness. It terminates WireGuard in gvisor's netstack (no TUN adapter, no
// administrator rights), accepts TCP connections addressed to the configured
// "exit destination" addresses, and relays them to a local origin server.
package main

import (
	"encoding/base64"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

type listFlag []string

func (l *listFlag) String() string { return strings.Join(*l, ",") }
func (l *listFlag) Set(v string) error {
	for _, part := range strings.Split(v, ",") {
		part = strings.TrimSpace(part)
		if part != "" {
			*l = append(*l, part)
		}
	}
	return nil
}

func main() {
	var localIPs, tunnelIPs, peerAllowed, extraPorts listFlag
	privateKeyB64 := flag.String("private-key", "", "server WireGuard private key (base64, test-only)")
	peerPublicB64 := flag.String("peer-public-key", "", "client WireGuard public key (base64)")
	listenPort := flag.Int("listen-port", 51820, "WireGuard UDP listen port")
	target := flag.String("target", "127.0.0.1:18081", "local TCP origin to relay accepted connections to")
	udpEchoPort := flag.Int("udp-echo-port", 0, "test UDP port that echoes datagrams with an EXIT prefix")
	flag.Var(&localIPs, "local-ip", "destination IP accepted on the exit (repeatable/comma separated)")
	flag.Var(&tunnelIPs, "tunnel-ip", "additional local netstack IPs")
	flag.Var(&peerAllowed, "peer-allowed-ip", "client allowed-ip CIDR accepted by this peer")
	flag.Var(&extraPorts, "port", "TCP destination ports to accept (default 8080)")
	flag.Parse()

	if *privateKeyB64 == "" || *peerPublicB64 == "" {
		log.Fatal("private-key and peer-public-key are required")
	}
	if len(localIPs) == 0 {
		localIPs = listFlag{"10.66.0.2", "2001:db8::66:2"}
	}
	if len(extraPorts) == 0 {
		extraPorts = listFlag{"8080"}
	}
	if len(peerAllowed) == 0 {
		peerAllowed = listFlag{"172.16.0.2/32", "fd00::2/128"}
	}
	serverPriv, err := base64.StdEncoding.DecodeString(*privateKeyB64)
	if err != nil || len(serverPriv) != 32 {
		log.Fatalf("invalid private key: %v", err)
	}
	clientPub, err := base64.StdEncoding.DecodeString(*peerPublicB64)
	if err != nil || len(clientPub) != 32 {
		log.Fatalf("invalid peer public key: %v", err)
	}

	addresses := []netip.Addr{}
	seen := map[netip.Addr]bool{}
	for _, raw := range append([]string{"172.16.0.1", "fd00::1"}, append([]string(localIPs), tunnelIPs...)...) {
		addr, err := netip.ParseAddr(strings.TrimSpace(raw))
		if err != nil {
			log.Fatalf("invalid local address %q: %v", raw, err)
		}
		if seen[addr] {
			continue
		}
		seen[addr] = true
		addresses = append(addresses, addr)
	}
	dnsServers := []netip.Addr{netip.MustParseAddr("1.1.1.1")}
	tunDev, netstackNet, err := netstack.CreateNetTUN(addresses, dnsServers, 1420)
	if err != nil {
		log.Fatalf("CreateNetTUN: %v", err)
	}
	logger := device.NewLogger(device.LogLevelError, "wg-test-peer: ")
	if *listenPort == 0 {
		logger.Verbosef = func(format string, _ ...any) {
			if format == "%v - Received handshake initiation" {
				fmt.Println("WIREGUARD_HANDSHAKE_RECEIVED")
			}
		}
	}
	dev := device.NewDevice(tunDev, conn.NewDefaultBind(), logger)
	ipc := fmt.Sprintf("private_key=%s\nlisten_port=%d\npublic_key=%s\n",
		hex.EncodeToString(serverPriv), *listenPort, hex.EncodeToString(clientPub))
	for _, allowed := range peerAllowed {
		ipc += fmt.Sprintf("allowed_ip=%s\n", strings.TrimSpace(allowed))
	}
	if err := dev.IpcSet(ipc); err != nil {
		log.Fatalf("IpcSet: %v", err)
	}
	if err := dev.Up(); err != nil {
		log.Fatalf("device.Up: %v", err)
	}
	boundPort := *listenPort
	if boundPort == 0 {
		state, err := dev.IpcGet()
		if err != nil {
			log.Fatal("could not read the bound WireGuard port")
		}
		for _, line := range strings.Split(state, "\n") {
			if value, ok := strings.CutPrefix(line, "listen_port="); ok {
				boundPort, _ = strconv.Atoi(value)
				break
			}
		}
		if boundPort == 0 {
			log.Fatal("WireGuard did not bind a UDP port")
		}
	}

	var wg sync.WaitGroup
	if *udpEchoPort != 0 {
		for _, address := range localIPs {
			listener, err := netstackNet.ListenUDP(&net.UDPAddr{IP: net.ParseIP(address), Port: *udpEchoPort})
			if err != nil {
				log.Fatalf("ListenUDP on %s: %v", address, err)
			}
			go echoUDP(listener)
		}
	}
	for _, rawPort := range extraPorts {
		port, err := strconv.Atoi(strings.TrimSpace(rawPort))
		if err != nil {
			log.Fatalf("invalid port %q", rawPort)
		}
		for _, rawIP := range localIPs {
			ip := net.ParseIP(strings.TrimSpace(rawIP))
			if ip == nil {
				log.Fatalf("invalid local ip %q", rawIP)
			}
			listenAddr := &net.TCPAddr{IP: ip, Port: port}
			listener, err := netstackNet.ListenTCP(listenAddr)
			if err != nil {
				log.Fatalf("ListenTCP %v: %v", listenAddr, err)
			}
			wg.Add(1)
			go func(listener net.Listener) {
				defer wg.Done()
				for {
					conn, err := listener.Accept()
					if err != nil {
						log.Printf("accept: %v", err)
						return
					}
					go relay(conn, *target)
				}
			}(listener)
		}
	}
	fmt.Printf("WIREGUARD_PEER_READY listen=0.0.0.0:%d local=%s ports=%s target=%s\n",
		boundPort, strings.Join(localIPs, ","), strings.Join(extraPorts, ","), *target)
	os.Stdout.Sync()
	wg.Wait()
}

func echoUDP(listener net.PacketConn) {
	defer listener.Close()
	buffer := make([]byte, 1024)
	for {
		n, address, err := listener.ReadFrom(buffer)
		if err != nil {
			log.Printf("test UDP receive: %v", err)
			return
		}
		if _, err := listener.WriteTo(append([]byte("EXIT|"), buffer[:n]...), address); err != nil {
			log.Printf("test UDP reply: %v", err)
		}
	}
}

func relay(client net.Conn, target string) {
	defer client.Close()
	origin, err := net.DialTimeout("tcp", target, 3*time.Second)
	if err != nil {
		log.Printf("relay dial %s: %v", target, err)
		return
	}
	defer origin.Close()
	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(origin, client)
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(client, origin)
		done <- struct{}{}
	}()
	<-done
	_ = client.Close()
	_ = origin.Close()
	<-done
}
