package fpm

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

type CanarySnapshot struct {
	Enabled                        bool               `json:"enabled"`
	Prefix                         string             `json:"prefix"`
	Family                         int                `json:"family"`
	TableID                        uint32             `json:"table_id"`
	RequireTable                   bool               `json:"require_table"`
	ScopeCookie                    uint64             `json:"scope_cookie,omitempty"`
	Protocols                      []int              `json:"protocols"`
	TriggerStartNS                 int64              `json:"trigger_start_ns"`
	ReceiveFirstNS                 int64              `json:"receive_first_ns"`
	ReceiveLastNS                  int64              `json:"receive_last_ns"`
	HandleStartFirstNS             int64              `json:"handle_start_first_ns"`
	HandleStartLastNS              int64              `json:"handle_start_last_ns"`
	HandleDoneFirstNS              int64              `json:"handle_done_first_ns"`
	HandleDoneLastNS               int64              `json:"handle_done_last_ns"`
	ReceiveAfterTriggerFirstNS     int64              `json:"receive_after_trigger_first_ns"`
	HandleStartAfterTriggerFirstNS int64              `json:"handle_start_after_trigger_first_ns"`
	HandleDoneAfterTriggerFirstNS  int64              `json:"handle_done_after_trigger_first_ns"`
	ReceiveCount                   uint64             `json:"receive_count"`
	HandleCount                    uint64             `json:"handle_count"`
	ReceiveAfterTriggerCount       uint64             `json:"receive_after_trigger_count"`
	HandleAfterTriggerCount        uint64             `json:"handle_after_trigger_count"`
	UpdateTrace                    []CanaryTraceEvent `json:"update_trace,omitempty"`
}

type CanaryTraceEvent struct {
	Event          string `json:"event"`
	TSNS           int64  `json:"ts_ns"`
	Cookie         uint64 `json:"cookie"`
	Op             string `json:"op"`
	Protocol       int    `json:"protocol"`
	Scope          int    `json:"scope"`
	TableID        uint32 `json:"table_id"`
	Priority       uint32 `json:"priority"`
	NextHopCount   int    `json:"next_hop_count"`
	FirstNHIfIndex uint32 `json:"first_nh_ifindex"`
	FirstNHIP      string `json:"first_nh_ip,omitempty"`
}

type CanaryMonitor struct {
	mu            sync.RWMutex
	traceMu       sync.Mutex
	enabled       bool
	enabledFast   atomic.Bool
	prefix        net.IP
	prefixLen     uint8
	family        int
	tableID       uint32
	requireTable  bool
	scopeCookie   netns.Cookie
	requireCookie bool
	protocolSet   map[int]struct{}

	triggerStartNS                 atomic.Int64
	receiveFirstNS                 atomic.Int64
	receiveLastNS                  atomic.Int64
	handleStartFirstNS             atomic.Int64
	handleStartLastNS              atomic.Int64
	handleDoneFirstNS              atomic.Int64
	handleDoneLastNS               atomic.Int64
	receiveCount                   atomic.Uint64
	handleCount                    atomic.Uint64
	receiveAfterTriggerFirstNS     atomic.Int64
	handleStartAfterTriggerFirstNS atomic.Int64
	handleDoneAfterTriggerFirstNS  atomic.Int64
	receiveAfterTriggerCount       atomic.Uint64
	handleAfterTriggerCount        atomic.Uint64
	trace                          []CanaryTraceEvent
	debugPostTriggerEvents         atomic.Uint64
}

const canaryTraceLimit = 4096
const canaryDebugEventLimit = 256

var canaryDebugState struct {
	once      sync.Once
	enabled   bool
	apiURL    string
	sessionID string
	client    *http.Client
}

func loadCanaryDebugState() {
	canaryDebugState.once.Do(func() {
		canaryDebugState.apiURL = "http://127.0.0.1:7777/event"
		canaryDebugState.sessionID = "fibypass-lr-regression"
		if content, err := os.ReadFile(".dbg/fibypass-lr-regression.env"); err == nil {
			for _, line := range strings.Split(string(content), "\n") {
				if value, ok := strings.CutPrefix(line, "DEBUG_SERVER_URL="); ok {
					canaryDebugState.apiURL = strings.TrimSpace(value)
				} else if value, ok := strings.CutPrefix(line, "DEBUG_SESSION_ID="); ok {
					canaryDebugState.sessionID = strings.TrimSpace(value)
				}
			}
		}
		canaryDebugState.client = &http.Client{Timeout: 300 * time.Millisecond}
		canaryDebugState.enabled = canaryDebugState.apiURL != "" && canaryDebugState.sessionID != ""
	})
}

func reportCanaryDebug(hypothesisID, msg string, data map[string]any) {
	loadCanaryDebugState()
	if !canaryDebugState.enabled {
		return
	}
	payload, err := json.Marshal(map[string]any{
		"sessionId":    canaryDebugState.sessionID,
		"runId":        "pre-fix",
		"hypothesisId": hypothesisID,
		"location":     "internal/fpm/canary.go",
		"msg":          msg,
		"data":         data,
		"ts":           time.Now().UnixMilli(),
	})
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, canaryDebugState.apiURL, bytes.NewReader(payload))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := canaryDebugState.client.Do(req)
	if err == nil && resp != nil {
		_ = resp.Body.Close()
	}
}

func NewCanaryMonitor() *CanaryMonitor {
	return &CanaryMonitor{}
}

func (m *CanaryMonitor) Configure(prefix *net.IPNet, family int, tableID uint32, requireTable bool, protocols []int, scopeCookie netns.Cookie, requireCookie bool) {
	if prefix == nil {
		m.Disable()
		return
	}
	ones, _ := prefix.Mask.Size()
	ip := prefix.IP.Mask(prefix.Mask)
	if family == 0 {
		if ip.To4() != nil {
			family = route.AF_INET
		} else {
			family = route.AF_INET6
		}
	}
	if family == route.AF_INET {
		ip = ip.To4()
	}
	protoSet := make(map[int]struct{}, len(protocols))
	for _, proto := range protocols {
		protoSet[proto] = struct{}{}
	}
	m.mu.Lock()
	m.enabled = true
	m.prefix = append(net.IP(nil), ip...)
	m.prefixLen = uint8(ones)
	m.family = family
	m.tableID = tableID
	m.requireTable = requireTable
	m.scopeCookie = scopeCookie
	m.requireCookie = requireCookie
	m.protocolSet = protoSet
	m.mu.Unlock()
	m.enabledFast.Store(true)
	m.Reset()
}

func (m *CanaryMonitor) Disable() {
	m.mu.Lock()
	m.enabled = false
	m.prefix = nil
	m.prefixLen = 0
	m.family = 0
	m.tableID = 0
	m.requireTable = false
	m.scopeCookie = 0
	m.requireCookie = false
	m.protocolSet = nil
	m.mu.Unlock()
	m.enabledFast.Store(false)
	m.Reset()
}

func (m *CanaryMonitor) Reset() {
	m.triggerStartNS.Store(0)
	m.receiveFirstNS.Store(0)
	m.receiveLastNS.Store(0)
	m.handleStartFirstNS.Store(0)
	m.handleStartLastNS.Store(0)
	m.handleDoneFirstNS.Store(0)
	m.handleDoneLastNS.Store(0)
	m.receiveCount.Store(0)
	m.handleCount.Store(0)
	m.receiveAfterTriggerFirstNS.Store(0)
	m.handleStartAfterTriggerFirstNS.Store(0)
	m.handleDoneAfterTriggerFirstNS.Store(0)
	m.receiveAfterTriggerCount.Store(0)
	m.handleAfterTriggerCount.Store(0)
	m.debugPostTriggerEvents.Store(0)
	m.traceMu.Lock()
	m.trace = nil
	m.traceMu.Unlock()
}

func (m *CanaryMonitor) SetTriggerStartNS(startNS int64) {
	if startNS <= 0 {
		m.triggerStartNS.Store(0)
		return
	}
	m.triggerStartNS.Store(startNS)
	m.receiveAfterTriggerFirstNS.Store(0)
	m.handleStartAfterTriggerFirstNS.Store(0)
	m.handleDoneAfterTriggerFirstNS.Store(0)
	m.receiveAfterTriggerCount.Store(0)
	m.handleAfterTriggerCount.Store(0)
	m.traceMu.Lock()
	m.trace = nil
	m.traceMu.Unlock()
}

func (m *CanaryMonitor) Snapshot() CanarySnapshot {
	m.mu.RLock()
	snap := CanarySnapshot{
		Enabled:      m.enabled,
		Family:       m.family,
		TableID:      m.tableID,
		RequireTable: m.requireTable,
		Protocols:    sortedProtocols(m.protocolSet),
	}
	if m.requireCookie {
		snap.ScopeCookie = uint64(m.scopeCookie)
	}
	if m.prefix != nil {
		snap.Prefix = (&net.IPNet{
			IP:   append(net.IP(nil), m.prefix...),
			Mask: net.CIDRMask(int(m.prefixLen), ipBitsForFamily(m.family)),
		}).String()
	}
	m.mu.RUnlock()

	snap.TriggerStartNS = m.triggerStartNS.Load()
	snap.ReceiveFirstNS = m.receiveFirstNS.Load()
	snap.ReceiveLastNS = m.receiveLastNS.Load()
	snap.HandleStartFirstNS = m.handleStartFirstNS.Load()
	snap.HandleStartLastNS = m.handleStartLastNS.Load()
	snap.HandleDoneFirstNS = m.handleDoneFirstNS.Load()
	snap.HandleDoneLastNS = m.handleDoneLastNS.Load()
	snap.ReceiveAfterTriggerFirstNS = m.receiveAfterTriggerFirstNS.Load()
	snap.HandleStartAfterTriggerFirstNS = m.handleStartAfterTriggerFirstNS.Load()
	snap.HandleDoneAfterTriggerFirstNS = m.handleDoneAfterTriggerFirstNS.Load()
	snap.ReceiveCount = m.receiveCount.Load()
	snap.HandleCount = m.handleCount.Load()
	snap.ReceiveAfterTriggerCount = m.receiveAfterTriggerCount.Load()
	snap.HandleAfterTriggerCount = m.handleAfterTriggerCount.Load()
	m.traceMu.Lock()
	if len(m.trace) > 0 {
		snap.UpdateTrace = append([]CanaryTraceEvent(nil), m.trace...)
	}
	m.traceMu.Unlock()
	return snap
}

func (m *CanaryMonitor) MarshalJSON() ([]byte, error) {
	return json.Marshal(m.Snapshot())
}

func (m *CanaryMonitor) RecordReceive(cookie netns.Cookie, update route.Update) {
	if !m.enabledFast.Load() {
		return
	}
	now := monotonicNowNS()
	m.debugPostTriggerReceive(now, cookie, update)
	if !m.match(cookie, update) {
		return
	}
	storeFirstAndLast(&m.receiveFirstNS, &m.receiveLastNS, now)
	m.receiveCount.Add(1)
	if m.isAfterTrigger(now) {
		m.receiveAfterTriggerFirstNS.CompareAndSwap(0, now)
		m.receiveAfterTriggerCount.Add(1)
		m.recordTrace("receive", now, cookie, update)
	}
}

func (m *CanaryMonitor) RecordHandleStart(cookie netns.Cookie, update route.Update) {
	if !m.enabledFast.Load() {
		return
	}
	if !m.match(cookie, update) {
		return
	}
	now := monotonicNowNS()
	storeFirstAndLast(&m.handleStartFirstNS, &m.handleStartLastNS, now)
	if m.isAfterTrigger(now) {
		m.handleStartAfterTriggerFirstNS.CompareAndSwap(0, now)
		m.debugMatchedPostTrigger("handle_start", now, cookie, update)
		m.recordTrace("handle_start", now, cookie, update)
	}
}

func (m *CanaryMonitor) RecordHandleDone(cookie netns.Cookie, update route.Update) {
	if !m.enabledFast.Load() {
		return
	}
	if !m.match(cookie, update) {
		return
	}
	now := monotonicNowNS()
	storeFirstAndLast(&m.handleDoneFirstNS, &m.handleDoneLastNS, now)
	m.handleCount.Add(1)
	if m.isAfterTrigger(now) {
		m.handleDoneAfterTriggerFirstNS.CompareAndSwap(0, now)
		m.handleAfterTriggerCount.Add(1)
		m.debugMatchedPostTrigger("handle_done", now, cookie, update)
		m.recordTrace("handle_done", now, cookie, update)
	}
}

func (m *CanaryMonitor) isAfterTrigger(now int64) bool {
	triggerStartNS := m.triggerStartNS.Load()
	return triggerStartNS > 0 && now >= triggerStartNS
}

func (m *CanaryMonitor) recordTrace(event string, now int64, cookie netns.Cookie, update route.Update) {
	traceEvent := CanaryTraceEvent{
		Event:        event,
		TSNS:         now,
		Cookie:       uint64(cookie),
		Op:           update.Op.String(),
		Protocol:     update.Protocol,
		Scope:        update.Scope,
		TableID:      update.TableID,
		Priority:     update.Priority,
		NextHopCount: update.NextHopCount(),
	}
	if nh, ok := update.FirstNextHop(); ok {
		traceEvent.FirstNHIfIndex = nh.IfIndex
		if nh.IP != nil {
			traceEvent.FirstNHIP = nh.IP.String()
		}
	}
	m.traceMu.Lock()
	if len(m.trace) < canaryTraceLimit {
		m.trace = append(m.trace, traceEvent)
	}
	m.traceMu.Unlock()
}

func (m *CanaryMonitor) match(cookie netns.Cookie, update route.Update) bool {
	if !m.enabledFast.Load() {
		return false
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	if !m.enabled {
		return false
	}
	if m.family != 0 && update.Family != m.family {
		return false
	}
	if m.requireTable && update.TableID != m.tableID {
		return false
	}
	if m.requireCookie && cookie != m.scopeCookie {
		return false
	}
	if len(m.protocolSet) > 0 {
		if _, ok := m.protocolSet[update.Protocol]; !ok {
			return false
		}
	}
	if update.PrefixLen != m.prefixLen {
		return false
	}
	if m.family == route.AF_INET {
		return update.Prefix.To4() != nil && m.prefix != nil && update.Prefix.To4().Equal(m.prefix)
	}
	return update.Prefix != nil && m.prefix != nil && update.Prefix.Equal(m.prefix)
}

func (m *CanaryMonitor) debugPostTriggerReceive(now int64, cookie netns.Cookie, update route.Update) {
	enabled, triggerStartNS, scopeCookie, requireCookie, configuredPrefix, configuredFamily, prefixMatch, tableMatch, protocolMatch := m.debugSnapshot(now, cookie, update)
	if !enabled || triggerStartNS == 0 || now < triggerStartNS {
		return
	}
	if !requireCookie || cookie != scopeCookie {
		return
	}
	if m.debugPostTriggerEvents.Add(1) > canaryDebugEventLimit {
		return
	}
	reportCanaryDebug("C", "[DEBUG] source cookie post-trigger receive", map[string]any{
		"cookie":            uint64(cookie),
		"configured_cookie": uint64(scopeCookie),
		"configured_prefix": configuredPrefix,
		"configured_family": configuredFamily,
		"update_prefix":     update.PrefixString(),
		"update_family":     update.Family,
		"prefix_match":      prefixMatch,
		"table_match":       tableMatch,
		"protocol_match":    protocolMatch,
		"update_table_id":   update.TableID,
		"update_protocol":   update.Protocol,
		"update_scope":      update.Scope,
		"update_priority":   update.Priority,
		"next_hop_count":    update.NextHopCount(),
		"first_nh_ifindex":  firstNHIfindex(update),
		"first_nh_ip":       firstNHIP(update),
		"trigger_start_ns":  triggerStartNS,
		"receive_ts_ns":     now,
	})
}

func (m *CanaryMonitor) debugMatchedPostTrigger(stage string, now int64, cookie netns.Cookie, update route.Update) {
	if m.debugPostTriggerEvents.Load() > canaryDebugEventLimit {
		return
	}
	reportCanaryDebug("D", "[DEBUG] matched canary update "+stage, map[string]any{
		"cookie":           uint64(cookie),
		"update_prefix":    update.PrefixString(),
		"update_table_id":  update.TableID,
		"update_protocol":  update.Protocol,
		"update_scope":     update.Scope,
		"update_priority":  update.Priority,
		"next_hop_count":   update.NextHopCount(),
		"first_nh_ifindex": firstNHIfindex(update),
		"first_nh_ip":      firstNHIP(update),
		"ts_ns":            now,
		"stage":            stage,
	})
}

func (m *CanaryMonitor) debugSnapshot(now int64, cookie netns.Cookie, update route.Update) (bool, int64, netns.Cookie, bool, string, int, bool, bool, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if !m.enabled {
		return false, 0, 0, false, "", 0, false, false, false
	}
	triggerStartNS := m.triggerStartNS.Load()
	configuredPrefix := ""
	prefixMatch := false
	if m.prefix != nil {
		configuredPrefix = (&net.IPNet{
			IP:   append(net.IP(nil), m.prefix...),
			Mask: net.CIDRMask(int(m.prefixLen), ipBitsForFamily(m.family)),
		}).String()
		prefixMatch = prefixMatchesConfig(m.family, m.prefix, m.prefixLen, update)
	}
	tableMatch := !m.requireTable || update.TableID == m.tableID
	protocolMatch := len(m.protocolSet) == 0
	if !protocolMatch {
		_, protocolMatch = m.protocolSet[update.Protocol]
	}
	return true, triggerStartNS, m.scopeCookie, m.requireCookie, configuredPrefix, m.family, prefixMatch, tableMatch, protocolMatch
}

func prefixMatchesConfig(family int, prefix net.IP, prefixLen uint8, update route.Update) bool {
	if update.PrefixLen != prefixLen {
		return false
	}
	if family == route.AF_INET {
		return update.Prefix.To4() != nil && prefix != nil && update.Prefix.To4().Equal(prefix)
	}
	return update.Prefix != nil && prefix != nil && update.Prefix.Equal(prefix)
}

func firstNHIfindex(update route.Update) uint32 {
	if nh, ok := update.FirstNextHop(); ok {
		return nh.IfIndex
	}
	return 0
}

func firstNHIP(update route.Update) string {
	nh, ok := update.FirstNextHop()
	if !ok || nh.IP == nil {
		return ""
	}
	return nh.IP.String()
}

type canaryTracingHandler struct {
	inner   RouteHandler
	monitor *CanaryMonitor
}

type boundCanaryRouteHandler struct {
	inner   BoundRouteHandler
	monitor *CanaryMonitor
	cookie  netns.Cookie
}

func WrapRouteHandlerWithCanary(inner RouteHandler, monitor *CanaryMonitor) RouteHandler {
	if inner == nil || monitor == nil {
		return inner
	}
	return &canaryTracingHandler{
		inner:   inner,
		monitor: monitor,
	}
}

func (h *canaryTracingHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	if !h.monitor.enabledFast.Load() {
		return h.inner.HandleRoute(cookie, update)
	}
	h.monitor.RecordHandleStart(cookie, update)
	err := h.inner.HandleRoute(cookie, update)
	h.monitor.RecordHandleDone(cookie, update)
	return err
}

func (h *canaryTracingHandler) HandleRoutePtr(cookie netns.Cookie, update *route.Update) error {
	if update == nil {
		return nil
	}
	if !h.monitor.enabledFast.Load() {
		if ptrHandler, ok := h.inner.(RouteHandlerPtr); ok {
			return ptrHandler.HandleRoutePtr(cookie, update)
		}
		return h.inner.HandleRoute(cookie, *update)
	}
	h.monitor.RecordHandleStart(cookie, *update)
	if ptrHandler, ok := h.inner.(RouteHandlerPtr); ok {
		err := ptrHandler.HandleRoutePtr(cookie, update)
		h.monitor.RecordHandleDone(cookie, *update)
		return err
	}
	err := h.inner.HandleRoute(cookie, *update)
	h.monitor.RecordHandleDone(cookie, *update)
	return err
}

func (h *canaryTracingHandler) CleanupCookie(cookie netns.Cookie) error {
	cleaner, ok := h.inner.(RouteCookieCleaner)
	if !ok {
		return nil
	}
	return cleaner.CleanupCookie(cookie)
}

func (h *canaryTracingHandler) HandleRouteInline(cookie netns.Cookie, update *route.Update) error {
	if update == nil {
		return nil
	}
	inlineHandler, ok := h.inner.(InlineRouteHandler)
	if !ok {
		return h.HandleRoutePtr(cookie, update)
	}
	if !h.monitor.enabledFast.Load() {
		return inlineHandler.HandleRouteInline(cookie, update)
	}
	h.monitor.RecordHandleStart(cookie, *update)
	err := inlineHandler.HandleRouteInline(cookie, update)
	h.monitor.RecordHandleDone(cookie, *update)
	return err
}

func (h *canaryTracingHandler) BindRoute(cookie netns.Cookie, tableID uint32) BoundRouteHandler {
	binder, ok := h.inner.(BoundRouteBinder)
	if !ok {
		return nil
	}
	bound := binder.BindRoute(cookie, tableID)
	if bound == nil {
		return nil
	}
	return &boundCanaryRouteHandler{
		inner:   bound,
		monitor: h.monitor,
		cookie:  cookie,
	}
}

func (h *boundCanaryRouteHandler) Handle(update route.Update) error {
	if h.inner == nil {
		return nil
	}
	if !h.monitor.enabledFast.Load() {
		return h.inner.Handle(update)
	}
	h.monitor.RecordHandleStart(h.cookie, update)
	err := h.inner.Handle(update)
	h.monitor.RecordHandleDone(h.cookie, update)
	return err
}

func (h *boundCanaryRouteHandler) HandlePtr(update *route.Update) error {
	if h.inner == nil || update == nil {
		return nil
	}
	if !h.monitor.enabledFast.Load() {
		return h.inner.HandlePtr(update)
	}
	h.monitor.RecordHandleStart(h.cookie, *update)
	err := h.inner.HandlePtr(update)
	h.monitor.RecordHandleDone(h.cookie, *update)
	return err
}

func (h *canaryTracingHandler) NewShardHandler(cookie netns.Cookie, tableID uint32) RouteHandler {
	shardAware, ok := h.inner.(ShardAwareHandler)
	if !ok {
		return h
	}
	return &canaryTracingHandler{
		inner:   shardAware.NewShardHandler(cookie, tableID),
		monitor: h.monitor,
	}
}

func (h *canaryTracingHandler) NewShardRuntime(cookie netns.Cookie, tableID uint32) (RouteHandler, func(route.Update) error, func(*route.Update) error, func()) {
	runtimeFactory, ok := h.inner.(ShardRuntimeFactory)
	if !ok {
		return h.NewShardHandler(cookie, tableID), nil, nil, nil
	}
	handler, directHandle, directHandlePtr, resetRuntime := runtimeFactory.NewShardRuntime(cookie, tableID)
	wrappedHandler := &canaryTracingHandler{
		inner:   handler,
		monitor: h.monitor,
	}
	var wrappedDirect func(route.Update) error
	if directHandle != nil {
		wrappedDirect = func(update route.Update) error {
			if !h.monitor.enabledFast.Load() {
				return directHandle(update)
			}
			h.monitor.RecordHandleStart(cookie, update)
			err := directHandle(update)
			h.monitor.RecordHandleDone(cookie, update)
			return err
		}
	}
	var wrappedDirectPtr func(*route.Update) error
	if directHandlePtr != nil {
		wrappedDirectPtr = func(update *route.Update) error {
			if update == nil {
				return nil
			}
			if !h.monitor.enabledFast.Load() {
				return directHandlePtr(update)
			}
			h.monitor.RecordHandleStart(cookie, *update)
			err := directHandlePtr(update)
			h.monitor.RecordHandleDone(cookie, *update)
			return err
		}
	}
	return wrappedHandler, wrappedDirect, wrappedDirectPtr, resetRuntime
}

func (h *canaryTracingHandler) ReportRemainingScalingTailSummary(cookie netns.Cookie, reason string) {
	reporter, ok := h.inner.(RemainingScalingTailSummaryReporter)
	if !ok {
		return
	}
	reporter.ReportRemainingScalingTailSummary(cookie, reason)
}

func (h *canaryTracingHandler) ReportRemainingScalingTailShardSummary(reason string) {
	reporter, ok := h.inner.(RemainingScalingTailShardReporter)
	if !ok {
		return
	}
	reporter.ReportRemainingScalingTailShardSummary(reason)
}

func (h *canaryTracingHandler) FirstRouteBreakdown(cookie netns.Cookie, tableID uint32) (FirstRouteBreakdown, bool) {
	provider, ok := h.inner.(FirstRouteBreakdownProvider)
	if !ok {
		return FirstRouteBreakdown{}, false
	}
	return provider.FirstRouteBreakdown(cookie, tableID)
}

func (h *canaryTracingHandler) NewDirectShardFuncs(cookie netns.Cookie, tableID uint32) (func(route.Update) error, func(*route.Update) error) {
	directAware, ok := h.inner.(DirectShardAwareHandler)
	if !ok {
		return nil, nil
	}
	directHandle, directHandlePtr := directAware.NewDirectShardFuncs(cookie, tableID)
	var wrappedDirect func(route.Update) error
	if directHandle != nil {
		wrappedDirect = func(update route.Update) error {
			if !h.monitor.enabledFast.Load() {
				return directHandle(update)
			}
			h.monitor.RecordHandleStart(cookie, update)
			err := directHandle(update)
			h.monitor.RecordHandleDone(cookie, update)
			return err
		}
	}
	var wrappedDirectPtr func(*route.Update) error
	if directHandlePtr != nil {
		wrappedDirectPtr = func(update *route.Update) error {
			if update == nil {
				return nil
			}
			if !h.monitor.enabledFast.Load() {
				return directHandlePtr(update)
			}
			h.monitor.RecordHandleStart(cookie, *update)
			err := directHandlePtr(update)
			h.monitor.RecordHandleDone(cookie, *update)
			return err
		}
	}
	return wrappedDirect, wrappedDirectPtr
}

func monotonicNowNS() int64 {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_MONOTONIC, &ts); err != nil {
		return 0
	}
	return ts.Nano()
}

func storeFirstAndLast(first *atomic.Int64, last *atomic.Int64, now int64) {
	if now <= 0 {
		return
	}
	first.CompareAndSwap(0, now)
	last.Store(now)
}

func sortedProtocols(protoSet map[int]struct{}) []int {
	if len(protoSet) == 0 {
		return nil
	}
	out := make([]int, 0, len(protoSet))
	for proto := range protoSet {
		out = append(out, proto)
	}
	for i := 1; i < len(out); i++ {
		for j := i; j > 0 && out[j-1] > out[j]; j-- {
			out[j-1], out[j] = out[j], out[j-1]
		}
	}
	return out
}

func ipBitsForFamily(family int) int {
	if family == route.AF_INET6 {
		return 128
	}
	return 32
}
