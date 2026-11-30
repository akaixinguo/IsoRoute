package fpm

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log/slog"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

// buildFPMMessage builds a test FPM message
func buildFPMMessage(nlMsg []byte) []byte {
	totalLen := FPMHeaderSize + len(nlMsg)
	msg := make([]byte, totalLen)

	// FPM header
	msg[0] = FPMVersion1                                   // version
	msg[1] = FPMTypeNetlink                                // type
	binary.BigEndian.PutUint16(msg[2:4], uint16(totalLen)) // length

	// Netlink payload
	copy(msg[FPMHeaderSize:], nlMsg)

	return msg
}

// buildNetlinkRouteMsg builds a test Netlink route message
func buildNetlinkRouteMsg(msgType uint16, family uint8, dstLen uint8, table uint8, protocol uint8, scope uint8, dst net.IP, gateway net.IP, oif uint32) []byte {
	// 计算属性大小
	attrSize := 0
	if dst != nil {
		if family == AF_INET {
			attrSize += int(nlAlign(NlAttrHdrSize + 4))
		} else {
			attrSize += int(nlAlign(NlAttrHdrSize + 16))
		}
	}
	if gateway != nil {
		if family == AF_INET {
			attrSize += int(nlAlign(NlAttrHdrSize + 4))
		} else {
			attrSize += int(nlAlign(NlAttrHdrSize + 16))
		}
	}
	if oif != 0 {
		attrSize += int(nlAlign(NlAttrHdrSize + 4))
	}

	totalLen := NlMsgHdrSize + RtMsgSize + attrSize
	msg := make([]byte, totalLen)

	// Netlink header
	binary.LittleEndian.PutUint32(msg[0:4], uint32(totalLen))
	binary.LittleEndian.PutUint16(msg[4:6], msgType)
	binary.LittleEndian.PutUint16(msg[6:8], 0)   // flags
	binary.LittleEndian.PutUint32(msg[8:12], 0)  // seq
	binary.LittleEndian.PutUint32(msg[12:16], 0) // pid

	// Route message
	msg[NlMsgHdrSize+0] = family
	msg[NlMsgHdrSize+1] = dstLen
	msg[NlMsgHdrSize+2] = 0 // src_len
	msg[NlMsgHdrSize+3] = 0 // tos
	msg[NlMsgHdrSize+4] = table
	msg[NlMsgHdrSize+5] = protocol
	msg[NlMsgHdrSize+6] = scope
	msg[NlMsgHdrSize+7] = 1                                               // type (RTN_UNICAST)
	binary.LittleEndian.PutUint32(msg[NlMsgHdrSize+8:NlMsgHdrSize+12], 0) // flags

	// Attributes
	offset := NlMsgHdrSize + RtMsgSize

	// RTA_DST
	if dst != nil {
		var ipBytes []byte
		if family == AF_INET {
			ipBytes = dst.To4()
		} else {
			ipBytes = dst.To16()
		}
		attrLen := NlAttrHdrSize + len(ipBytes)
		binary.LittleEndian.PutUint16(msg[offset:offset+2], uint16(attrLen))
		binary.LittleEndian.PutUint16(msg[offset+2:offset+4], RTA_DST)
		copy(msg[offset+4:], ipBytes)
		offset += int(nlAlign(uint32(attrLen)))
	}

	// RTA_GATEWAY
	if gateway != nil {
		var ipBytes []byte
		if family == AF_INET {
			ipBytes = gateway.To4()
		} else {
			ipBytes = gateway.To16()
		}
		attrLen := NlAttrHdrSize + len(ipBytes)
		binary.LittleEndian.PutUint16(msg[offset:offset+2], uint16(attrLen))
		binary.LittleEndian.PutUint16(msg[offset+2:offset+4], RTA_GATEWAY)
		copy(msg[offset+4:], ipBytes)
		offset += int(nlAlign(uint32(attrLen)))
	}

	// RTA_OIF
	if oif != 0 {
		attrLen := NlAttrHdrSize + 4
		binary.LittleEndian.PutUint16(msg[offset:offset+2], uint16(attrLen))
		binary.LittleEndian.PutUint16(msg[offset+2:offset+4], RTA_OIF)
		binary.LittleEndian.PutUint32(msg[offset+4:offset+8], oif)
	}

	return msg
}

func TestDecoder_IPv4Route(t *testing.T) {
	// 构建测试消息：RTM_NEWROUTE 192.168.1.0/24 via 10.0.0.1 dev 3
	nlMsg := buildNetlinkRouteMsg(
		RTM_NEWROUTE,
		AF_INET,
		24,  // prefix len
		254, // main table
		route.RTPROT_STATIC,
		route.RT_SCOPE_UNIVERSE,
		net.ParseIP("192.168.1.0"),
		net.ParseIP("10.0.0.1"),
		3, // ifindex
	)

	fpmMsg := buildFPMMessage(nlMsg)
	decoder := NewDecoder(bytes.NewReader(fpmMsg))

	update, err := decoder.Decode()
	if err != nil {
		t.Fatalf("Decode failed: %v", err)
	}

	// 验证结果
	if update.Op != route.OpAdd {
		t.Errorf("Op: got %v, want OpAdd", update.Op)
	}
	if update.Family != AF_INET {
		t.Errorf("Family: got %d, want %d", update.Family, AF_INET)
	}
	if update.PrefixLen != 24 {
		t.Errorf("PrefixLen: got %d, want 24", update.PrefixLen)
	}
	if !update.Prefix.Equal(net.ParseIP("192.168.1.0")) {
		t.Errorf("Prefix: got %v, want 192.168.1.0", update.Prefix)
	}
	if update.TableID != 254 {
		t.Errorf("TableID: got %d, want 254", update.TableID)
	}
	if update.Protocol != route.RTPROT_STATIC {
		t.Errorf("Protocol: got %d, want RTPROT_STATIC", update.Protocol)
	}
	if update.NextHopCount() != 1 {
		t.Fatalf("NextHops: got %d, want 1", update.NextHopCount())
	}
	nh, ok := update.FirstNextHop()
	if !ok {
		t.Fatalf("FirstNextHop missing")
	}
	if !nh.IP.Equal(net.ParseIP("10.0.0.1")) {
		t.Errorf("NextHop IP: got %v, want 10.0.0.1", nh.IP)
	}
	if nh.IfIndex != 3 {
		t.Errorf("NextHop IfIndex: got %d, want 3", nh.IfIndex)
	}
}

func TestDecoder_DeleteRoute(t *testing.T) {
	nlMsg := buildNetlinkRouteMsg(
		RTM_DELROUTE,
		AF_INET,
		24,
		254,
		route.RTPROT_BGP,
		route.RT_SCOPE_UNIVERSE,
		net.ParseIP("10.0.0.0"),
		nil,
		0,
	)

	fpmMsg := buildFPMMessage(nlMsg)
	decoder := NewDecoder(bytes.NewReader(fpmMsg))

	update, err := decoder.Decode()
	if err != nil {
		t.Fatalf("Decode failed: %v", err)
	}

	if update.Op != route.OpDelete {
		t.Errorf("Op: got %v, want OpDelete", update.Op)
	}
	if update.Protocol != route.RTPROT_BGP {
		t.Errorf("Protocol: got %d, want RTPROT_BGP", update.Protocol)
	}
}

func TestDecoder_DefaultRoute(t *testing.T) {
	nlMsg := buildNetlinkRouteMsg(
		RTM_NEWROUTE,
		AF_INET,
		0, // default route
		254,
		route.RTPROT_STATIC,
		route.RT_SCOPE_UNIVERSE,
		nil, // no dst for default
		net.ParseIP("192.168.1.1"),
		2,
	)

	fpmMsg := buildFPMMessage(nlMsg)
	decoder := NewDecoder(bytes.NewReader(fpmMsg))

	update, err := decoder.Decode()
	if err != nil {
		t.Fatalf("Decode failed: %v", err)
	}

	if update.PrefixLen != 0 {
		t.Errorf("PrefixLen: got %d, want 0", update.PrefixLen)
	}
	if !update.IsDefault() {
		t.Error("expected IsDefault() to be true")
	}
}

func TestDecoder_InvalidVersion(t *testing.T) {
	msg := []byte{
		2,    // invalid version
		1,    // type
		0, 4, // length
	}

	decoder := NewDecoder(bytes.NewReader(msg))
	_, err := decoder.Decode()

	if err == nil {
		t.Error("expected error for invalid version")
	}
}

func TestDecoder_InvalidType(t *testing.T) {
	msg := []byte{
		1,    // version
		99,   // invalid type
		0, 4, // length
	}

	decoder := NewDecoder(bytes.NewReader(msg))
	_, err := decoder.Decode()

	if err == nil {
		t.Error("expected error for invalid type")
	}
}

type noopRouteHandler struct{}

func (noopRouteHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	return nil
}

type recordingRouteHandler struct {
	mu      sync.Mutex
	updates []uint32
}

func (r *recordingRouteHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	r.mu.Lock()
	r.updates = append(r.updates, update.TableID)
	r.mu.Unlock()
	return nil
}

func (r *recordingRouteHandler) snapshot() []uint32 {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]uint32, len(r.updates))
	copy(out, r.updates)
	return out
}

type inlineRecordingRouteHandler struct {
	mu          sync.Mutex
	inlineCalls int
	ptrCalls    int
	valueCalls  int
	tableIDs    []uint32
}

func (h *inlineRecordingRouteHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.valueCalls++
	h.tableIDs = append(h.tableIDs, update.TableID)
	return nil
}

func (h *inlineRecordingRouteHandler) HandleRoutePtr(cookie netns.Cookie, update *route.Update) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.ptrCalls++
	if update != nil {
		h.tableIDs = append(h.tableIDs, update.TableID)
	}
	return nil
}

func (h *inlineRecordingRouteHandler) HandleRouteInline(cookie netns.Cookie, update *route.Update) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.inlineCalls++
	if update != nil {
		h.tableIDs = append(h.tableIDs, update.TableID)
	}
	return nil
}

func (h *inlineRecordingRouteHandler) snapshot() (inlineCalls, ptrCalls, valueCalls int, tableIDs []uint32) {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]uint32, len(h.tableIDs))
	copy(out, h.tableIDs)
	return h.inlineCalls, h.ptrCalls, h.valueCalls, out
}

type boundRecordingRouteHandler struct {
	mu          sync.Mutex
	bindCalls   int
	inlineCalls int
	boundCalls  int
	tableIDs    []uint32
}

type boundRecordingHandle struct {
	parent *boundRecordingRouteHandler
}

func (h *boundRecordingRouteHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	return nil
}

func (h *boundRecordingRouteHandler) HandleRouteInline(cookie netns.Cookie, update *route.Update) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.inlineCalls++
	if update != nil {
		h.tableIDs = append(h.tableIDs, update.TableID)
	}
	return nil
}

func (h *boundRecordingRouteHandler) BindRoute(cookie netns.Cookie, tableID uint32) BoundRouteHandler {
	h.mu.Lock()
	h.bindCalls++
	h.mu.Unlock()
	return &boundRecordingHandle{parent: h}
}

func (h *boundRecordingHandle) Handle(update route.Update) error {
	h.parent.mu.Lock()
	defer h.parent.mu.Unlock()
	h.parent.boundCalls++
	h.parent.tableIDs = append(h.parent.tableIDs, update.TableID)
	return nil
}

func (h *boundRecordingHandle) HandlePtr(update *route.Update) error {
	if update == nil {
		return nil
	}
	h.parent.mu.Lock()
	defer h.parent.mu.Unlock()
	h.parent.boundCalls++
	h.parent.tableIDs = append(h.parent.tableIDs, update.TableID)
	return nil
}

func (h *boundRecordingRouteHandler) snapshot() (bindCalls, inlineCalls, boundCalls int, tableIDs []uint32) {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]uint32, len(h.tableIDs))
	copy(out, h.tableIDs)
	return h.bindCalls, h.inlineCalls, h.boundCalls, out
}

type shardInlineTestHandler struct {
	mu          sync.Mutex
	ptrCalls    int
	valueCalls  int
	directCalls int
	tableIDs    []uint32
}

type inlineCleanupTestHandler struct {
	mu           sync.Mutex
	cleanupCalls int
	resetCalls   int
	hasState     bool
}

func (h *inlineCleanupTestHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	return nil
}

func (h *inlineCleanupTestHandler) CleanupCookie(cookie netns.Cookie) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.cleanupCalls++
	return nil
}

func (h *inlineCleanupTestHandler) HasCookieState(cookie netns.Cookie) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.hasState
}

func (h *inlineCleanupTestHandler) NewShardRuntime(cookie netns.Cookie, tableID uint32) (RouteHandler, func(route.Update) error, func(*route.Update) error, func()) {
	reset := func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		h.resetCalls++
	}
	return h, nil, nil, reset
}

func (h *inlineCleanupTestHandler) snapshot() (cleanupCalls, resetCalls int) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.cleanupCalls, h.resetCalls
}

func (h *shardInlineTestHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.valueCalls++
	h.tableIDs = append(h.tableIDs, update.TableID)
	return nil
}

func (h *shardInlineTestHandler) HandleRoutePtr(cookie netns.Cookie, update *route.Update) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.ptrCalls++
	if update != nil {
		h.tableIDs = append(h.tableIDs, update.TableID)
	}
	return nil
}

func (h *shardInlineTestHandler) NewShardRuntime(cookie netns.Cookie, tableID uint32) (RouteHandler, func(route.Update) error, func(*route.Update) error, func()) {
	directPtr := func(update *route.Update) error {
		h.mu.Lock()
		defer h.mu.Unlock()
		h.directCalls++
		if update != nil {
			h.tableIDs = append(h.tableIDs, update.TableID)
		}
		return nil
	}
	return h, nil, directPtr, nil
}

func (h *shardInlineTestHandler) snapshot() (ptrCalls, valueCalls, directCalls int, tableIDs []uint32) {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]uint32, len(h.tableIDs))
	copy(out, h.tableIDs)
	return h.ptrCalls, h.valueCalls, h.directCalls, out
}

func TestShardedRouteHandlerWaitProcessedForShard(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_ = h.Run(ctx)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for (h.ctx == nil || len(h.executors) == 0) && time.Now().Before(deadline) {
		time.Sleep(1 * time.Millisecond)
	}
	if h.ctx == nil || len(h.executors) == 0 {
		t.Fatalf("handler executors were not initialized")
	}

	cookie := netns.Cookie(123)
	updA := route.Update{TableID: 100}
	updB := route.Update{TableID: 200}

	for i := 0; i < 3; i++ {
		if err := h.HandleRoute(cookie, updA); err != nil {
			t.Fatalf("HandleRoute table 100 failed: %v", err)
		}
	}
	for i := 0; i < 5; i++ {
		if err := h.HandleRoute(cookie, updB); err != nil {
			t.Fatalf("HandleRoute table 200 failed: %v", err)
		}
	}

	if !h.WaitProcessedForShard(cookie, 100, 8, 2*time.Second) {
		t.Fatalf("WaitProcessedForShard timed out")
	}

	if got := h.ProcessedCountForShard(cookie, 100); got != 8 {
		t.Fatalf("ProcessedCountForShard table 100 = %d, want 8", got)
	}
	if got := h.ProcessedCountForShard(cookie, 200); got != 8 {
		t.Fatalf("ProcessedCountForShard table 200 = %d, want 8", got)
	}
}

func TestShardedRouteHandlerSyncShard(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_ = h.Run(ctx)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for (h.ctx == nil || len(h.executors) == 0) && time.Now().Before(deadline) {
		time.Sleep(1 * time.Millisecond)
	}
	if h.ctx == nil || len(h.executors) == 0 {
		t.Fatalf("handler executors were not initialized")
	}

	cookie := netns.Cookie(456)
	upd := route.Update{TableID: 300}
	for i := 0; i < 7; i++ {
		if err := h.HandleRoute(cookie, upd); err != nil {
			t.Fatalf("HandleRoute failed: %v", err)
		}
	}
	if !h.SyncShard(cookie, upd.TableID, 2*time.Second) {
		t.Fatalf("SyncShard timed out")
	}
	if got := h.ProcessedCountForShard(cookie, upd.TableID); got != 7 {
		t.Fatalf("ProcessedCountForShard = %d, want 7", got)
	}
}

func TestWorkerInlineHandlePrefersInlineHandler(t *testing.T) {
	handler := &inlineRecordingRouteHandler{}
	worker := &Worker{
		cookie:       netns.Cookie(42),
		handler:      handler,
		inlineHandle: true,
		logger:       slog.New(slog.NewTextHandler(io.Discard, nil)),
	}

	worker.handleUpdate(context.Background(), route.Update{TableID: 254})

	inlineCalls, ptrCalls, valueCalls, tableIDs := handler.snapshot()
	if inlineCalls != 1 {
		t.Fatalf("inline calls = %d, want 1", inlineCalls)
	}
	if ptrCalls != 0 {
		t.Fatalf("ptr calls = %d, want 0", ptrCalls)
	}
	if valueCalls != 0 {
		t.Fatalf("value calls = %d, want 0", valueCalls)
	}
	if len(tableIDs) != 1 || tableIDs[0] != 254 {
		t.Fatalf("handled table IDs = %v, want [254]", tableIDs)
	}
	if got := worker.Stats().RoutesHandled; got != 1 {
		t.Fatalf("worker handled = %d, want 1", got)
	}
}

func TestWorkerInlineHandlePrefersBoundRouteBinder(t *testing.T) {
	handler := &boundRecordingRouteHandler{}
	worker := &Worker{
		cookie:       netns.Cookie(77),
		handler:      handler,
		inlineHandle: true,
		logger:       slog.New(slog.NewTextHandler(io.Discard, nil)),
	}

	worker.handleUpdate(context.Background(), route.Update{TableID: 254})
	worker.handleUpdate(context.Background(), route.Update{TableID: 254})

	bindCalls, inlineCalls, boundCalls, tableIDs := handler.snapshot()
	if bindCalls != 1 {
		t.Fatalf("bind calls = %d, want 1", bindCalls)
	}
	if inlineCalls != 0 {
		t.Fatalf("inline calls = %d, want 0", inlineCalls)
	}
	if boundCalls != 2 {
		t.Fatalf("bound calls = %d, want 2", boundCalls)
	}
	if len(tableIDs) != 2 || tableIDs[0] != 254 || tableIDs[1] != 254 {
		t.Fatalf("handled table IDs = %v, want [254 254]", tableIDs)
	}
	if got := worker.Stats().RoutesHandled; got != 2 {
		t.Fatalf("worker handled = %d, want 2", got)
	}
}

func TestShardedRouteHandlerInlineCleanupRunsResetWithoutExecutorDispatch(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	inner := &inlineCleanupTestHandler{}
	h := NewShardedRouteHandler(inner, 16, logger)
	h.SetInlineCleanup(true)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_ = h.Run(ctx)
	}()

	deadline := time.Now().Add(2 * time.Second)
	for h.ctx == nil && time.Now().Before(deadline) {
		time.Sleep(1 * time.Millisecond)
	}
	if h.ctx == nil {
		t.Fatalf("handler context was not initialized")
	}

	cookie := netns.Cookie(909)
	if err := h.HandleRouteInline(cookie, &route.Update{TableID: 254}); err != nil {
		t.Fatalf("HandleRouteInline failed: %v", err)
	}
	if err := h.CleanupCookie(cookie); err != nil {
		t.Fatalf("CleanupCookie failed: %v", err)
	}
	cleanupCalls, resetCalls := inner.snapshot()
	if cleanupCalls != 1 {
		t.Fatalf("cleanup calls = %d, want 1", cleanupCalls)
	}
	if resetCalls != 1 {
		t.Fatalf("reset calls = %d, want 1", resetCalls)
	}
}

func TestShardedRouteHandlerHasCookieStateDelegatesAndTracksRuntime(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	inner := &inlineCleanupTestHandler{}
	h := NewShardedRouteHandler(inner, 16, logger)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_ = h.Run(ctx)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for h.ctx == nil && time.Now().Before(deadline) {
		time.Sleep(1 * time.Millisecond)
	}
	if h.ctx == nil {
		t.Fatalf("handler context was not initialized")
	}

	cookie := netns.Cookie(1001)
	if h.HasCookieState(cookie) {
		t.Fatalf("HasCookieState = true before any state, want false")
	}

	inner.mu.Lock()
	inner.hasState = true
	inner.mu.Unlock()
	if !h.HasCookieState(cookie) {
		t.Fatalf("HasCookieState = false with inner state, want true")
	}

	inner.mu.Lock()
	inner.hasState = false
	inner.mu.Unlock()
	if err := h.HandleRouteInline(cookie, &route.Update{TableID: 254}); err != nil {
		t.Fatalf("HandleRouteInline failed: %v", err)
	}
	if !h.HasCookieState(cookie) {
		t.Fatalf("HasCookieState = false with shard runtime, want true")
	}
}

func TestShardedRouteHandlerInlineUsesDirectShardPtr(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	inner := &shardInlineTestHandler{}
	h := NewShardedRouteHandler(inner, 16, logger)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_ = h.Run(ctx)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for (h.ctx == nil || len(h.executors) == 0) && time.Now().Before(deadline) {
		time.Sleep(1 * time.Millisecond)
	}
	if h.ctx == nil || len(h.executors) == 0 {
		t.Fatalf("handler executors were not initialized")
	}

	update := &route.Update{TableID: 300}
	if err := h.HandleRouteInline(netns.Cookie(7), update); err != nil {
		t.Fatalf("HandleRouteInline failed: %v", err)
	}

	ptrCalls, valueCalls, directCalls, tableIDs := inner.snapshot()
	if directCalls != 1 {
		t.Fatalf("direct ptr calls = %d, want 1", directCalls)
	}
	if ptrCalls != 0 {
		t.Fatalf("ptr calls = %d, want 0", ptrCalls)
	}
	if valueCalls != 0 {
		t.Fatalf("value calls = %d, want 0", valueCalls)
	}
	if len(tableIDs) != 1 || tableIDs[0] != 300 {
		t.Fatalf("handled table IDs = %v, want [300]", tableIDs)
	}
	if got := h.ProcessedCountForShard(netns.Cookie(7), 300); got != 1 {
		t.Fatalf("processed count = %d, want 1", got)
	}
}

func TestShardedRouteHandlerBoundShardUsesDirectShardPtr(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	inner := &shardInlineTestHandler{}
	h := NewShardedRouteHandler(inner, 16, logger)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_ = h.Run(ctx)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for (h.ctx == nil || len(h.executors) == 0) && time.Now().Before(deadline) {
		time.Sleep(1 * time.Millisecond)
	}
	if h.ctx == nil || len(h.executors) == 0 {
		t.Fatalf("handler executors were not initialized")
	}

	bound := h.Bind(netns.Cookie(11), 300)
	update := &route.Update{TableID: 300}
	if err := bound.HandlePtr(update); err != nil {
		t.Fatalf("bound HandlePtr failed: %v", err)
	}

	ptrCalls, valueCalls, directCalls, tableIDs := inner.snapshot()
	if directCalls != 1 {
		t.Fatalf("direct ptr calls = %d, want 1", directCalls)
	}
	if ptrCalls != 0 {
		t.Fatalf("ptr calls = %d, want 0", ptrCalls)
	}
	if valueCalls != 0 {
		t.Fatalf("value calls = %d, want 0", valueCalls)
	}
	if len(tableIDs) != 1 || tableIDs[0] != 300 {
		t.Fatalf("handled table IDs = %v, want [300]", tableIDs)
	}
	if got := h.ProcessedCountForShard(netns.Cookie(11), 300); got != 1 {
		t.Fatalf("processed count = %d, want 1", got)
	}
}

func TestRouteExecutorSnapshotState(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:           1,
		IngressCapacity: 16,
		MailboxBatch:    4,
	}, h)

	upd := route.Update{TableID: 254}
	for i := 0; i < 3; i++ {
		ev := acquireExecutorEvent()
		ev.kind = executorEventRoute
		ev.cookie = netns.Cookie(101)
		ev.update = upd
		exec.acceptEvent(ev)
	}
	ev := acquireExecutorEvent()
	ev.kind = executorEventRoute
	ev.cookie = netns.Cookie(202)
	ev.update = upd
	exec.acceptEvent(ev)

	snap := exec.snapshotState(2)
	if snap.ActiveMailboxes != 2 {
		t.Fatalf("ActiveMailboxes = %d, want 2", snap.ActiveMailboxes)
	}
	if snap.TotalMailboxes != 2 {
		t.Fatalf("TotalMailboxes = %d, want 2", snap.TotalMailboxes)
	}
	if snap.PendingRoutes != 4 {
		t.Fatalf("PendingRoutes = %d, want 4", snap.PendingRoutes)
	}
	if snap.MaxPendingRoutes != 4 {
		t.Fatalf("MaxPendingRoutes = %d, want 4", snap.MaxPendingRoutes)
	}
	if snap.RouteEvents != 4 {
		t.Fatalf("RouteEvents = %d, want 4", snap.RouteEvents)
	}
	if snap.BatchEmptyPolls != 0 {
		t.Fatalf("BatchEmptyPolls = %d, want 0", snap.BatchEmptyPolls)
	}
	if snap.BatchMaxRoutes != 0 || snap.BatchExecNS != 0 || snap.BatchExecMaxNS != 0 || snap.BatchRequeues != 0 || snap.BatchCompletes != 0 {
		t.Fatalf("batch exec stats = max=%d total=%d max_ns=%d requeues=%d completes=%d, want all zero", snap.BatchMaxRoutes, snap.BatchExecNS, snap.BatchExecMaxNS, snap.BatchRequeues, snap.BatchCompletes)
	}
	if snap.IngressDrainCalls != 0 || snap.IngressDrainEmpty != 0 || snap.IngressDrainMaxEvents != 0 || snap.IngressDrainNS != 0 || snap.IngressDrainMaxNS != 0 {
		t.Fatalf("ingress drain stats = calls=%d empty=%d max_events=%d total_ns=%d max_ns=%d, want all zero", snap.IngressDrainCalls, snap.IngressDrainEmpty, snap.IngressDrainMaxEvents, snap.IngressDrainNS, snap.IngressDrainMaxNS)
	}
	if snap.LoopTurns != 0 || snap.WorkTurns != 0 || snap.IdleTurns != 0 || snap.DrainThenBatchTurns != 0 || snap.DrainOnlyTurns != 0 || snap.BatchOnlyTurns != 0 {
		t.Fatalf("loop turn stats = %+v, want all zero", snap)
	}
	if snap.SelectWakeups != 0 {
		t.Fatalf("SelectWakeups = %d, want 0", snap.SelectWakeups)
	}
	if snap.SelectWakeFollowWork != 0 || snap.SelectWakeFollowIdle != 0 {
		t.Fatalf("SelectWakeFollow stats = work=%d idle=%d, want 0/0", snap.SelectWakeFollowWork, snap.SelectWakeFollowIdle)
	}
	if len(snap.TopMailboxes) != 2 {
		t.Fatalf("TopMailboxes len = %d, want 2", len(snap.TopMailboxes))
	}
	if snap.TopMailboxes[0].Cookie != netns.Cookie(101) || snap.TopMailboxes[0].Pending != 3 {
		t.Fatalf("TopMailboxes[0] = %+v, want cookie 101 pending 3", snap.TopMailboxes[0])
	}
	if snap.TopMailboxes[1].Cookie != netns.Cookie(202) || snap.TopMailboxes[1].Pending != 1 {
		t.Fatalf("TopMailboxes[1] = %+v, want cookie 202 pending 1", snap.TopMailboxes[1])
	}

	if err := exec.handleReset(netns.Cookie(101)); err != nil {
		t.Fatalf("handleReset failed: %v", err)
	}
	snap = exec.snapshotState(2)
	if snap.PendingRoutes != 1 {
		t.Fatalf("PendingRoutes after reset = %d, want 1", snap.PendingRoutes)
	}
	if snap.DroppedRoutes != 3 {
		t.Fatalf("DroppedRoutes after reset = %d, want 3", snap.DroppedRoutes)
	}
	if snap.ActiveMailboxes != 1 {
		t.Fatalf("ActiveMailboxes after reset = %d, want 1", snap.ActiveMailboxes)
	}
	if len(snap.TopMailboxes) != 1 || snap.TopMailboxes[0].Cookie != netns.Cookie(202) {
		t.Fatalf("TopMailboxes after reset = %+v, want only cookie 202", snap.TopMailboxes)
	}

	exec.batchEmptyPolls = 7
	exec.batchMaxRoutes = 13
	exec.batchExecNS = 24680
	exec.batchExecMaxNS = 999
	exec.batchRequeues = 8
	exec.batchCompletes = 5
	exec.ingressDrainCalls = 17
	exec.ingressDrainEmpty = 4
	exec.ingressDrainMaxEvents = 64
	exec.ingressDrainNS = 54321
	exec.ingressDrainMaxNS = 222
	exec.loopTurns = 101
	exec.workTurns = 77
	exec.idleTurns = 19
	exec.drainThenBatchTurns = 33
	exec.drainOnlyTurns = 21
	exec.batchOnlyTurns = 23
	exec.selectWakeups = 11
	exec.selectWakeIngress = 5
	exec.selectWakeSnapshot = 2
	exec.selectWakeReclaim = 3
	exec.selectWakeContext = 1
	exec.selectWakeFollowWork = 9
	exec.selectWakeFollowIdle = 2
	exec.selectWaitNS = 12345
	exec.selectWaitMaxNS = 678

	snap = exec.snapshotState(0)
	if snap.BatchEmptyPolls != 7 {
		t.Fatalf("BatchEmptyPolls = %d, want 7", snap.BatchEmptyPolls)
	}
	if snap.BatchMaxRoutes != 13 || snap.BatchExecNS != 24680 || snap.BatchExecMaxNS != 999 || snap.BatchRequeues != 8 || snap.BatchCompletes != 5 {
		t.Fatalf("batch exec stats = %+v", snap)
	}
	if snap.IngressDrainCalls != 17 || snap.IngressDrainEmpty != 4 || snap.IngressDrainMaxEvents != 64 || snap.IngressDrainNS != 54321 || snap.IngressDrainMaxNS != 222 {
		t.Fatalf("ingress drain stats = %+v", snap)
	}
	if snap.LoopTurns != 101 || snap.WorkTurns != 77 || snap.IdleTurns != 19 || snap.DrainThenBatchTurns != 33 || snap.DrainOnlyTurns != 21 || snap.BatchOnlyTurns != 23 {
		t.Fatalf("loop turn stats = %+v", snap)
	}
	if snap.SelectWakeups != 11 || snap.SelectWakeIngress != 5 || snap.SelectWakeSnapshot != 2 || snap.SelectWakeReclaim != 3 || snap.SelectWakeContext != 1 {
		t.Fatalf("select wake counters = %+v", snap)
	}
	if snap.SelectWakeFollowWork != 9 || snap.SelectWakeFollowIdle != 2 {
		t.Fatalf("select wake follow counters = %+v", snap)
	}
	if snap.SelectWaitNS != 12345 || snap.SelectWaitMaxNS != 678 {
		t.Fatalf("select wait stats = wait=%d max=%d, want 12345/678", snap.SelectWaitNS, snap.SelectWaitMaxNS)
	}
}

func TestRouteExecutorRecordLoopTurn(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:           1,
		IngressCapacity: 16,
		MailboxBatch:    4,
	}, h)

	exec.recordSelectWake(time.Time{}, &exec.selectWakeIngress)
	exec.recordLoopTurn(3, 2, false)

	exec.recordSelectWake(time.Time{}, &exec.selectWakeSnapshot)
	exec.recordLoopTurn(0, 0, true)

	exec.recordSelectWake(time.Time{}, &exec.selectWakeReclaim)
	exec.recordLoopTurn(0, 0, false)
	if !exec.selectWakePending {
		t.Fatalf("selectWakePending cleared after non-work non-blocked turn")
	}
	exec.recordLoopTurn(0, 1, false)

	if exec.loopTurns != 4 {
		t.Fatalf("loopTurns = %d, want 4", exec.loopTurns)
	}
	if exec.workTurns != 2 {
		t.Fatalf("workTurns = %d, want 2", exec.workTurns)
	}
	if exec.idleTurns != 1 {
		t.Fatalf("idleTurns = %d, want 1", exec.idleTurns)
	}
	if exec.drainThenBatchTurns != 1 || exec.drainOnlyTurns != 0 || exec.batchOnlyTurns != 1 {
		t.Fatalf("turn mix = drain+batch=%d drain-only=%d batch-only=%d, want 1/0/1", exec.drainThenBatchTurns, exec.drainOnlyTurns, exec.batchOnlyTurns)
	}
	if exec.selectWakeups != 3 || exec.selectWakeIngress != 1 || exec.selectWakeSnapshot != 1 || exec.selectWakeReclaim != 1 {
		t.Fatalf("select wake counters = ingress=%d snapshot=%d reclaim=%d total=%d", exec.selectWakeIngress, exec.selectWakeSnapshot, exec.selectWakeReclaim, exec.selectWakeups)
	}
	if exec.selectWakeFollowWork != 2 || exec.selectWakeFollowIdle != 1 {
		t.Fatalf("select wake follow counters = work=%d idle=%d, want 2/1", exec.selectWakeFollowWork, exec.selectWakeFollowIdle)
	}
	if exec.selectWakePending {
		t.Fatalf("selectWakePending left set after follow-up turn")
	}
}

func TestRouteExecutorCurrentIngressDrainLimit(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:              1,
		IngressCapacity:    64,
		MailboxBatch:       8,
		IngressDrainBudget: 32,
	}, h)

	if got := exec.currentIngressDrainLimit(); got != 32 {
		t.Fatalf("currentIngressDrainLimit() without active mailboxes = %d, want 32", got)
	}

	for i := 0; i < 32; i++ {
		exec.ingress <- acquireExecutorEvent()
	}
	if got := exec.currentIngressDrainLimit(); got != 64 {
		t.Fatalf("currentIngressDrainLimit() with cold deep ingress backlog = %d, want 64", got)
	}
	for i := 0; i < 32; i++ {
		releaseExecutorEvent(<-exec.ingress)
	}

	exec.activeMailboxCount = 1
	if got := exec.currentIngressDrainLimit(); got != 1 {
		t.Fatalf("currentIngressDrainLimit() with active mailbox and empty ingress = %d, want 1", got)
	}

	for i := 0; i < 8; i++ {
		exec.ingress <- acquireExecutorEvent()
	}
	if got := exec.currentIngressDrainLimit(); got != 4 {
		t.Fatalf("currentIngressDrainLimit() with moderate ingress backlog = %d, want 4", got)
	}

	for i := 8; i < 32; i++ {
		exec.ingress <- acquireExecutorEvent()
	}
	if got := exec.currentIngressDrainLimit(); got != 16 {
		t.Fatalf("currentIngressDrainLimit() with deep ingress backlog = %d, want 16", got)
	}
}

func TestRouteExecutorCurrentMailboxRunLimit(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:           1,
		IngressCapacity: 16,
		MailboxBatch:    8,
	}, h)

	mb := &routeMailbox{}
	for i := 0; i < 40; i++ {
		mb.push(acquireExecutorEvent())
	}

	exec.activeMailboxCount = 3
	if got := exec.currentMailboxRunLimit(mb); got != 8 {
		t.Fatalf("currentMailboxRunLimit() with 3 active mailboxes = %d, want 8", got)
	}

	exec.activeMailboxCount = 2
	if got := exec.currentMailboxRunLimit(mb); got != 16 {
		t.Fatalf("currentMailboxRunLimit() with 2 active mailboxes = %d, want 16", got)
	}

	exec.activeMailboxCount = 1
	if got := exec.currentMailboxRunLimit(mb); got != 32 {
		t.Fatalf("currentMailboxRunLimit() with 1 active mailbox = %d, want 32", got)
	}

	mb = &routeMailbox{}
	for i := 0; i < 6; i++ {
		mb.push(acquireExecutorEvent())
	}
	if got := exec.currentMailboxRunLimit(mb); got != 6 {
		t.Fatalf("currentMailboxRunLimit() should respect pending size, got %d want 6", got)
	}
}

func TestRouteMailboxReadyLatchCoalescesSignals(t *testing.T) {
	mb := &routeMailbox{}
	if !mb.ready.CompareAndSwap(0, 1) {
		t.Fatalf("first ready latch CAS failed")
	}
	ev1 := acquireExecutorEvent()
	ev1.kind = executorEventRoute
	mb.pushRemote(ev1)
	ev2 := acquireExecutorEvent()
	ev2.kind = executorEventRoute
	mb.pushRemote(ev2)
	if mb.ready.CompareAndSwap(0, 1) {
		t.Fatalf("second ready latch CAS succeeded while mailbox already ready")
	}
	if got := mb.remoteSize.Load(); got != 2 {
		t.Fatalf("remoteSize = %d, want 2", got)
	}
	head := mb.swapRemote()
	for head != nil {
		next := head.next
		releaseExecutorEvent(head)
		head = next
	}
}

func TestRouteExecutorAcceptMailboxReadyPreservesFIFO(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:           1,
		IngressCapacity: 16,
		MailboxBatch:    4,
	}, h)
	mb := exec.getOrCreateMailbox(netns.Cookie(101))
	mb.ready.Store(1)
	for _, tableID := range []uint32{1, 2, 3} {
		ev := acquireExecutorEvent()
		ev.kind = executorEventRoute
		ev.cookie = mb.cookie
		ev.update = route.Update{TableID: tableID}
		mb.pushRemote(ev)
		exec.pendingRoutes.Add(1)
	}
	exec.updateMaxPendingRoutes()

	token := acquireExecutorEvent()
	token.kind = executorEventMailboxReady
	token.cookie = mb.cookie
	token.mailbox = mb
	if got := exec.acceptEvent(token); got != 3 {
		t.Fatalf("acceptEvent(mailbox ready) = %d, want 3", got)
	}
	if exec.routeEvents != 3 {
		t.Fatalf("routeEvents = %d, want 3", exec.routeEvents)
	}
	var got []uint32
	for {
		ev, ok := mb.pop()
		if !ok {
			break
		}
		got = append(got, ev.update.TableID)
		releaseExecutorEvent(ev)
	}
	want := []uint32{1, 2, 3}
	for i := range want {
		if i >= len(got) || got[i] != want[i] {
			t.Fatalf("mailbox FIFO order = %v, want %v", got, want)
		}
	}
}

func TestRouteExecutorHandleResetDropsRemoteMailbox(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:           1,
		IngressCapacity: 16,
		MailboxBatch:    4,
	}, h)
	cookie := netns.Cookie(303)
	shard := h.getOrCreateShard(shardKey{cookie: cookie}, 254)
	mb := h.getOrCreateMailbox(exec, shard, cookie)

	local := acquireExecutorEvent()
	local.kind = executorEventRoute
	local.cookie = cookie
	local.update = route.Update{TableID: 254}
	exec.acceptEvent(local)

	for i := 0; i < 2; i++ {
		ev := acquireExecutorEvent()
		ev.kind = executorEventRoute
		ev.cookie = cookie
		ev.update = route.Update{TableID: 300 + uint32(i)}
		mb.pushRemote(ev)
		exec.pendingRoutes.Add(1)
	}
	exec.updateMaxPendingRoutes()

	if err := exec.handleReset(cookie); err != nil {
		t.Fatalf("handleReset failed: %v", err)
	}
	if got := exec.pendingRoutes.Load(); got != 0 {
		t.Fatalf("pendingRoutes after reset = %d, want 0", got)
	}
	if exec.droppedRoutes != 3 {
		t.Fatalf("droppedRoutes after reset = %d, want 3", exec.droppedRoutes)
	}
	if got := mb.pending(); got != 0 {
		t.Fatalf("local mailbox pending after reset = %d, want 0", got)
	}
	if got := mb.remoteSize.Load(); got != 0 {
		t.Fatalf("remote mailbox pending after reset = %d, want 0", got)
	}
	if got := mb.ready.Load(); got != 0 {
		t.Fatalf("mailbox ready after reset = %d, want 0", got)
	}
}

func TestRouteExecutorTryDeactivateMailboxRequeuesRemoteRefill(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:           1,
		IngressCapacity: 16,
		MailboxBatch:    4,
	}, h)
	cookie := netns.Cookie(505)
	mb := exec.getOrCreateMailbox(cookie)
	mb.active = true
	mb.ready.Store(1)
	exec.activeMailboxCount = 1

	ev := acquireExecutorEvent()
	ev.kind = executorEventRoute
	ev.cookie = cookie
	ev.update = route.Update{TableID: 1}
	mb.pushRemote(ev)
	exec.pendingRoutes.Add(1)
	exec.updateMaxPendingRoutes()

	if done := exec.tryDeactivateMailbox(mb); done {
		t.Fatalf("tryDeactivateMailbox() reported completion with remote refill pending")
	}
	if !mb.active {
		t.Fatalf("mailbox became inactive after remote refill")
	}
	if exec.active.pending() != 1 {
		t.Fatalf("active queue size = %d, want 1", exec.active.pending())
	}
	if got := mb.pending(); got != 1 {
		t.Fatalf("local mailbox pending after refill = %d, want 1", got)
	}
}

func TestRouteExecutorTryDeactivateMailboxSchedulesRefillDespiteLostReadyCAS(t *testing.T) {
	// Regression test for a lost-wakeup race between tryDeactivateMailbox
	// (executor goroutine) and HandleRoute's mb.ready CAS(0,1) (producer
	// goroutine). The race is inside a single call to
	// tryDeactivateMailbox, between mb.ready.Store(0) and the following
	// moveRemoteToLocal check, so it cannot be constructed by driving the
	// function from the outside across two separate calls. Use the
	// test-only seam testHookAfterMailboxReadyReset to deterministically
	// inject the racing producer's pushRemote + winning ready CAS into
	// that exact window.
	//
	// Before the fix, losing the ready CAS in that second check caused
	// tryDeactivateMailbox to fall through to `return true` ("deactivated
	// successfully") while leaving the drained update sitting in
	// mb.queue with active=false and no entry in e.active: permanently
	// orphaned, because ready is now stuck at 1 and no future producer's
	// CAS(0,1) will ever succeed for this mailbox again.
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := NewShardedRouteHandler(noopRouteHandler{}, 16, logger)
	exec := newRouteExecutor(0, ExecutorConfig{
		Count:           1,
		IngressCapacity: 16,
		MailboxBatch:    4,
	}, h)
	cookie := netns.Cookie(909)
	mb := exec.getOrCreateMailbox(cookie)
	mb.active = true
	mb.ready.Store(1)
	exec.activeMailboxCount = 1

	testHookAfterMailboxReadyReset = func(hookMB *routeMailbox) {
		// Runs right after tryDeactivateMailbox has just done
		// mb.ready.Store(0), before its own moveRemoteToLocal check.
		// Simulate a producer that observes ready==0 here and wins the
		// CAS for itself, believing it is now responsible for getting
		// this mailbox scheduled.
		if !hookMB.ready.CompareAndSwap(0, 1) {
			t.Fatalf("hook: expected to win the ready CAS as the simulated producer")
		}
		ev := acquireExecutorEvent()
		ev.kind = executorEventRoute
		ev.cookie = cookie
		ev.update = route.Update{TableID: 42}
		hookMB.pushRemote(ev)
		exec.pendingRoutes.Add(1)
		exec.updateMaxPendingRoutes()
	}
	defer func() { testHookAfterMailboxReadyReset = nil }()

	if done := exec.tryDeactivateMailbox(mb); done {
		t.Fatalf("tryDeactivateMailbox() reported completion despite draining real pending work (lost ready CAS)")
	}
	if !mb.active {
		t.Fatalf("mailbox left inactive after draining pending work, orphaning it")
	}
	if exec.active.pending() != 1 {
		t.Fatalf("active queue size = %d, want 1 (mailbox must be scheduled)", exec.active.pending())
	}
	if got := mb.pending(); got != 1 {
		t.Fatalf("local mailbox pending = %d, want 1", got)
	}
}

func TestShardedRouteHandlerPreservesSameCookieOrderWithMailboxReadyPath(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	recorder := &recordingRouteHandler{}
	h := NewShardedRouteHandler(recorder, 16, logger)
	h.ConfigureExecutors(ExecutorConfig{
		Count:              1,
		IngressCapacity:    16,
		MailboxBatch:       2,
		IngressDrainBudget: 8,
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		_ = h.Run(ctx)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for (h.ctx == nil || len(h.executors) == 0) && time.Now().Before(deadline) {
		time.Sleep(1 * time.Millisecond)
	}
	if h.ctx == nil || len(h.executors) == 0 {
		t.Fatalf("handler executors were not initialized")
	}

	cookie := netns.Cookie(404)
	for _, tableID := range []uint32{11, 12, 13, 14, 15, 16} {
		if err := h.HandleRoute(cookie, route.Update{TableID: tableID}); err != nil {
			t.Fatalf("HandleRoute(%d) failed: %v", tableID, err)
		}
	}
	if !h.WaitProcessedForShard(cookie, 16, 6, 2*time.Second) {
		t.Fatalf("WaitProcessedForShard timed out")
	}
	if got := recorder.snapshot(); len(got) != 6 {
		t.Fatalf("recorded updates len = %d, want 6", len(got))
	} else {
		want := []uint32{11, 12, 13, 14, 15, 16}
		for i := range want {
			if got[i] != want[i] {
				t.Fatalf("same-cookie order = %v, want %v", got, want)
			}
		}
	}
}

func TestNetlinkParser_ParseAttrs(t *testing.T) {
	parser := NewNetlinkParser()

	// 测试 RTA_TABLE 大于 255 的情况
	update := route.Update{Family: AF_INET}

	// 构建 RTA_TABLE 属性（值为 1000）
	attrData := make([]byte, 8)
	binary.LittleEndian.PutUint16(attrData[0:2], 8) // len
	binary.LittleEndian.PutUint16(attrData[2:4], RTA_TABLE)
	binary.LittleEndian.PutUint32(attrData[4:8], 1000)

	err := parser.parseAttrs(attrData, &update)
	if err != nil {
		t.Fatalf("parseAttrs failed: %v", err)
	}

	if update.TableID != 1000 {
		t.Errorf("TableID: got %d, want 1000", update.TableID)
	}
}
