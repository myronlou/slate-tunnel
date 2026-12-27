//go:build darwin || linux

package core

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/google/gopacket"
	"github.com/google/gopacket/layers"
	ssserver "github.com/shadowsocks/go-shadowsocks2/core"
	"github.com/shadowsocks/go-shadowsocks2/socks"
	"golang.getoutline.org/sdk/transport"
	"golang.getoutline.org/sdk/transport/shadowsocks"
)

// BenchmarkEncryptedUDP includes both encrypted sockets, the userspace IP
// stack, and the packet pump. Each operation sends and verifies one datagram.
// Only one datagram is outstanding so queue loss cannot skew the comparison.
func BenchmarkEncryptedUDP(b *testing.B) {
	for _, cipher := range []string{"aes-128-gcm", "chacha20-ietf-poly1305"} {
		for _, size := range []int{64, 1200} {
			b.Run(fmt.Sprintf("%s/%dB", cipher, size), func(b *testing.B) {
				benchmarkUDP(b, cipher, size)
			})
		}
	}
}

func benchmarkUDP(b *testing.B, cipherName string, size int) {
	key, err := shadowsocks.NewEncryptionKey(cipherName, testPassword)
	if err != nil {
		b.Fatal(err)
	}
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		b.Fatal(err)
	}
	defer server.Close()
	go func() {
		var incoming, outgoing [2048]byte
		for {
			n, peer, err := server.ReadFrom(incoming[:])
			if err != nil {
				return
			}
			payload, err := shadowsocks.Unpack(nil, incoming[:n], key)
			if err != nil {
				return
			}
			packet, err := shadowsocks.Pack(outgoing[:], payload, key)
			if err != nil {
				return
			}
			if _, err := server.WriteTo(packet, peer); err != nil {
				return
			}
		}
	}()

	engine, err := NewEngine(server.LocalAddr().String(), cipherName, testPassword)
	if err != nil {
		b.Fatal(err)
	}
	payload := bytes.Repeat([]byte{0x5a}, size)
	sink := &benchmarkUDPSink{payload: payload, replies: make(chan int, packetBatch*2)}
	stopped := make(chan struct{})
	go func() {
		engine.Pump(sink)
		close(stopped)
	}()
	defer func() {
		engine.Close()
		<-stopped
	}()

	ip := &layers.IPv4{Version: 4, IHL: 5, TTL: 64, Protocol: layers.IPProtocolUDP, SrcIP: clientIP, DstIP: targetIP}
	udp := &layers.UDP{SrcPort: 51312, DstPort: 443}
	if err := udp.SetNetworkLayerForChecksum(ip); err != nil {
		b.Fatal(err)
	}
	packet := gopacket.NewSerializeBuffer()
	options := gopacket.SerializeOptions{FixLengths: true, ComputeChecksums: true}
	if err := gopacket.SerializeLayers(packet, options, ip, udp, gopacket.Payload(payload)); err != nil {
		b.Fatal(err)
	}
	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	b.SetBytes(int64(2 * size))
	b.ReportAllocs()

	startCPU := processCPU()
	b.ResetTimer()
	for range b.N {
		timer.Reset(5 * time.Second)
		engine.SendPacket(packet.Bytes())
		select {
		case count := <-sink.replies:
			if count != 1 {
				b.Fatal("unexpected or damaged UDP reply")
			}
		case <-timer.C:
			b.Fatal("encrypted UDP round trip timed out")
		}
	}
	b.StopTimer()
	b.ReportMetric(float64(processCPU()-startCPU)/float64(b.N), "CPU-ns/op")
}

type benchmarkUDPSink struct {
	payload []byte
	replies chan int
}

func (s *benchmarkUDPSink) WritePackets(batch []byte) bool {
	count := 0
	for len(batch) >= 2 {
		size := int(binary.BigEndian.Uint16(batch))
		batch = batch[2:]
		if size != 28+len(s.payload) || size > len(batch) ||
			batch[0] != 0x45 || batch[9] != 17 || !bytes.Equal(batch[28:size], s.payload) {
			s.replies <- -1
			return false
		}
		batch = batch[size:]
		count++
	}
	if len(batch) != 0 || count == 0 {
		s.replies <- -1
		return false
	}
	s.replies <- count
	return true
}

// BenchmarkEncryptedTCP measures the encrypted TCP relay for an established
// stream. Each operation writes and reads back a 16 KiB application payload.
func BenchmarkEncryptedTCP(b *testing.B) {
	for _, cipher := range []string{"aes-128-gcm", "chacha20-ietf-poly1305"} {
		b.Run(cipher, func(b *testing.B) {
			benchmarkTCP(b, cipher)
		})
	}
}

func benchmarkTCP(b *testing.B, cipherName string) {
	client := newBenchmarkTCPStream(b, cipherName)
	payload := bytes.Repeat([]byte{0x5a}, 16<<10)
	reply := make([]byte, len(payload))
	b.SetBytes(int64(2 * len(payload)))
	b.ReportAllocs()

	startCPU := processCPU()
	b.ResetTimer()
	for range b.N {
		if err := echoTCP(client, payload, reply); err != nil {
			b.Fatal(err)
		}
	}
	b.StopTimer()
	b.ReportMetric(float64(processCPU()-startCPU)/float64(b.N), "CPU-ns/op")
}

// A fixed eight streams make concurrency comparisons independent of the Go
// worker setting. Each operation still verifies 16 KiB up and 16 KiB down.
func BenchmarkEncryptedTCPConcurrent(b *testing.B) {
	const streams = 8
	payload := bytes.Repeat([]byte{0x5a}, 16<<10)
	clients := make([]net.Conn, streams)
	replies := make([][]byte, streams)
	for i := range streams {
		clients[i] = newBenchmarkTCPStream(b, "aes-128-gcm")
		replies[i] = make([]byte, len(payload))
		if err := echoTCP(clients[i], payload, replies[i]); err != nil {
			b.Fatal(err)
		}
	}
	b.SetBytes(int64(2 * len(payload)))
	b.ReportAllocs()
	var workers sync.WaitGroup
	failures := make(chan error, streams)
	startCPU := processCPU()
	b.ResetTimer()
	for index, client := range clients {
		workers.Go(func() {
			for i := index; i < b.N; i += streams {
				if err := echoTCP(client, payload, replies[index]); err != nil {
					failures <- err
					return
				}
			}
		})
	}
	workers.Wait()
	b.StopTimer()
	select {
	case err := <-failures:
		b.Fatal(err)
	default:
	}
	b.ReportMetric(float64(processCPU()-startCPU)/float64(b.N), "CPU-ns/op")
}

func echoTCP(client net.Conn, payload, reply []byte) error {
	if _, err := client.Write(payload); err != nil {
		return err
	}
	if _, err := io.ReadFull(client, reply); err != nil {
		return err
	}
	if !bytes.Equal(payload, reply) {
		return fmt.Errorf("encrypted TCP reply was altered")
	}
	return nil
}

func newBenchmarkTCPStream(b *testing.B, cipherName string) net.Conn {
	b.Helper()
	cipher, err := ssserver.PickCipher(cipherName, nil, testPassword)
	if err != nil {
		b.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { _ = listener.Close() })
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		stream := cipher.StreamConn(conn)
		if _, err := socks.ReadAddr(stream); err == nil {
			_, _ = io.Copy(stream, stream)
		}
	}()

	key, err := shadowsocks.NewEncryptionKey(cipherName, testPassword)
	if err != nil {
		b.Fatal(err)
	}
	endpoint := &transport.TCPEndpoint{Address: listener.Addr().String()}
	dialer, err := shadowsocks.NewStreamDialer(endpoint, key)
	if err != nil {
		b.Fatal(err)
	}
	remote, err := dialer.DialStream(context.Background(), "203.0.113.10:443")
	if err != nil {
		b.Fatal(err)
	}
	client, local := net.Pipe()
	stopped := make(chan struct{})
	go func() {
		relayStream(local, remote)
		close(stopped)
	}()
	b.Cleanup(func() {
		client.Close()
		remote.Close()
		<-stopped
	})
	return client
}

func processCPU() int64 {
	var usage syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &usage); err != nil {
		panic(err)
	}
	return usage.Utime.Nano() + usage.Stime.Nano()
}
