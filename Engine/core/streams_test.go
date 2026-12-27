package core

import (
	"bytes"
	"io"
	"net"
	"testing"
	"time"
)

// Simulate an inbound failure while the other direction has a blocked write.
type stalledStream struct {
	net.Conn
	writing chan struct{}
}

func (s *stalledStream) Read([]byte) (int, error) {
	<-s.writing
	return 0, io.ErrUnexpectedEOF
}

func (s *stalledStream) Write(p []byte) (int, error) {
	close(s.writing)
	return s.Conn.Write(p)
}

func (s *stalledStream) CloseRead() error  { return s.Close() }
func (s *stalledStream) CloseWrite() error { return s.Close() }

func TestRelayStreamFailureReleasesBlockedWrite(t *testing.T) {
	client, local := net.Pipe()
	defer client.Close()
	defer local.Close()
	remote, server := net.Pipe()
	defer remote.Close()
	defer server.Close()
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		relayStream(local, &stalledStream{remote, make(chan struct{})})
	}()
	_ = client.SetWriteDeadline(time.Now().Add(2 * time.Second))
	if _, err := client.Write(request); err != nil {
		t.Fatal(err)
	}
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("copy still blocked after the reverse stream failed")
	}
}

func TestRelayStreamHalfClose(t *testing.T) {
	client, local := tcpPair(t)
	remote, server := tcpPair(t)
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		relayStream(local, remote)
	}()
	// The server waits for the end of the request before sending a reply.
	for _, step := range []struct {
		from, to *net.TCPConn
		data     []byte
	}{{client, server, request}, {server, client, response}} {
		if _, err := step.from.Write(step.data); err != nil {
			t.Fatal(err)
		}
		if err := step.from.CloseWrite(); err != nil {
			t.Fatal(err)
		}
		got, err := io.ReadAll(step.to)
		if err != nil || !bytes.Equal(got, step.data) {
			t.Fatalf("half-close lost data: got %q, err %v", got, err)
		}
	}
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("relay failed to exit after both peers sent EOF")
	}
}

func tcpPair(t *testing.T) (*net.TCPConn, *net.TCPConn) {
	t.Helper()
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	deadline := time.Now().Add(4 * time.Second)
	_ = listener.SetDeadline(deadline)
	a, err := net.DialTCP("tcp4", nil, listener.Addr().(*net.TCPAddr))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = a.Close() })
	b, err := listener.AcceptTCP()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = b.Close() })
	_ = a.SetDeadline(deadline)
	_ = b.SetDeadline(deadline)
	return a, b
}
