package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

// Emulate the handset with a second independent userspace WireGuard device.
func TestHealthThroughTunnel(t *testing.T) {
	var requests atomic.Uint64
	for round := 1; round <= 2; round++ {
		host, phone := net.Pipe()
		done := make(chan error, 1)
		go func() { done <- serve(host, &requests) }()
		checkHandshake(t, phone)
		select {
		case err := <-done:
			if err != nil {
				t.Fatal("peer setup failed")
			}
		case <-time.After(5 * time.Second):
			t.Fatal("peer did not shut down after the tunnel closed")
		}
		if requests.Load() != uint64(round) {
			t.Fatal("unexpected number of tunneled health requests")
		}
	}
}

func checkHandshake(t *testing.T, phone net.Conn) {
	t.Helper()
	defer phone.Close()
	phone.SetDeadline(time.Now().Add(10 * time.Second))
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := phone.Write(key.PublicKey().Bytes()); err != nil {
		t.Fatal(err)
	}
	var server [32]byte
	if _, err := io.ReadFull(phone, server[:]); err != nil {
		t.Fatal(err)
	}
	tun, network, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("172.16.0.2")}, nil, 1420)
	if err != nil {
		t.Fatal(err)
	}
	client := device.NewDevice(tun, &usbBind{stream: phone, done: make(chan struct{})}, device.NewLogger(device.LogLevelSilent, ""))
	defer client.Close()
	if err := client.IpcSet(fmt.Sprintf("private_key=%x\npublic_key=%x\nendpoint=127.0.0.1:1\nallowed_ip=%s/32\n", key.Bytes(), server, healthIP)); err != nil {
		t.Fatal("client configuration failed")
	}
	if err := client.Up(); err != nil {
		t.Fatal("client activation failed")
	}
	httpClient := http.Client{
		Timeout: 8 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, address string) (net.Conn, error) {
				return network.DialContextTCPAddrPort(ctx, netip.MustParseAddrPort(address))
			},
		},
	}
	defer httpClient.CloseIdleConnections()
	res, err := httpClient.Get("http://" + healthIP + ":8080/health")
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusNoContent {
		t.Fatalf("expected HTTP 204, got %d", res.StatusCode)
	}
}
