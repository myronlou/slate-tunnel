package core

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/google/gopacket"
	"github.com/google/gopacket/layers"
	ssserver "github.com/shadowsocks/go-shadowsocks2/core"
	"github.com/shadowsocks/go-shadowsocks2/socks"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

const (
	testCipher   = "aes-128-gcm"
	testPassword = "local test passphrase"
)

var (
	clientIP   = net.IPv4(198, 18, 0, 1)
	targetIP   = net.IPv4(203, 0, 113, 10)
	clientIPv6 = net.ParseIP("fd66:8b52:2c32::1")
	targetIPv6 = net.ParseIP("2001:db8::53")
	request    = []byte("hello")
	fragmented = bytes.Repeat([]byte("fragmented UDP"), 128)
	response   = []byte("hello from Shadowsocks")
)

func TestPacketRoundTrip(t *testing.T) {
	server := startEchoServer(t)
	probe := NewServerProbe(server)
	t.Cleanup(probe.Cancel)
	endpoint := probe.Resolve()
	if endpoint != server {
		t.Fatalf("server probe returned %q, want %q", endpoint, server)
	}

	engine, err := NewEngine(endpoint, testCipher, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	sink := make(testSink, 512)
	stopped := make(chan struct{})
	go func() {
		engine.Pump(sink)
		close(stopped)
	}()
	t.Cleanup(func() {
		engine.Close()
		select {
		case <-stopped:
		case <-time.After(time.Second):
			t.Error("packet pump did not stop")
		}
	})

	// Leave ordinary UDP flows open while testing TCP and DNS. Enough input
	// flows to exhaust the old shared pool must leave both classes usable.
	for i := range maxTCPFlows + maxUDPFlows + maxDNSFlows {
		udp := &layers.UDP{SrcPort: layers.UDPPort(52000 + i), DstPort: 443}
		engine.SendPacket(wirePacket(t, clientIP, targetIP, udp, request))
	}
	t.Run("DNS IPv4 under UDP load", func(t *testing.T) {
		checkUDP(t, engine, sink, false)
	})
	t.Run("DNS IPv6 under UDP load", func(t *testing.T) {
		checkUDP(t, engine, sink, true)
	})
	t.Run("Reassembled UDP", func(t *testing.T) {
		checkFragmentedUDP(t, engine, sink)
	})
	t.Run("TCP IPv4", func(t *testing.T) {
		checkTCP(t, engine, sink, clientIP, targetIP, layers.LayerTypeIPv4)
	})
	t.Run("TCP IPv6", func(t *testing.T) {
		checkTCP(t, engine, sink, clientIPv6, targetIPv6, layers.LayerTypeIPv6)
	})
}

func checkTCP(t *testing.T, engine *Engine, sink testSink, src, dst net.IP, ipLayer gopacket.LayerType) {
	t.Helper()
	const clientSeq = 5000
	data := &layers.TCP{SrcPort: 51300, DstPort: 443, Seq: clientSeq, SYN: true, Window: 8192}
	engine.SendPacket(wirePacket(t, src, dst, data, nil))
	reply := nextLayer(t, sink, ipLayer, layers.LayerTypeTCP).(*layers.TCP)
	if !reply.SYN || !reply.ACK || reply.Ack != clientSeq+1 {
		t.Fatalf("unexpected handshake reply: %+v", reply)
	}

	data = &layers.TCP{
		SrcPort: 51300, DstPort: 443, Seq: clientSeq + 1, Ack: reply.Seq + 1,
		ACK: true, PSH: true, Window: 8192,
	}
	engine.SendPacket(wirePacket(t, src, dst, data, request))
	for {
		reply = nextLayer(t, sink, ipLayer, layers.LayerTypeTCP).(*layers.TCP)
		if len(reply.Payload) != 0 {
			if !bytes.Equal(reply.Payload, response) {
				t.Fatalf("unexpected TCP response: %q", reply.Payload)
			}
			return
		}
	}
}

func TestRestart(t *testing.T) {
	for range 2 {
		engine, err := NewEngine("127.0.0.1:1", testCipher, testPassword)
		if err != nil {
			t.Fatal(err)
		}
		engine.Close()
		engine.Close()
	}
	probe := NewServerProbe("bad endpoint")
	defer probe.Cancel()
	if got := probe.Resolve(); got != "" {
		t.Fatalf("invalid endpoint resolved to %q", got)
	}
	if engine, err := NewEngine("127.0.0.1:1", "invalid", testPassword); err == nil {
		engine.Close()
		t.Fatal("invalid cipher was accepted")
	}
}

func TestCancelledProbe(t *testing.T) {
	server := startEchoServer(t)
	probe := NewServerProbe(server)
	probe.Cancel()
	if got := probe.Resolve(); got != "" {
		t.Fatalf("cancelled probe reached %q", got)
	}
}

func TestMalformedBatchesAndShutdown(t *testing.T) {
	engine, err := NewEngine(startEchoServer(t), testCipher, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	sink := make(testSink, 8)
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		engine.Pump(sink)
	}()
	for _, bad := range [][]byte{nil, {0}, {0, 0}, {0, 8, 0x45}, {0, 1, 0x70}, {0xff, 0xff}} {
		engine.SendPackets(bad)
	}
	engine.SendPacket(nil)
	engine.SendPacket(make([]byte, mtu+1))
	checkUDP(t, engine, sink, false)

	// The Swift read callback may already be enqueued when stop is called.
	// Concurrent stop, repeated stop and late delivery must all be harmless.
	var wg sync.WaitGroup
	for range 4 {
		wg.Go(func() {
			engine.SendPacket([]byte{0x70})
			engine.Close()
			engine.SendPackets([]byte{0, 1, 0x70})
		})
	}
	wg.Wait()
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("close left a packet reader running")
	}
}

func TestPumpBatchesQueuedPackets(t *testing.T) {
	engine, err := NewEngine("127.0.0.1:1", testCipher, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	const total = 2*packetBatch + 8
	var list stack.PacketBufferList
	for i := range total {
		packet := stack.NewPacketBuffer(stack.PacketBufferOptions{
			ReserveHeaderBytes: 32,
			Payload:            buffer.MakeWithData([]byte{byte(i)}),
		})
		packet.NetworkHeader().Push(20)[0] = 0x45
		list.PushBack(packet)
	}
	count, writeErr := engine.device.WritePackets(list)
	list.DecRef()
	if count != total || writeErr != nil {
		t.Fatalf("queued %d packets: %v", count, writeErr)
	}
	callbacks := make(chan []byte, total)
	go engine.Pump(batchSink(callbacks))
	for i := 0; i < total; {
		select {
		case batch := <-callbacks:
			wantCount := min(packetBatch, total-i)
			if len(batch) != wantCount*(2+21) {
				t.Fatalf("callback contained %d bytes, want %d", len(batch), wantCount*(2+21))
			}
			for len(batch) > 0 {
				n := int(binary.BigEndian.Uint16(batch))
				if n != 21 || batch[2] != 0x45 || batch[n+1] != byte(i) {
					t.Fatalf("unexpected packet at index %d", i)
				}
				batch = batch[n+2:]
				i++
			}
		case <-time.After(time.Second):
			t.Fatalf("pump returned %d of %d packets", i, total)
		}
	}
}

func checkUDP(t *testing.T, engine *Engine, sink testSink, ipv6 bool) {
	t.Helper()
	src, dst := clientIP, targetIP
	ipLayer := layers.LayerTypeIPv4
	if ipv6 {
		src, dst = clientIPv6, targetIPv6
		ipLayer = layers.LayerTypeIPv6
	}
	udp := &layers.UDP{SrcPort: 51231, DstPort: 53}
	engine.SendPacket(wirePacket(t, src, dst, udp, request))
	reply := nextLayer(t, sink, ipLayer, layers.LayerTypeUDP).(*layers.UDP)
	if reply.DstPort != udp.SrcPort || reply.SrcPort != udp.DstPort || !bytes.Equal(reply.Payload, response) {
		t.Fatalf("unexpected UDP response: %+v", reply)
	}
}

func checkFragmentedUDP(t *testing.T, engine *Engine, sink testSink) {
	t.Helper()
	udp := &layers.UDP{SrcPort: 51232, DstPort: 53}
	whole := wirePacket(t, clientIP, targetIP, udp, fragmented)
	payload := whole[20:]
	const split = 1200
	var batch []byte
	for _, part := range []struct {
		data   []byte
		offset uint16
		flags  layers.IPv4Flag
	}{{payload[:split], 0, layers.IPv4MoreFragments}, {payload[split:], split / 8, 0}} {
		ip := &layers.IPv4{Version: 4, IHL: 5, TTL: 64, Protocol: layers.IPProtocolUDP,
			SrcIP: clientIP, DstIP: targetIP, Id: 10, FragOffset: part.offset, Flags: part.flags}
		buffer := gopacket.NewSerializeBuffer()
		options := gopacket.SerializeOptions{FixLengths: true, ComputeChecksums: true}
		if err := gopacket.SerializeLayers(buffer, options, ip, gopacket.Payload(part.data)); err != nil {
			t.Fatal(err)
		}
		batch = binary.BigEndian.AppendUint16(batch, uint16(len(buffer.Bytes())))
		batch = append(batch, buffer.Bytes()...)
	}
	engine.SendPackets(batch)
	reply := nextLayer(t, sink, layers.LayerTypeIPv4, layers.LayerTypeUDP).(*layers.UDP)
	if reply.DstPort != udp.SrcPort || !bytes.Equal(reply.Payload, response) {
		t.Fatalf("unexpected fragmented UDP response: %+v", reply)
	}
}

func wirePacket(t *testing.T, src, dst net.IP, segment gopacket.SerializableLayer, payload []byte) []byte {
	t.Helper()
	protocol := layers.IPProtocolTCP
	if _, ok := segment.(*layers.UDP); ok {
		protocol = layers.IPProtocolUDP
	}
	var ip gopacket.SerializableLayer
	if src.To4() != nil {
		ip = &layers.IPv4{Version: 4, IHL: 5, TTL: 64, Protocol: protocol, SrcIP: src, DstIP: dst}
	} else {
		ip = &layers.IPv6{Version: 6, HopLimit: 64, NextHeader: protocol, SrcIP: src, DstIP: dst}
	}
	checksummed := segment.(interface {
		SetNetworkLayerForChecksum(gopacket.NetworkLayer) error
	})
	if err := checksummed.SetNetworkLayerForChecksum(ip.(gopacket.NetworkLayer)); err != nil {
		t.Fatal(err)
	}
	buffer := gopacket.NewSerializeBuffer()
	options := gopacket.SerializeOptions{FixLengths: true, ComputeChecksums: true}
	if err := gopacket.SerializeLayers(buffer, options, ip, segment, gopacket.Payload(payload)); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

type testSink chan []byte

func (s testSink) WritePackets(batch []byte) bool {
	for len(batch) > 0 {
		n := int(binary.BigEndian.Uint16(batch))
		s <- bytes.Clone(batch[2 : 2+n])
		batch = batch[2+n:]
	}
	return true
}

type batchSink chan []byte

func (s batchSink) WritePackets(batch []byte) bool {
	s <- bytes.Clone(batch)
	return true
}

type rejectingSink struct{ calls int }

func (s *rejectingSink) WritePackets([]byte) bool {
	s.calls++
	// One successful write in the middle resets the failure count.
	return s.calls == maxRejectedBatches
}

func TestPumpDetectsSustainedOutputFailure(t *testing.T) {
	engine, err := NewEngine("127.0.0.1:1", testCipher, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	var list stack.PacketBufferList
	const batches = 2 * maxRejectedBatches
	for range batches * packetBatch {
		list.PushBack(stack.NewPacketBuffer(stack.PacketBufferOptions{
			Payload: buffer.MakeWithData([]byte{0x45}),
		}))
	}
	n, writeErr := engine.device.WritePackets(list)
	list.DecRef()
	if n != batches*packetBatch || writeErr != nil {
		t.Fatalf("failed to queue test packets: %d, %v", n, writeErr)
	}
	sink := &rejectingSink{}
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		engine.Pump(sink)
	}()
	select {
	case <-stopped:
		if sink.calls != batches {
			t.Fatalf("pump stopped on batch %d, want %d", sink.calls, batches)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("pump did not report repeated write failures")
	}
}

func nextLayer(t *testing.T, sink testSink, ip, protocol gopacket.LayerType) gopacket.Layer {
	t.Helper()
	timer := time.NewTimer(4 * time.Second)
	defer timer.Stop()
	for {
		select {
		case packet := <-sink:
			decoded := gopacket.NewPacket(packet, ip, gopacket.Default)
			if layer := decoded.Layer(protocol); layer != nil {
				return layer
			}
		case <-timer.C:
			t.Fatalf("no %v reply from the packet engine", protocol)
		}
	}
}

func startEchoServer(t *testing.T) string {
	t.Helper()
	cipher, err := ssserver.PickCipher(testCipher, nil, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	udp, err := net.ListenPacket("udp4", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = udp.Close() })

	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
				stream := cipher.StreamConn(conn)
				destination, err := socks.ReadAddr(stream)
				if err != nil || !expectedTarget(destination, "443") {
					return
				}
				body := make([]byte, len(request))
				if _, err := io.ReadFull(stream, body); err == nil && bytes.Equal(body, request) {
					_, _ = stream.Write(response)
				}
			}()
		}
	}()

	go func() {
		packets := cipher.PacketConn(udp)
		buffer := make([]byte, 2048)
		for {
			n, remote, err := packets.ReadFrom(buffer)
			if err != nil {
				return
			}
			address := socks.SplitAddr(buffer[:n])
			if address == nil || !expectedTarget(address, "53") {
				continue
			}
			body := buffer[len(address):n]
			if bytes.Equal(body, request) || bytes.Equal(body, fragmented) {
				_, _ = packets.WriteTo(append(bytes.Clone(address), response...), remote)
			}
		}
	}()
	return listener.Addr().String()
}

func expectedTarget(address socks.Addr, port string) bool {
	return address.String() == net.JoinHostPort(targetIP.String(), port) ||
		address.String() == net.JoinHostPort(targetIPv6.String(), port)
}
