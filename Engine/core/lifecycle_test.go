package core

import (
	"context"
	"net"
	"testing"
	"testing/synctest"

	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

func TestCloseDrainsWorkersAndRejectsLateFlows(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		// Use a stack without TCP dispatchers, whose custom sleep primitive
		// cannot be tracked by synctest.Wait.
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		flows := &proxyFlows{ctx: ctx, tcpSlots: make(chan struct{}, maxTCPFlows)}
		engine := &Engine{ctx: ctx, cancel: cancel, flows: flows, stack: stack.New(stack.Options{})}
		local, client := net.Pipe()
		defer client.Close()
		release := make(chan struct{})
		interrupted := make(chan struct{})
		flows.forward(local, flows.tcpSlots, func() {
			_, _ = local.Read(make([]byte, 1))
			close(interrupted)
			<-release // Simulate teardown still in progress.
		})
		synctest.Wait()

		stopped := make(chan struct{}, 1)
		go func() {
			engine.Close()
			stopped <- struct{}{}
		}()
		synctest.Wait()
		select {
		case <-interrupted:
		default:
			t.Error("shutdown did not interrupt a blocked read")
		}
		if len(stopped) != 0 {
			t.Error("Close returned before a worker released its slot")
		}
		late, peer := net.Pipe()
		defer peer.Close()
		flows.forward(late, flows.tcpSlots, func() { t.Error("late flow was admitted") })
		close(release)
		synctest.Wait()
		if len(stopped) != cap(stopped) || len(flows.tcpSlots) != 0 {
			t.Error("shutdown did not drain workers and finish Close")
		}
		if _, err := peer.Write(request); err == nil {
			t.Error("rejected connection remained open")
		}
	})
}
