package core

import (
	"bytes"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/shadowsocks/go-shadowsocks2/socks"
	"golang.getoutline.org/sdk/transport/shadowsocks"
)

func TestDatagramShutdownUnblocksWrites(t *testing.T) {
	for _, direction := range []string{"outbound", "inbound"} {
		t.Run(direction, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				local, client := net.Pipe()
				defer client.Close()
				remote, peer := net.Pipe()
				defer peer.Close()
				key := testEncryptionKey(t, testCipher)
				target := &net.UDPAddr{IP: targetIP, Port: 443}
				const idle = time.Minute
				done := make(chan struct{})
				go func() {
					defer close(done)
					relayDatagrams(local, remote, target, key, idle)
				}()

				// Leave the destination unread so the relay blocks in Write.
				if direction == "outbound" {
					if _, err := client.Write(request); err != nil {
						t.Fatal(err)
					}
				} else {
					packet := encryptedTestDatagram(t, key, socks.ParseAddr(target.String()), request)
					if _, err := peer.Write(packet); err != nil {
						t.Fatal(err)
					}
				}
				synctest.Wait()
				time.Sleep(idle + time.Second) // No external interruption of the blocked relay.
				synctest.Wait()
				select {
				case <-done:
				default:
					t.Fatal("relay failed to join both directions after idle expiry")
				}
			})
		})
	}
}

func TestDatagramIdleDeadline(t *testing.T) {
	for _, direction := range []string{"outbound", "inbound"} {
		t.Run(direction, func(t *testing.T) {
			local, client := net.Pipe()
			t.Cleanup(func() { _ = client.Close() })
			defer local.Close()
			server := listenTestUDP(t)
			remote := &countedUDPSocket{UDPConn: dialTestUDP(t, server)}
			key := testEncryptionKey(t, testCipher)
			target := server.LocalAddr().(*net.UDPAddr)
			source := socks.ParseAddr(target.String())
			const idle = 350 * time.Millisecond
			done := make(chan struct{})
			go func() {
				defer close(done)
				relayDatagrams(local, remote, target, key, idle)
			}()

			deadline := time.Now().Add(4 * time.Second)
			_ = client.SetDeadline(deadline)
			_ = server.SetReadDeadline(deadline)
			// Keep only one direction busy well past the original deadline.
			// The first 24 datagrams also exercise timer behavior in a burst.
			for i := range 30 {
				if i >= 24 {
					time.Sleep(idle / 4)
				}
				var got [32]byte
				if direction == "inbound" {
					if _, err := server.WriteToUDP(encryptedTestDatagram(t, key, source, request), remote.LocalAddr().(*net.UDPAddr)); err != nil {
						t.Fatal(err)
					}
					if _, err := io.ReadFull(client, got[:len(request)]); err != nil {
						t.Fatal(err)
					}
				} else {
					if _, err := client.Write(request); err != nil {
						t.Fatal(err)
					}
					destination, body := readTestDatagram(t, server, key)
					if !bytes.Equal(destination, source) || len(body) != len(request) {
						t.Fatal("outbound datagram address or length is incorrect")
					}
					copy(got[:], body)
				}
				if !bytes.Equal(got[:len(request)], request) {
					t.Fatalf("datagram %d was altered", i)
				}
			}
			select {
			case <-done:
			case <-time.After(2 * idle):
				t.Fatal("relay did not close when both directions went idle")
			}
			if updates := remote.deadlines.Load(); updates < 2 || updates > 5 {
				t.Fatalf("UDP relay set %d socket deadlines for 30 datagrams", updates)
			} else {
				t.Logf("30 datagrams required %d socket deadline updates", updates)
			}
		})
	}
}

func TestEncryptedDatagramRelay(t *testing.T) {
	for _, cipher := range []string{"aes-128-gcm", "aes-192-gcm", "aes-256-gcm", "chacha20-ietf-poly1305"} {
		t.Run(cipher, func(t *testing.T) {
			key := testEncryptionKey(t, cipher)
			// Each write delivers one complete test datagram. Pipes let the test
			// exercise the protocol limit independently of the host's UDP buffer.
			remote, peer := net.Pipe()
			defer remote.Close()
			defer peer.Close()
			local, client := net.Pipe()
			defer client.Close()
			defer local.Close()
			deadline := time.Now().Add(4 * time.Second)
			_ = client.SetDeadline(deadline)
			_ = peer.SetDeadline(deadline)

			target := &net.UDPAddr{IP: targetIPv6, Port: 443}
			source := socks.ParseAddr(target.String())
			done := make(chan struct{})
			go func() {
				defer close(done)
				relayDatagrams(local, remote, target, key, time.Minute)
			}()

			// An over-limit write must be discarded without sending a truncated datagram.
			oversized := bytes.Repeat([]byte{0x29}, maxUDPPayload+1)
			if _, err := client.Write(oversized); err != nil {
				t.Fatal(err)
			}
			payload := bytes.Repeat([]byte{0x5a}, maxUDPPayload)
			if _, err := client.Write(payload); err != nil {
				t.Fatal(err)
			}
			destination, body := readTestDatagram(t, peer, key)
			if !bytes.Equal(destination, source) || !bytes.Equal(body, payload) {
				t.Fatal("maximum-size encrypted outgoing datagram did not round-trip")
			}

			// Reject authenticated replies that belong to a different target or port.
			wrongIP := socks.ParseAddr("203.0.113.1:443")
			wrongPort := socks.ParseAddr("[2001:db8::53]:444")
			for _, wrongSource := range []socks.Addr{wrongIP, wrongPort} {
				if _, err := peer.Write(encryptedTestDatagram(t, key, wrongSource, request)); err != nil {
					t.Fatal(err)
				}
			}
			if _, err := peer.Write(encryptedTestDatagram(t, key, source, payload)); err != nil {
				t.Fatal(err)
			}
			got := make([]byte, len(payload))
			if _, err := io.ReadFull(client, got); err != nil || !bytes.Equal(got, payload) {
				t.Fatalf("maximum-size encrypted incoming datagram did not round-trip: %v", err)
			}

			// A damaged packet or a malformed address must neither reach the
			// virtual socket nor take down the next valid reply on this flow.
			for _, invalid := range [][]byte{
				{1}, make([]byte, udpPacketSize),
				encryptedTestDatagram(t, key, socks.Addr{0x04}, request),
			} {
				if _, err := peer.Write(invalid); err != nil {
					t.Fatal(err)
				}
			}
			if _, err := peer.Write(encryptedTestDatagram(t, key, source, request)); err != nil {
				t.Fatal(err)
			}
			if _, err := io.ReadFull(client, got[:len(request)]); err != nil || !bytes.Equal(got[:len(request)], request) {
				t.Fatalf("valid reply lost after malformed datagram: %v", err)
			}
			_ = peer.Close()
			select {
			case <-done:
			case <-time.After(time.Second):
				t.Fatal("relay did not close after its peer closed")
			}
		})
	}
}

func TestDatagramSourceMatching(t *testing.T) {
	target := &net.UDPAddr{IP: targetIP, Port: 53}
	mapped := append(socks.Addr{0x04}, targetIP.To16()...)
	mapped = append(mapped, 0, 53)
	domain := append(socks.Addr{0x03, byte(len(targetIP.String()))}, targetIP.String()...)
	domain = append(domain, 0, 53)
	for _, source := range []socks.Addr{socks.ParseAddr(target.String()), mapped, domain} {
		if !matchesDatagramSource(source, target) {
			t.Fatalf("equivalent source %v was rejected", source)
		}
	}
	for _, source := range []socks.Addr{socks.ParseAddr("203.0.113.11:53"), socks.ParseAddr("203.0.113.10:54"), socks.ParseAddr("example.com:53")} {
		if matchesDatagramSource(source, target) {
			t.Fatalf("different source %v was accepted", source)
		}
	}
}

func testEncryptionKey(t *testing.T, cipher string) *shadowsocks.EncryptionKey {
	t.Helper()
	key, err := shadowsocks.NewEncryptionKey(cipher, testPassword)
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func encryptedTestDatagram(t *testing.T, key *shadowsocks.EncryptionKey, source socks.Addr, payload []byte) []byte {
	t.Helper()
	plaintext := append(bytes.Clone(source), payload...)
	packet, err := shadowsocks.Pack(make([]byte, udpPacketSize), plaintext, key)
	if err != nil {
		t.Fatal(err)
	}
	return packet
}

func readTestDatagram(t *testing.T, server net.Conn, key *shadowsocks.EncryptionKey) (socks.Addr, []byte) {
	t.Helper()
	packet := make([]byte, udpPacketSize)
	n, err := server.Read(packet)
	if err != nil {
		t.Fatal(err)
	}
	plaintext, err := shadowsocks.Unpack(nil, packet[:n], key)
	if err != nil {
		t.Fatal(err)
	}
	source := socks.SplitAddr(plaintext)
	if source == nil {
		t.Fatal("decrypted datagram has no source address")
	}
	return source, plaintext[len(source):]
}

func listenTestUDP(t *testing.T) *net.UDPConn {
	t.Helper()
	socket, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = socket.Close() })
	return socket
}

func dialTestUDP(t *testing.T, server *net.UDPConn) *net.UDPConn {
	t.Helper()
	socket, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = socket.Close() })
	return socket
}

type countedUDPSocket struct {
	*net.UDPConn
	deadlines atomic.Int64
}

func (s *countedUDPSocket) SetReadDeadline(deadline time.Time) error {
	s.deadlines.Add(1)
	return s.UDPConn.SetReadDeadline(deadline)
}
