package bpf

import (
	"net"
	"testing"

	"github.com/cilium/ebpf"

	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

func TestRIDAllocator(t *testing.T) {
	alloc := NewRIDAllocator()

	cookie1 := netns.Cookie(4026532456)
	cookie2 := netns.Cookie(4026532789)

	// Same cookie always resolves to the same RID regardless of table.
	rid1 := alloc.GetOrAllocate(cookie1, 254)
	rid2 := alloc.GetOrAllocate(cookie1, 1000)
	rid3 := alloc.GetOrAllocate(cookie2, 254)

	if rid1 == 0 || rid2 == 0 || rid3 == 0 {
		t.Error("RID should not be 0")
	}

	if rid1 != rid2 {
		t.Errorf("same cookie should reuse RID: got %d and %d", rid1, rid2)
	}
	if rid1 == rid3 {
		t.Error("different cookies should have different RIDs")
	}

	// Test idempotency
	rid1Again := alloc.GetOrAllocate(cookie1, 254)
	if rid1Again != rid1 {
		t.Errorf("expected %d, got %d", rid1, rid1Again)
	}

	// Test lookup
	found, ok := alloc.Lookup(cookie1, 254)
	if !ok || found != rid1 {
		t.Errorf("lookup failed: got %d, want %d", found, rid1)
	}

	found, ok = alloc.Lookup(cookie1, 999)
	if !ok || found != rid1 {
		t.Errorf("lookup should ignore table id: got %d, want %d", found, rid1)
	}

	// Test GetRIDsByCookie
	rids := alloc.GetRIDsByCookie(cookie1)
	if len(rids) != 1 {
		t.Errorf("expected 1 RID for cookie1, got %d", len(rids))
	}

	// Test ReleaseByCookie
	released := alloc.ReleaseByCookie(cookie1)
	if len(released) != 1 {
		t.Errorf("expected 1 released RID, got %d", len(released))
	}

	_, ok = alloc.Lookup(cookie1, 254)
	if ok {
		t.Error("lookup should fail after release")
	}

	// cookie2 should still exist
	found, ok = alloc.Lookup(cookie2, 254)
	if !ok || found != rid3 {
		t.Error("cookie2 should not be affected")
	}
}

func TestIfKey(t *testing.T) {
	key := NewIfKey(4026532456, 5)

	if key.Cookie != 4026532456 {
		t.Errorf("Cookie: got %d, want 4026532456", key.Cookie)
	}
	if key.IfIndex != 5 {
		t.Errorf("IfIndex: got %d, want 5", key.IfIndex)
	}
	if key.Pad != 0 {
		t.Errorf("Pad: got %d, want 0", key.Pad)
	}
}

func TestCookieKey(t *testing.T) {
	key := NewCookieKey(4026532456)
	if key.Cookie != 4026532456 {
		t.Errorf("Cookie: got %d, want 4026532456", key.Cookie)
	}
}

func TestFibKey(t *testing.T) {
	tests := []struct {
		prefix    string
		prefixLen uint8
		wantAddr  uint32
	}{
		{"192.168.1.0", 24, 0x0001a8c0},
		{"10.0.0.0", 8, 0x0000000a},
		{"0.0.0.0", 0, 0x00000000},
	}

	for _, tt := range tests {
		t.Run(tt.prefix, func(t *testing.T) {
			key := NewFibKey(net.ParseIP(tt.prefix), tt.prefixLen)

			if key.PrefixLen != uint32(tt.prefixLen) {
				t.Errorf("PrefixLen: got %d, want %d", key.PrefixLen, tt.prefixLen)
			}

			if key.Addr != tt.wantAddr {
				t.Errorf("Addr: got 0x%08x, want 0x%08x", key.Addr, tt.wantAddr)
			}
		})
	}
}

func TestFibInfo(t *testing.T) {
	info := NewFibInfo(5, net.ParseIP("10.0.0.1"))

	if info.IfIndex != 5 {
		t.Errorf("IfIndex: got %d, want 5", info.IfIndex)
	}

	if info.GwIP != 0x0100000a {
		t.Errorf("GwIP: got 0x%08x, want 0x0100000a", info.GwIP)
	}

	if info.Packets != 0 {
		t.Errorf("Packets: got %d, want 0", info.Packets)
	}
}

func TestIPFromUint32(t *testing.T) {
	ip := IPFromUint32(0x0101a8c0) // 192.168.1.1
	expected := "192.168.1.1"

	if ip.String() != expected {
		t.Errorf("got %s, want %s", ip, expected)
	}
}

func TestSizes(t *testing.T) {
	// Verify struct sizes match C
	if CookieKeySize != 8 {
		t.Errorf("CookieKeySize: got %d, want 8", CookieKeySize)
	}
	if IfKeySize != 16 {
		t.Errorf("IfKeySize: got %d, want 16", IfKeySize)
	}
	if FibDirKeySize != 4 {
		t.Errorf("FibDirKeySize: got %d, want 4", FibDirKeySize)
	}
	if FibKeySize != 8 {
		t.Errorf("FibKeySize: got %d, want 8", FibKeySize)
	}
	if FibInfoSize != 16 {
		t.Errorf("FibInfoSize: got %d, want 16", FibInfoSize)
	}
}

func TestInvalidatePreparedBase(t *testing.T) {
	key := preparedBaseKey{Cookie: netns.Cookie(1)}
	otherKey := preparedBaseKey{Cookie: netns.Cookie(2)}

	m := &Manager{
		preparedBase:  make(map[preparedBaseKey]preparedRouteBase),
		preparedAdd:   make(map[preparedRouteKey]*PreparedRouteUpdate),
		preparedState: make(map[preparedBaseKey]*preparedBaseState),
	}

	dummyMap := &ebpf.Map{}
	m.preparedBase[key] = preparedRouteBase{RID: 1, InnerMap: dummyMap}
	m.preparedBase[otherKey] = preparedRouteBase{RID: 2, InnerMap: dummyMap}
	m.preparedAdd[preparedRouteKey{Base: key, EgressIfIndex: 10, GwIP: 1}] = &PreparedRouteUpdate{InnerMap: dummyMap}
	m.preparedAdd[preparedRouteKey{Base: otherKey, EgressIfIndex: 20, GwIP: 2}] = &PreparedRouteUpdate{InnerMap: dummyMap}

	state := m.getPreparedBaseState(key)
	if got := state.generation.Load(); got != 0 {
		t.Fatalf("initial generation = %d, want 0", got)
	}

	m.invalidatePreparedBase(key.Cookie, 100)

	if got := state.generation.Load(); got != 1 {
		t.Fatalf("generation after invalidate = %d, want 1", got)
	}
	if _, ok := m.preparedBase[key]; ok {
		t.Fatalf("preparedBase for invalidated key still exists")
	}
	if _, ok := m.preparedBase[otherKey]; !ok {
		t.Fatalf("preparedBase for other key was removed")
	}
	if len(m.preparedAdd) != 1 {
		t.Fatalf("preparedAdd size = %d, want 1", len(m.preparedAdd))
	}
}

func TestInvalidatePreparedBaseByCookie(t *testing.T) {
	key1 := preparedBaseKey{Cookie: netns.Cookie(1)}
	key2 := preparedBaseKey{Cookie: netns.Cookie(2)}
	key3 := preparedBaseKey{Cookie: netns.Cookie(3)}

	m := &Manager{
		preparedBase:  make(map[preparedBaseKey]preparedRouteBase),
		preparedAdd:   make(map[preparedRouteKey]*PreparedRouteUpdate),
		preparedState: make(map[preparedBaseKey]*preparedBaseState),
	}

	dummyMap := &ebpf.Map{}
	m.preparedBase[key1] = preparedRouteBase{RID: 1, InnerMap: dummyMap}
	m.preparedBase[key2] = preparedRouteBase{RID: 2, InnerMap: dummyMap}
	m.preparedBase[key3] = preparedRouteBase{RID: 3, InnerMap: dummyMap}
	m.preparedAdd[preparedRouteKey{Base: key1, EgressIfIndex: 10, GwIP: 1}] = &PreparedRouteUpdate{InnerMap: dummyMap}
	m.preparedAdd[preparedRouteKey{Base: key2, EgressIfIndex: 20, GwIP: 2}] = &PreparedRouteUpdate{InnerMap: dummyMap}
	m.preparedAdd[preparedRouteKey{Base: key3, EgressIfIndex: 30, GwIP: 3}] = &PreparedRouteUpdate{InnerMap: dummyMap}

	state1 := m.getPreparedBaseState(key1)
	state2 := m.getPreparedBaseState(key2)
	state3 := m.getPreparedBaseState(key3)

	m.invalidatePreparedBaseByCookie(key1.Cookie)

	if got := state1.generation.Load(); got != 1 {
		t.Fatalf("generation for key1 = %d, want 1", got)
	}
	if got := state2.generation.Load(); got != 0 {
		t.Fatalf("generation for key2 = %d, want 0", got)
	}
	if got := state3.generation.Load(); got != 0 {
		t.Fatalf("generation for key3 = %d, want 0", got)
	}
	if _, ok := m.preparedBase[key1]; ok {
		t.Fatalf("preparedBase for key1 still exists")
	}
	if _, ok := m.preparedBase[key2]; !ok {
		t.Fatalf("preparedBase for key2 was removed")
	}
	if _, ok := m.preparedBase[key3]; !ok {
		t.Fatalf("preparedBase for key3 was removed")
	}
	if len(m.preparedAdd) != 2 {
		t.Fatalf("preparedAdd size = %d, want 2", len(m.preparedAdd))
	}
}

func TestShardPreparedHandlerGetPreparedBaseFastPath(t *testing.T) {
	m := &Manager{}
	want := preparedRouteBase{
		RID:        1,
		InnerMap:   &ebpf.Map{},
		Generation: 7,
	}
	h := &shardPreparedHandler{
		manager:   m,
		cookie:    netns.Cookie(1),
		tableID:   canonicalRouterTableID,
		base:      want,
		baseReady: true,
	}

	got, hit, err := h.getPreparedBase()
	if err != nil {
		t.Fatalf("getPreparedBase returned error: %v", err)
	}
	if !hit {
		t.Fatalf("expected fast path cache hit")
	}
	if got != want {
		t.Fatalf("getPreparedBase returned %+v, want %+v", got, want)
	}
	if h.lastBaseRIDNS != 0 || h.lastBaseActiveNS != 0 || h.lastBaseInnerNS != 0 {
		t.Fatalf("fast path timings should be zeroed, got rid=%d active=%d inner=%d", h.lastBaseRIDNS, h.lastBaseActiveNS, h.lastBaseInnerNS)
	}
}

func TestShardPreparedHandlerResetRuntimeClearsLocalState(t *testing.T) {
	h := &shardPreparedHandler{
		cookie:              netns.Cookie(55),
		tableID:             canonicalRouterTableID,
		base:                preparedRouteBase{RID: 3, InnerMap: &ebpf.Map{}},
		baseReady:           true,
		cookie2ridReady:     true,
		cookie2ridTargetRID: 3,
		localIfCache:        map[IfKey]bool{NewIfKey(55, 11): true},
		preparedAdd: map[shardPreparedRouteKey]*PreparedRouteUpdate{
			{EgressIfIndex: 12, GwIP: 1}: {},
		},
		lastLocalIfIndex: 11,
		lastLocalIfValue: true,
		lastLocalIfReady: true,
		lastPrepIfIndex:  12,
		lastPrepGwU32:    1,
		lastPrep:         &PreparedRouteUpdate{},
	}

	h.resetRuntime()

	if h.baseReady || h.base.InnerMap != nil || h.base.RID != 0 {
		t.Fatalf("base was not cleared: %+v ready=%v", h.base, h.baseReady)
	}
	if h.cookie2ridReady || h.cookie2ridTargetRID != 0 || len(h.localIfCache) != 0 || len(h.preparedAdd) != 0 {
		t.Fatalf("local caches not cleared")
	}
	if h.lastLocalIfReady || h.lastPrep != nil {
		t.Fatalf("last-value fast path state not cleared")
	}
}

func TestShardPreparedHandlerLocalIfCacheDoesNotTouchManagerCache(t *testing.T) {
	m := &Manager{
		localIfCache:  make(map[IfKey]bool),
		preparedState: make(map[preparedBaseKey]*preparedBaseState),
		classifier: func(cookie netns.Cookie, ifindex uint32) (IfClass, bool) {
			return IfClass{Name: "lo", Loopback: true}, true
		},
	}
	h := m.newShardPreparedHandler(netns.Cookie(123), canonicalRouterTableID)

	if !h.isLocalInterface(7) {
		t.Fatalf("isLocalInterface() = false, want true")
	}

	ifkey := NewIfKey(uint64(h.cookie), 7)
	if got, ok := h.localIfCache[ifkey]; !ok || !got {
		t.Fatalf("shard localIfCache[%v] = %v,%v want true,true", ifkey, got, ok)
	}
	if _, ok := m.localIfCache[ifkey]; ok {
		t.Fatalf("manager localIfCache should remain untouched for shard hot path")
	}
}

func TestManagerHasCookieState(t *testing.T) {
	cookie := netns.Cookie(77)
	m := &Manager{
		ridAlloc:        NewRIDAllocator(),
		cookieIfKeys:    make(map[netns.Cookie]map[IfKey]struct{}),
		preparedBase:    make(map[preparedBaseKey]preparedRouteBase),
		preparedState:   make(map[preparedBaseKey]*preparedBaseState),
		cookie2ridCache: make(map[netns.Cookie]uint32),
		localIfCache:    make(map[IfKey]bool),
	}

	if m.HasCookieState(cookie) {
		t.Fatalf("HasCookieState() = true without state, want false")
	}

	m.ridAlloc.GetOrAllocate(cookie, 254)
	if !m.HasCookieState(cookie) {
		t.Fatalf("HasCookieState() = false with RID state, want true")
	}

	m = &Manager{
		ridAlloc:        NewRIDAllocator(),
		cookieIfKeys:    map[netns.Cookie]map[IfKey]struct{}{cookie: {NewIfKey(uint64(cookie), 5): {}}},
		preparedBase:    make(map[preparedBaseKey]preparedRouteBase),
		preparedState:   make(map[preparedBaseKey]*preparedBaseState),
		cookie2ridCache: make(map[netns.Cookie]uint32),
		localIfCache:    make(map[IfKey]bool),
	}
	if !m.HasCookieState(cookie) {
		t.Fatalf("HasCookieState() = false with cookieIfKeys state, want true")
	}

	m = &Manager{
		ridAlloc:        NewRIDAllocator(),
		cookieIfKeys:    make(map[netns.Cookie]map[IfKey]struct{}),
		preparedBase:    map[preparedBaseKey]preparedRouteBase{makePreparedBaseKey(cookie): {RID: 9}},
		preparedState:   make(map[preparedBaseKey]*preparedBaseState),
		cookie2ridCache: make(map[netns.Cookie]uint32),
		localIfCache:    make(map[IfKey]bool),
	}
	if !m.HasCookieState(cookie) {
		t.Fatalf("HasCookieState() = false with prepared base state, want true")
	}
}
