package fpm

import (
	"net"
	"testing"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

func TestCanaryMonitorScopesByCookie(t *testing.T) {
	_, prefixNet, err := net.ParseCIDR("10.37.11.1/32")
	if err != nil {
		t.Fatalf("ParseCIDR: %v", err)
	}

	mon := NewCanaryMonitor()
	mon.Configure(prefixNet, route.AF_INET, 254, true, []int{188}, netns.Cookie(78137), true)
	mon.SetTriggerStartNS(1)

	update := route.Update{
		Family:    route.AF_INET,
		TableID:   254,
		Protocol:  188,
		Prefix:    net.ParseIP("10.37.11.1").To4(),
		PrefixLen: 32,
	}

	mon.RecordReceive(netns.Cookie(111), update)
	if got := mon.Snapshot().ReceiveCount; got != 0 {
		t.Fatalf("ReceiveCount after foreign cookie = %d, want 0", got)
	}

	mon.RecordReceive(netns.Cookie(78137), update)
	snap := mon.Snapshot()
	if got := snap.ReceiveCount; got != 1 {
		t.Fatalf("ReceiveCount after scoped cookie = %d, want 1", got)
	}
	if got := snap.ScopeCookie; got != 78137 {
		t.Fatalf("ScopeCookie = %d, want 78137", got)
	}
}
