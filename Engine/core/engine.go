// Package core connects an IP packet flow to a standard Shadowsocks AEAD server.
package core

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"runtime"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"

	"github.com/shadowsocks/go-shadowsocks2/socks"
	netstack "github.com/xjasonlyu/tun2socks/v2/core"
	"github.com/xjasonlyu/tun2socks/v2/core/adapter"
	"github.com/xjasonlyu/tun2socks/v2/core/option"
	"golang.getoutline.org/sdk/transport"
	"golang.getoutline.org/sdk/transport/shadowsocks"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

const (
	dialTimeout  = 8 * time.Second
	tcpIdleProbe = time.Minute
	udpIdle      = 2 * time.Minute
	dnsIdle      = 5 * time.Second
	mtu          = 1500
	packetBatch  = 16
	// A full output queue may drop an occasional batch. Sustained failure
	// should end the pump so iOS doesn't display a dead tunnel as connected.
	maxRejectedBatches = 8
	maxTCPFlows        = 96
	maxUDPFlows        = 24
	maxDNSFlows        = 32
	maxGoWorkers       = 4
	// Leave room in the Outline client's 16 KiB UDP buffer for the largest
	// AEAD salt, tag, and IPv6 destination header.
	udpPacketSize = 16 * 1024
	maxUDPPayload = udpPacketSize - 32 - 16 - 19
)

func init() {
	if runtime.GOOS == "ios" {
		// Leave room in the extension for Swift and socket buffers.
		debug.SetMemoryLimit(24 << 20)
		// Bound scheduler and netstack parallelism before creating a stack.
		// Keep a smaller runtime-selected limit when the device has one.
		if runtime.GOMAXPROCS(0) > maxGoWorkers {
			runtime.GOMAXPROCS(maxGoWorkers)
		}
	}
}

// ServerProbe can be cancelled while resolving or opening the server socket.
type ServerProbe struct {
	endpoint string
	ctx      context.Context
	cancel   context.CancelFunc
}

func NewServerProbe(endpoint string) *ServerProbe {
	ctx, cancel := context.WithCancel(context.Background())
	return &ServerProbe{endpoint: endpoint, ctx: ctx, cancel: cancel}
}

// Resolve finds a reachable proxy address before iOS changes routing and DNS.
// Shadowsocks accepts TCP connections without an authentication handshake.
func (p *ServerProbe) Resolve() string {
	dialer := net.Dialer{Timeout: dialTimeout, KeepAlive: -1}
	conn, err := dialer.DialContext(p.ctx, "tcp", p.endpoint)
	if err != nil {
		return ""
	}
	defer conn.Close()
	return conn.RemoteAddr().String()
}

func (p *ServerProbe) Cancel() {
	p.cancel()
}

// PacketSink consumes an IP packet batch synchronously. Each packet follows a
// two-byte, big-endian length. The bytes are borrowed until WritePackets returns.
// Return false when the operating system rejects the batch.
type PacketSink interface {
	WritePackets(batch []byte) bool
}

type Engine struct {
	ctx     context.Context
	cancel  context.CancelFunc
	device  *channel.Endpoint
	stack   *stack.Stack
	flows   *proxyFlows
	once    sync.Once
	inbound sync.Mutex
}

func NewEngine(endpoint, cipher, password string) (*Engine, error) {
	key, err := shadowsocks.NewEncryptionKey(cipher, password)
	if err != nil {
		return nil, errors.New("unsupported Shadowsocks cipher")
	}
	dialer := net.Dialer{
		Timeout:         dialTimeout,
		KeepAliveConfig: net.KeepAliveConfig{Enable: true, Idle: tcpIdleProbe},
	}
	stream, err := shadowsocks.NewStreamDialer(&transport.TCPEndpoint{Dialer: dialer, Address: endpoint}, key)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	device := channel.New(256, mtu, "")
	handler := &proxyFlows{
		ctx: ctx, stream: stream, packets: transport.UDPEndpoint{Dialer: dialer, Address: endpoint}, key: key,
		tcpSlots: make(chan struct{}, maxTCPFlows),
		udpSlots: make(chan struct{}, maxUDPFlows),
		dnsSlots: make(chan struct{}, maxDNSFlows),
	}
	ipStack, err := netstack.CreateStack(&netstack.Config{
		LinkEndpoint:     device,
		TransportHandler: handler,
		Options: []option.Option{
			option.WithTCPSendBufferSize(64 << 10),
			option.WithTCPReceiveBufferSize(64 << 10),
		},
	})
	if err != nil {
		cancel()
		device.Close()
		return nil, err
	}
	return &Engine{ctx: ctx, cancel: cancel, device: device, stack: ipStack, flows: handler}, nil
}

func (e *Engine) SendPacket(packet []byte) {
	if len(packet) == 0 || len(packet) > mtu {
		return
	}
	e.inbound.Lock()
	defer e.inbound.Unlock()
	if e.ctx.Err() == nil {
		e.injectPacket(packet)
	}
}

// SendPackets injects a batch framed like the PacketSink output. The input can
// be reused as soon as this method returns, since the stack owns its copy.
func (e *Engine) SendPackets(batch []byte) {
	e.inbound.Lock()
	defer e.inbound.Unlock()
	if e.ctx.Err() != nil {
		return
	}
	for i := 0; i < packetBatch && len(batch) >= 2; i++ {
		size := int(binary.BigEndian.Uint16(batch))
		batch = batch[2:]
		if size == 0 || size > mtu || size > len(batch) {
			return
		}
		e.injectPacket(batch[:size])
		batch = batch[size:]
	}
}

func (e *Engine) injectPacket(packet []byte) {
	var protocol tcpip.NetworkProtocolNumber
	switch header.IPVersion(packet) {
	case 4:
		protocol = header.IPv4ProtocolNumber
	case 6:
		protocol = header.IPv6ProtocolNumber
	default:
		return
	}
	message := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(packet)})
	defer message.DecRef()
	e.device.InjectInbound(protocol, message)
}

func (e *Engine) Pump(sink PacketSink) {
	batch := make([]byte, 0, packetBatch*(mtu+2))
	rejected := 0
	for e.ctx.Err() == nil {
		packet := e.device.ReadContext(e.ctx)
		if packet == nil {
			return
		}
		batch = appendPacket(batch[:0], packet)
		for i := 1; i < packetBatch; i++ {
			packet := e.device.Read()
			if packet == nil {
				break
			}
			batch = appendPacket(batch, packet)
		}
		if len(batch) > 0 && e.ctx.Err() == nil {
			if sink.WritePackets(batch) {
				rejected = 0
			} else {
				rejected++
				if rejected >= maxRejectedBatches {
					return
				}
			}
		}
	}
}

func appendPacket(batch []byte, packet *stack.PacketBuffer) []byte {
	defer packet.DecRef()
	if size := packet.Size(); size > 0 && size <= mtu {
		batch = binary.BigEndian.AppendUint16(batch, uint16(size))
		views, offset := packet.AsViewList()
		for view := views.Front(); view != nil; view = view.Next() {
			data := view.AsSlice()
			if offset >= len(data) {
				offset -= len(data)
				continue
			}
			batch = append(batch, data[offset:]...)
			offset = 0
		}
	}
	return batch
}

func (e *Engine) Close() {
	e.once.Do(func() {
		// Late callbacks from the stack must never add a worker after Wait starts.
		e.flows.admission.Lock()
		e.cancel()
		e.flows.admission.Unlock()

		e.inbound.Lock()
		e.stack.Destroy()
		e.inbound.Unlock()
		e.flows.workers.Wait()
	})
}

type proxyFlows struct {
	ctx       context.Context
	stream    *shadowsocks.StreamDialer
	packets   transport.UDPEndpoint
	key       *shadowsocks.EncryptionKey
	tcpSlots  chan struct{}
	udpSlots  chan struct{}
	dnsSlots  chan struct{}
	admission sync.Mutex
	workers   sync.WaitGroup
}

func (p *proxyFlows) HandleTCP(local adapter.TCPConn) {
	p.forward(local, p.tcpSlots, func() {
		id := local.ID()
		target := &net.TCPAddr{IP: net.IP(id.LocalAddress.AsSlice()), Port: int(id.LocalPort)}
		remote, err := p.stream.DialStream(p.ctx, target.String())
		if err != nil {
			return
		}
		defer remote.Close()
		stop := context.AfterFunc(p.ctx, func() { _ = remote.Close() })
		defer stop()
		relayStream(local, remote)
	})
}

func (p *proxyFlows) HandleUDP(local adapter.UDPConn) {
	id := local.ID()
	slots, idle := p.udpSlots, udpIdle
	if id.LocalPort == 53 {
		slots, idle = p.dnsSlots, dnsIdle
	}
	p.forward(local, slots, func() {
		target := &net.UDPAddr{IP: net.IP(id.LocalAddress.AsSlice()), Port: int(id.LocalPort)}
		remote, err := p.packets.ConnectPacket(p.ctx)
		if err != nil {
			return
		}
		defer remote.Close()
		stop := context.AfterFunc(p.ctx, func() { _ = remote.Close() })
		defer stop()
		relayDatagrams(local, remote, target, p.key, idle)
	})
}

func (p *proxyFlows) admit(slots chan struct{}) bool {
	p.admission.Lock()
	defer p.admission.Unlock()
	if p.ctx.Err() != nil {
		return false
	}
	select {
	case slots <- struct{}{}:
		p.workers.Add(1)
		return true
	default:
		return false
	}
}

func (p *proxyFlows) forward(local net.Conn, slots chan struct{}, handle func()) {
	if !p.admit(slots) {
		_ = local.Close()
		return
	}
	go func() {
		defer p.workers.Done()
		defer func() { <-slots }()
		defer local.Close()
		stop := context.AfterFunc(p.ctx, func() { _ = local.Close() })
		defer stop()
		handle()
	}()
}

func relayStream(local net.Conn, remote transport.StreamConn) {
	// A copy may be blocked in either Read or Write when the other side
	// fails. Close both ends on error, preserving TCP half-closes on EOF.
	abort := func() {
		_ = local.Close()
		_ = remote.Close()
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		if _, err := io.Copy(remote, local); err != nil || remote.CloseWrite() != nil {
			abort()
		}
	}()

	if _, err := io.Copy(local, remote); err != nil {
		abort()
	} else if half, ok := local.(interface{ CloseWrite() error }); !ok || half.CloseWrite() != nil {
		abort()
	}
	<-done
}

func relayDatagrams(local, remote net.Conn, target *net.UDPAddr, key *shadowsocks.EncryptionKey, idle time.Duration) {
	// The gVisor UDP flow already fixes the destination. Encode it once and
	// use Outline's authenticated packet operations directly in our I/O buffers.
	targetHeader := socks.ParseAddr(target.String())
	if targetHeader == nil {
		return
	}
	saltSize := key.SaltSize()
	payloadOffset := saltSize + len(targetHeader)
	started := time.Now()
	if remote.SetReadDeadline(started.Add(idle)) != nil {
		return
	}
	// Either reader may exit while the other direction is blocked writing
	// to that same socket. Close both before waiting for the worker.
	stop := sync.OnceFunc(func() {
		_ = remote.Close()
		_ = local.Close()
	})
	// The remote read deadline controls idle expiry in both directions.
	// Activity updates do not require a timer reset on every datagram.
	var lastSent atomic.Int64
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer stop()
		var lastReceived, writeDeadline time.Duration
		var buffer [udpPacketSize]byte
		for {
			n, err := remote.Read(buffer[:])
			if err != nil {
				if errors.Is(err, io.ErrShortBuffer) {
					continue
				}
				var timeout net.Error
				if errors.As(err, &timeout) && timeout.Timeout() {
					elapsed := max(time.Duration(lastSent.Load()), lastReceived) + idle
					if time.Since(started) < elapsed && remote.SetReadDeadline(started.Add(elapsed)) == nil {
						continue
					}
				}
				return
			}
			// A single bad datagram shouldn't terminate a healthy flow.
			// Discard it without refreshing the idle deadline.
			plaintext, err := shadowsocks.Unpack(nil, buffer[:n], key)
			if err != nil {
				continue
			}
			source := socks.SplitAddr(plaintext)
			if source == nil {
				continue
			}
			payload := plaintext[len(source):]
			if len(payload) > maxUDPPayload || !matchesDatagramSource(source, target) {
				continue
			}
			// While blocked writing into the stack we aren't reading the
			// remote socket, so its read deadline can't interrupt this send.
			// Arm lazily and amortize refreshes over bursts of replies.
			if now := time.Since(started); writeDeadline-now <= idle/2 {
				writeDeadline = now + idle
				if local.SetWriteDeadline(started.Add(writeDeadline)) != nil {
					return
				}
			}
			if _, err := local.Write(payload); err != nil {
				return
			}
			lastReceived = time.Since(started)
		}
	}()

	// The extra byte detects truncation even when the local UDP read succeeds.
	var buffer [udpPacketSize]byte
	for {
		n, err := local.Read(buffer[payloadOffset : payloadOffset+maxUDPPayload+1])
		if err != nil {
			break
		}
		if n > maxUDPPayload {
			continue
		}
		copy(buffer[saltSize:payloadOffset], targetHeader)
		packet, err := shadowsocks.Pack(buffer[:], buffer[saltSize:payloadOffset+n], key)
		if err != nil {
			break
		}
		if _, err := remote.Write(packet); err != nil {
			break
		}
		lastSent.Store(int64(time.Since(started)))
	}
	stop()
	<-done
}

func matchesDatagramSource(source socks.Addr, target *net.UDPAddr) bool {
	if binary.BigEndian.Uint16(source[len(source)-2:]) != uint16(target.Port) {
		return false
	}
	var ip net.IP
	switch source[0] {
	case socks.AtypIPv4, socks.AtypIPv6:
		ip = net.IP(source[1 : len(source)-2])
	case socks.AtypDomainName:
		// Preserve literal-IP handling when a server encodes the IP as a name.
		ip = net.ParseIP(string(source[2 : len(source)-2]))
	}
	return target.IP.Equal(ip)
}
