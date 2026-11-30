package fpm

import (
	"context"
	"fmt"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

type ShardedRouteHandler struct {
	handler           RouteHandler
	logger            *slog.Logger
	shards            sync.Map
	profiles          sync.Map
	activeProfiles    atomic.Uint64
	ctx               context.Context
	cancel            context.CancelFunc
	errors            uint64
	summaryThreshold  int
	executorConfig    ExecutorConfig
	executors         []*routeExecutor
	executorStartOnce sync.Once
	executorWG        sync.WaitGroup
	inlineCleanup     bool
}

type ExecutorSummarySnapshot struct {
	Count                 int    `json:"count"`
	IngressDepth          int    `json:"ingress_depth"`
	ActiveMailboxes       int    `json:"active_mailboxes"`
	TotalMailboxes        int    `json:"total_mailboxes"`
	PendingRoutes         int    `json:"pending_routes"`
	MaxPendingRoutes      uint64 `json:"max_pending_routes"`
	RouteEvents           uint64 `json:"route_events"`
	ResetEvents           uint64 `json:"reset_events"`
	DroppedRoutes         uint64 `json:"dropped_routes"`
	BatchRuns             uint64 `json:"batch_runs"`
	BatchRoutes           uint64 `json:"batch_routes"`
	BatchMaxRoutes        uint64 `json:"batch_max_routes"`
	BatchExecNS           uint64 `json:"batch_exec_ns"`
	BatchExecMaxNS        uint64 `json:"batch_exec_max_ns"`
	BatchRequeues         uint64 `json:"batch_requeues"`
	BatchCompletes        uint64 `json:"batch_completes"`
	BatchEmptyPolls       uint64 `json:"batch_empty_polls"`
	IngressDrainCalls     uint64 `json:"ingress_drain_calls"`
	IngressDrains         uint64 `json:"ingress_drains"`
	IngressDrainEmpty     uint64 `json:"ingress_drain_empty"`
	IngressDrainMaxEvents uint64 `json:"ingress_drain_max_events"`
	IngressDrainNS        uint64 `json:"ingress_drain_ns"`
	IngressDrainMaxNS     uint64 `json:"ingress_drain_max_ns"`
	IngressEventsDrained  uint64 `json:"ingress_events_drained"`
	LoopTurns             uint64 `json:"loop_turns"`
	WorkTurns             uint64 `json:"work_turns"`
	IdleTurns             uint64 `json:"idle_turns"`
	DrainThenBatchTurns   uint64 `json:"drain_then_batch_turns"`
	DrainOnlyTurns        uint64 `json:"drain_only_turns"`
	BatchOnlyTurns        uint64 `json:"batch_only_turns"`
	SelectWakeups         uint64 `json:"select_wakeups"`
	SelectWakeIngress     uint64 `json:"select_wake_ingress"`
	SelectWakeSnapshot    uint64 `json:"select_wake_snapshot"`
	SelectWakeReclaim     uint64 `json:"select_wake_reclaim"`
	SelectWakeContext     uint64 `json:"select_wake_context"`
	SelectWakeFollowWork  uint64 `json:"select_wake_follow_work"`
	SelectWakeFollowIdle  uint64 `json:"select_wake_follow_idle"`
	SelectWaitNS          uint64 `json:"select_wait_ns"`
	SelectWaitMaxNS       uint64 `json:"select_wait_max_ns"`
}

type ExecutorStateSnapshot struct {
	Config    ExecutorConfig          `json:"config"`
	Summary   ExecutorSummarySnapshot `json:"summary"`
	Executors []ExecutorSnapshot      `json:"executors"`
}

type shardKey struct {
	cookie netns.Cookie
}

type ShardAwareHandler interface {
	NewShardHandler(cookie netns.Cookie, tableID uint32) RouteHandler
}

type ShardRuntimeFactory interface {
	NewShardRuntime(cookie netns.Cookie, tableID uint32) (RouteHandler, func(route.Update) error, func(*route.Update) error, func())
}

type RemainingScalingTailSummaryReporter interface {
	ReportRemainingScalingTailSummary(cookie netns.Cookie, reason string)
}

type RemainingScalingTailShardReporter interface {
	ReportRemainingScalingTailShardSummary(reason string)
}

type ShardProfile struct {
	Samples         uint64
	EnqueueBlockNS  uint64
	EnqueueBlockMax uint64
	QueueWaitNS     uint64
	QueueWaitMax    uint64
	HandleNS        uint64
	HandleMaxNS     uint64
	InnerHandleNS   uint64
	InnerHandleMax  uint64
	PostHandleNS    uint64
	PostHandleMax   uint64
	DirectHits      uint64
	FallbackHits    uint64
	DirectPtrHits   uint64
	FallbackPtrHits uint64
}

type shardRuntimeState struct {
	dispatched atomic.Uint64
	processed  atomic.Uint64
	dropped    atomic.Uint64
}

func (s *shardRuntimeState) completed() uint64 {
	return s.processed.Load() + s.dropped.Load()
}

type shardRuntime struct {
	state                 *shardRuntimeState
	handler               RouteHandler
	directHandle          func(route.Update) error
	directHandlePtr       func(*route.Update) error
	resetRuntime          func()
	mailbox               atomic.Pointer[routeMailbox]
	debugFactoryNS        uint64
	debugStoreNS          uint64
	debugCreateNS         uint64
	debugFirstDirectPtrNS uint64
}

func firstRouteDebugFromBound(bound BoundRouteHandler) (uint64, uint64, uint64, bool) {
	switch h := bound.(type) {
	case *BoundShard:
		if h == nil || h.shard == nil {
			return 0, 0, 0, false
		}
		return h.shard.debugFactoryNS, h.shard.debugStoreNS, h.shard.debugCreateNS, true
	case *boundCanaryRouteHandler:
		if h == nil {
			return 0, 0, 0, false
		}
		return firstRouteDebugFromBound(h.inner)
	default:
		return 0, 0, 0, false
	}
}

func firstDirectPtrDebugFromBound(bound BoundRouteHandler) (uint64, bool) {
	switch h := bound.(type) {
	case *BoundShard:
		if h == nil || h.shard == nil {
			return 0, false
		}
		return h.shard.debugFirstDirectPtrNS, true
	case *boundCanaryRouteHandler:
		if h == nil {
			return 0, false
		}
		return firstDirectPtrDebugFromBound(h.inner)
	default:
		return 0, false
	}
}

type shardProfileCounter struct {
	Samples         atomic.Uint64
	EnqueueBlockNS  atomic.Uint64
	EnqueueBlockMax atomic.Uint64
	QueueWaitNS     atomic.Uint64
	QueueWaitMax    atomic.Uint64
	HandleNS        atomic.Uint64
	HandleMaxNS     atomic.Uint64
	InnerHandleNS   atomic.Uint64
	InnerHandleMax  atomic.Uint64
	PostHandleNS    atomic.Uint64
	PostHandleMax   atomic.Uint64
	DirectHits      atomic.Uint64
	FallbackHits    atomic.Uint64
	DirectPtrHits   atomic.Uint64
	FallbackPtrHits atomic.Uint64
}

func (p *shardProfileCounter) record(enqueueBlockNS, queueWaitNS, handleNS, innerHandleNS, postHandleNS uint64, direct, ptr bool) {
	p.Samples.Add(1)
	p.EnqueueBlockNS.Add(enqueueBlockNS)
	updateAtomicMax(&p.EnqueueBlockMax, enqueueBlockNS)
	p.QueueWaitNS.Add(queueWaitNS)
	updateAtomicMax(&p.QueueWaitMax, queueWaitNS)
	p.HandleNS.Add(handleNS)
	updateAtomicMax(&p.HandleMaxNS, handleNS)
	p.InnerHandleNS.Add(innerHandleNS)
	updateAtomicMax(&p.InnerHandleMax, innerHandleNS)
	p.PostHandleNS.Add(postHandleNS)
	updateAtomicMax(&p.PostHandleMax, postHandleNS)
	if ptr {
		if direct {
			p.DirectPtrHits.Add(1)
		} else {
			p.FallbackPtrHits.Add(1)
		}
	} else {
		if direct {
			p.DirectHits.Add(1)
		} else {
			p.FallbackHits.Add(1)
		}
	}
}

func (p *shardProfileCounter) snapshot() ShardProfile {
	return ShardProfile{
		Samples:         p.Samples.Load(),
		EnqueueBlockNS:  p.EnqueueBlockNS.Load(),
		EnqueueBlockMax: p.EnqueueBlockMax.Load(),
		QueueWaitNS:     p.QueueWaitNS.Load(),
		QueueWaitMax:    p.QueueWaitMax.Load(),
		HandleNS:        p.HandleNS.Load(),
		HandleMaxNS:     p.HandleMaxNS.Load(),
		InnerHandleNS:   p.InnerHandleNS.Load(),
		InnerHandleMax:  p.InnerHandleMax.Load(),
		PostHandleNS:    p.PostHandleNS.Load(),
		PostHandleMax:   p.PostHandleMax.Load(),
		DirectHits:      p.DirectHits.Load(),
		FallbackHits:    p.FallbackHits.Load(),
		DirectPtrHits:   p.DirectPtrHits.Load(),
		FallbackPtrHits: p.FallbackPtrHits.Load(),
	}
}

func updateAtomicMax(dst *atomic.Uint64, value uint64) {
	for {
		current := dst.Load()
		if value <= current {
			return
		}
		if dst.CompareAndSwap(current, value) {
			return
		}
	}
}

func NewShardedRouteHandler(handler RouteHandler, capacity int, logger *slog.Logger) *ShardedRouteHandler {
	if logger == nil {
		logger = slog.Default()
	}
	return &ShardedRouteHandler{
		handler:          handler,
		logger:           logger,
		summaryThreshold: 100,
		executorConfig: ExecutorConfig{
			IngressCapacity: capacity,
		}.withDefaults(),
	}
}

func (h *ShardedRouteHandler) ConfigureExecutors(cfg ExecutorConfig) {
	if h.ctx != nil {
		h.logger.Warn("executor config ignored after handler start")
		return
	}
	if cfg.IngressCapacity <= 0 {
		cfg.IngressCapacity = h.executorConfig.IngressCapacity
	}
	h.executorConfig = cfg.withDefaults()
}

func (h *ShardedRouteHandler) SetInlineCleanup(enabled bool) {
	if h.ctx != nil {
		h.logger.Warn("inline cleanup ignored after handler start")
		return
	}
	h.inlineCleanup = enabled
}

func (h *ShardedRouteHandler) CleanupCookie(cookie netns.Cookie) error {
	if h.inlineCleanup {
		if shard, ok := h.lookupShard(shardKey{cookie: cookie}); ok {
			if mb := shard.mailbox.Load(); mb != nil {
				dropped := mb.clear()
				for node := mb.swapRemote(); node != nil; {
					next := node.next
					if node.kind == executorEventRoute {
						dropped++
					}
					releaseExecutorEvent(node)
					node = next
				}
				mb.ready.Store(0)
				mb.active = false
				mb.lastActive = time.Now()
				if dropped > 0 {
					shard.state.dropped.Add(uint64(dropped))
				}
			}
			if shard.resetRuntime != nil {
				shard.resetRuntime()
			}
		}
		return h.cleanupCookieState(cookie)
	}
	if h.ctx == nil || len(h.executors) == 0 {
		return h.cleanupCookieState(cookie)
	}
	done := make(chan error, 1)
	ev := acquireExecutorEvent()
	ev.kind = executorEventReset
	ev.cookie = cookie
	ev.done = done
	if err := h.dispatchEvent(ev); err != nil {
		return err
	}
	select {
	case err := <-done:
		return err
	case <-h.ctx.Done():
		return h.ctx.Err()
	}
}

func (h *ShardedRouteHandler) HasCookieState(cookie netns.Cookie) bool {
	if _, ok := h.lookupShard(shardKey{cookie: cookie}); ok {
		return true
	}
	checker, ok := h.handler.(RouteCookieStateChecker)
	if !ok {
		return false
	}
	return checker.HasCookieState(cookie)
}

func (h *ShardedRouteHandler) cleanupCookieState(cookie netns.Cookie) error {
	cleaner, ok := h.handler.(RouteCookieCleaner)
	if !ok {
		return nil
	}
	return cleaner.CleanupCookie(cookie)
}

// EnablePinnedExecutor is retained for API compatibility and now just updates
// the executor config before Run starts.
func (h *ShardedRouteHandler) EnablePinnedExecutor(capacity int, cpus []int) {
	cfg := h.executorConfig
	if capacity > 0 {
		cfg.IngressCapacity = capacity
	}
	if len(cpus) > 0 {
		cfg.CPUs = append([]int(nil), cpus...)
		if cfg.Count <= 0 {
			cfg.Count = len(cpus)
		}
	}
	h.ConfigureExecutors(cfg)
}

func (h *ShardedRouteHandler) Run(ctx context.Context) error {
	if h.ctx != nil {
		return nil
	}
	h.ctx, h.cancel = context.WithCancel(ctx)
	h.startExecutors()

	winTicker := time.NewTicker(1 * time.Second)
	defer winTicker.Stop()
	defer h.executorWG.Wait()

	lastProcessed := uint64(0)
	lastActivity := time.Now()
	idleLogged := false
	for {
		select {
		case <-h.ctx.Done():
			processed := h.ProcessedCount()
			h.logger.Info("sharded handler stopped",
				"processed", processed,
				"errors", atomic.LoadUint64(&h.errors),
			)
			return h.ctx.Err()
		case <-winTicker.C:
			currentProcessed := h.ProcessedCount()
			windowProcessed := uint64(0)
			if currentProcessed >= lastProcessed {
				windowProcessed = currentProcessed - lastProcessed
			}
			lastProcessed = currentProcessed
			if windowProcessed >= uint64(h.summaryThreshold) {
				h.logger.Info("route activity", "updates", windowProcessed)
			}
			if snap, err := h.ExecutorStateSnapshot(context.Background(), 0); err == nil {
				// #region debug-point B:handler-window
				reportFPMThroughputDebug("B", "internal/fpm/shared_handler.go:Run", "[DEBUG] sharded handler window", map[string]any{
					"window_processed": windowProcessed,
					"total_processed":  currentProcessed,
					"errors":           atomic.LoadUint64(&h.errors),
					"executor_count":   snap.Summary.Count,
					"ingress_depth":    snap.Summary.IngressDepth,
					"active_mailboxes": snap.Summary.ActiveMailboxes,
					"total_mailboxes":  snap.Summary.TotalMailboxes,
					"pending_routes":   snap.Summary.PendingRoutes,
					"route_events":     snap.Summary.RouteEvents,
					"batch_runs":       snap.Summary.BatchRuns,
					"batch_routes":     snap.Summary.BatchRoutes,
					"batch_requeues":   snap.Summary.BatchRequeues,
					"dropped_routes":   snap.Summary.DroppedRoutes,
					"batch_exec_ns":    snap.Summary.BatchExecNS,
					"ingress_drain_ns": snap.Summary.IngressDrainNS,
				})
				// #endregion
			}
			if windowProcessed > 0 {
				lastActivity = time.Now()
				idleLogged = false
			} else if time.Since(lastActivity) >= 10*time.Second && !idleLogged {
				h.logger.Info("route idle")
				idleLogged = true
			}
		}
	}
}

func (h *ShardedRouteHandler) startExecutors() {
	h.executorStartOnce.Do(func() {
		cfg := h.executorConfig.withDefaults()
		h.executors = make([]*routeExecutor, 0, cfg.Count)
		for i := 0; i < cfg.Count; i++ {
			exec := newRouteExecutor(i, cfg, h)
			h.executors = append(h.executors, exec)
			h.executorWG.Add(1)
			go func(ex *routeExecutor) {
				defer h.executorWG.Done()
				ex.run(h.ctx)
			}(exec)
		}
	})
}

func (h *ShardedRouteHandler) executorForCookie(cookie netns.Cookie) *routeExecutor {
	if len(h.executors) == 0 {
		return nil
	}
	return h.executors[int(uint64(cookie)%uint64(len(h.executors)))]
}

func (h *ShardedRouteHandler) dispatchEvent(ev *executorEvent) error {
	if h.ctx == nil {
		releaseExecutorEvent(ev)
		return context.Canceled
	}
	exec := h.executorForCookie(ev.cookie)
	if exec == nil {
		releaseExecutorEvent(ev)
		return context.Canceled
	}
	select {
	case exec.ingress <- ev:
		return nil
	case <-h.ctx.Done():
		releaseExecutorEvent(ev)
		return h.ctx.Err()
	}
}

func (h *ShardedRouteHandler) getOrCreateMailbox(exec *routeExecutor, shard *shardRuntime, cookie netns.Cookie) *routeMailbox {
	if shard == nil {
		return nil
	}
	if mb := shard.mailbox.Load(); mb != nil {
		return mb
	}
	mailboxInitCap := 16
	if exec != nil && exec.mailboxInitCap > 0 {
		mailboxInitCap = exec.mailboxInitCap
	}
	mb := &routeMailbox{
		cookie:     cookie,
		queue:      make([]*executorEvent, mailboxInitCap),
		lastActive: time.Now(),
	}
	if shard.mailbox.CompareAndSwap(nil, mb) {
		return mb
	}
	return shard.mailbox.Load()
}

func (h *ShardedRouteHandler) dispatchMailboxReady(exec *routeExecutor, mailbox *routeMailbox, cookie netns.Cookie) error {
	if h.ctx == nil {
		return context.Canceled
	}
	if exec == nil || mailbox == nil {
		return context.Canceled
	}
	token := acquireExecutorEvent()
	token.kind = executorEventMailboxReady
	token.cookie = cookie
	token.mailbox = mailbox
	select {
	case exec.ingress <- token:
		return nil
	case <-h.ctx.Done():
		releaseExecutorEvent(token)
		return h.ctx.Err()
	}
}

func (h *ShardedRouteHandler) ExecutorStateSnapshot(ctx context.Context, topMailboxes int) (ExecutorStateSnapshot, error) {
	snap := ExecutorStateSnapshot{
		Config: h.executorConfig.withDefaults(),
	}
	if len(h.executors) == 0 {
		return snap, nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	snap.Executors = make([]ExecutorSnapshot, 0, len(h.executors))
	for _, exec := range h.executors {
		execSnap, err := exec.snapshot(ctx, topMailboxes)
		if err != nil {
			return ExecutorStateSnapshot{}, err
		}
		snap.Executors = append(snap.Executors, execSnap)
		snap.Summary.Count++
		snap.Summary.IngressDepth += execSnap.IngressDepth
		snap.Summary.ActiveMailboxes += execSnap.ActiveMailboxes
		snap.Summary.TotalMailboxes += execSnap.TotalMailboxes
		snap.Summary.PendingRoutes += execSnap.PendingRoutes
		snap.Summary.RouteEvents += execSnap.RouteEvents
		snap.Summary.ResetEvents += execSnap.ResetEvents
		snap.Summary.DroppedRoutes += execSnap.DroppedRoutes
		snap.Summary.BatchRuns += execSnap.BatchRuns
		snap.Summary.BatchRoutes += execSnap.BatchRoutes
		if execSnap.BatchMaxRoutes > snap.Summary.BatchMaxRoutes {
			snap.Summary.BatchMaxRoutes = execSnap.BatchMaxRoutes
		}
		snap.Summary.BatchExecNS += execSnap.BatchExecNS
		if execSnap.BatchExecMaxNS > snap.Summary.BatchExecMaxNS {
			snap.Summary.BatchExecMaxNS = execSnap.BatchExecMaxNS
		}
		snap.Summary.BatchRequeues += execSnap.BatchRequeues
		snap.Summary.BatchCompletes += execSnap.BatchCompletes
		snap.Summary.BatchEmptyPolls += execSnap.BatchEmptyPolls
		snap.Summary.IngressDrainCalls += execSnap.IngressDrainCalls
		snap.Summary.IngressDrains += execSnap.IngressDrains
		snap.Summary.IngressDrainEmpty += execSnap.IngressDrainEmpty
		if execSnap.IngressDrainMaxEvents > snap.Summary.IngressDrainMaxEvents {
			snap.Summary.IngressDrainMaxEvents = execSnap.IngressDrainMaxEvents
		}
		snap.Summary.IngressDrainNS += execSnap.IngressDrainNS
		if execSnap.IngressDrainMaxNS > snap.Summary.IngressDrainMaxNS {
			snap.Summary.IngressDrainMaxNS = execSnap.IngressDrainMaxNS
		}
		snap.Summary.IngressEventsDrained += execSnap.IngressEventsDrained
		snap.Summary.LoopTurns += execSnap.LoopTurns
		snap.Summary.WorkTurns += execSnap.WorkTurns
		snap.Summary.IdleTurns += execSnap.IdleTurns
		snap.Summary.DrainThenBatchTurns += execSnap.DrainThenBatchTurns
		snap.Summary.DrainOnlyTurns += execSnap.DrainOnlyTurns
		snap.Summary.BatchOnlyTurns += execSnap.BatchOnlyTurns
		snap.Summary.SelectWakeups += execSnap.SelectWakeups
		snap.Summary.SelectWakeIngress += execSnap.SelectWakeIngress
		snap.Summary.SelectWakeSnapshot += execSnap.SelectWakeSnapshot
		snap.Summary.SelectWakeReclaim += execSnap.SelectWakeReclaim
		snap.Summary.SelectWakeContext += execSnap.SelectWakeContext
		snap.Summary.SelectWakeFollowWork += execSnap.SelectWakeFollowWork
		snap.Summary.SelectWakeFollowIdle += execSnap.SelectWakeFollowIdle
		snap.Summary.SelectWaitNS += execSnap.SelectWaitNS
		if execSnap.SelectWaitMaxNS > snap.Summary.SelectWaitMaxNS {
			snap.Summary.SelectWaitMaxNS = execSnap.SelectWaitMaxNS
		}
		if execSnap.MaxPendingRoutes > snap.Summary.MaxPendingRoutes {
			snap.Summary.MaxPendingRoutes = execSnap.MaxPendingRoutes
		}
	}
	return snap, nil
}

func (h *ShardedRouteHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	if h.ctx == nil {
		return context.Canceled
	}
	exec := h.executorForCookie(cookie)
	if exec == nil {
		return context.Canceled
	}
	key := shardKey{cookie: cookie}
	shard := h.getOrCreateShard(key, update.TableID)
	mailbox := h.getOrCreateMailbox(exec, shard, cookie)
	if mailbox == nil {
		return context.Canceled
	}
	ev := acquireExecutorEvent()
	ev.kind = executorEventRoute
	ev.cookie = cookie
	ev.update = update
	ev.profiled = h.profileEnabled(key)
	ev.enqueuedAt = time.Now()
	mailbox.pushRemote(ev)
	exec.pendingRoutes.Add(1)
	exec.updateMaxPendingRoutes()
	if mailbox.ready.CompareAndSwap(0, 1) {
		if err := h.dispatchMailboxReady(exec, mailbox, cookie); err != nil {
			return err
		}
	}
	shard.state.dispatched.Add(1)
	return nil
}

func (h *ShardedRouteHandler) HandleRoutePtr(cookie netns.Cookie, update *route.Update) error {
	if update == nil {
		return nil
	}
	if h.ctx == nil {
		return context.Canceled
	}
	exec := h.executorForCookie(cookie)
	if exec == nil {
		return context.Canceled
	}
	key := shardKey{cookie: cookie}
	shard := h.getOrCreateShard(key, update.TableID)
	mailbox := h.getOrCreateMailbox(exec, shard, cookie)
	if mailbox == nil {
		return context.Canceled
	}
	ev := acquireExecutorEvent()
	ev.kind = executorEventRoute
	ev.cookie = cookie
	ev.update = *update
	ev.profiled = h.profileEnabled(key)
	if ev.profiled {
		ev.enqueuedAt = time.Now()
	} else {
		ev.enqueuedAt = time.Time{}
	}
	mailbox.pushRemote(ev)
	exec.pendingRoutes.Add(1)
	exec.updateMaxPendingRoutes()
	if mailbox.ready.CompareAndSwap(0, 1) {
		if err := h.dispatchMailboxReady(exec, mailbox, cookie); err != nil {
			return err
		}
	}
	shard.state.dispatched.Add(1)
	return nil
}

func (h *ShardedRouteHandler) HandleRouteInline(cookie netns.Cookie, update *route.Update) error {
	if update == nil {
		return nil
	}
	if h.ctx == nil {
		return context.Canceled
	}

	key := shardKey{cookie: cookie}
	shard := h.getOrCreateShard(key, update.TableID)
	return h.handleInlineOnShard(key, shard, cookie, update)
}

type BoundShard struct {
	h      *ShardedRouteHandler
	cookie netns.Cookie
	key    shardKey
	shard  *shardRuntime
}

func (h *ShardedRouteHandler) Bind(cookie netns.Cookie, tableID uint32) *BoundShard {
	key := shardKey{cookie: cookie}
	shard := h.getOrCreateShard(key, tableID)
	bound := &BoundShard{
		h:      h,
		cookie: cookie,
		key:    key,
		shard:  shard,
	}
	return bound
}

func (h *ShardedRouteHandler) BindRoute(cookie netns.Cookie, tableID uint32) BoundRouteHandler {
	return h.Bind(cookie, tableID)
}

type BenchShard = BoundShard

func (h *ShardedRouteHandler) NewBenchShard(cookie netns.Cookie, tableID uint32) *BenchShard {
	return h.Bind(cookie, tableID)
}

func (b *BoundShard) Handle(update route.Update) error {
	if b.h.ctx == nil {
		return context.Canceled
	}
	return b.h.handleInlineOnShard(b.key, b.shard, b.cookie, &update)
}

func (b *BoundShard) HandlePtr(update *route.Update) error {
	if b.h.ctx == nil {
		return context.Canceled
	}
	if update == nil {
		return nil
	}
	return b.h.handleInlineOnShard(b.key, b.shard, b.cookie, update)
}

func (h *ShardedRouteHandler) handleInlineOnShard(key shardKey, shard *shardRuntime, cookie netns.Cookie, update *route.Update) error {
	if update == nil {
		return nil
	}
	if shard == nil {
		return context.Canceled
	}

	shard.state.dispatched.Add(1)

	profiled := h.profileEnabled(key)
	usedDirect := false
	usedPtr := false
	var handleNS uint64
	var handleStart time.Time

	if profiled {
		handleStart = time.Now()
	}
	var err error
	switch {
	case shard.directHandlePtr != nil:
		firstDirectProbe := shard.state.processed.Load() == 0
		usedDirect = true
		usedPtr = true
		handleStart := time.Now()
		err = shard.directHandlePtr(update)
		if firstDirectProbe {
			shard.debugFirstDirectPtrNS = uint64(time.Since(handleStart))
		}
	case shard.directHandle != nil:
		usedDirect = true
		err = shard.directHandle(*update)
	case shard.handler != nil:
		if ptrHandler, ok := shard.handler.(RouteHandlerPtr); ok {
			usedPtr = true
			err = ptrHandler.HandleRoutePtr(cookie, update)
		} else {
			err = shard.handler.HandleRoute(cookie, *update)
		}
	}
	if profiled {
		handleNS = uint64(time.Since(handleStart))
	}
	shard.state.processed.Add(1)
	if profiled {
		h.recordProfile(key, 0, 0, handleNS, handleNS, 0, usedDirect, usedPtr)
	}
	if err != nil {
		atomic.AddUint64(&h.errors, 1)
	}
	return err
}

func (h *ShardedRouteHandler) handleQueuedRoute(key shardKey, shard *shardRuntime, cookie netns.Cookie, update route.Update, profiled bool, enqueuedAt time.Time, enqueueBlockNS uint64) error {
	var queueWaitNS uint64
	if profiled && !enqueuedAt.IsZero() {
		queueWaitNS = uint64(time.Since(enqueuedAt))
	}

	var innerNS uint64
	var postNS uint64
	usedDirect := false
	var handleStart time.Time

	if profiled {
		handleStart = time.Now()
	}
	var err error
	if shard.directHandle != nil {
		usedDirect = true
		err = shard.directHandle(update)
	} else {
		err = shard.handler.HandleRoute(cookie, update)
	}
	if profiled {
		innerNS = uint64(time.Since(handleStart))
	}
	if err != nil {
		atomic.AddUint64(&h.errors, 1)
		h.logger.Error("handle route error",
			"route", update.String(),
			"error", err,
		)
	}

	if profiled {
		postStart := time.Now()
		shard.state.processed.Add(1)
		postNS = uint64(time.Since(postStart))
		h.recordProfile(key, enqueueBlockNS, queueWaitNS, uint64(time.Since(handleStart)), innerNS, postNS, usedDirect, false)
	} else {
		shard.state.processed.Add(1)
	}
	return err
}

func (h *ShardedRouteHandler) profileEnabled(key shardKey) bool {
	if h.activeProfiles.Load() == 0 {
		return false
	}
	_, ok := h.profiles.Load(key)
	return ok
}

func (h *ShardedRouteHandler) FirstRouteBreakdown(cookie netns.Cookie, tableID uint32) (FirstRouteBreakdown, bool) {
	provider, ok := h.handler.(FirstRouteBreakdownProvider)
	if !ok {
		return FirstRouteBreakdown{}, false
	}
	return provider.FirstRouteBreakdown(cookie, tableID)
}

func (h *ShardedRouteHandler) getOrCreateShard(key shardKey, tableID uint32) *shardRuntime {
	if shard, ok := h.shards.Load(key); ok {
		return shard.(*shardRuntime)
	}

	createStart := time.Now()
	factoryElapsedNS := uint64(0)
	handler := h.handler
	var directHandle func(route.Update) error
	var directHandlePtr func(*route.Update) error
	var resetRuntime func()
	if runtimeFactory, ok := h.handler.(ShardRuntimeFactory); ok {
		factoryStart := time.Now()
		handler, directHandle, directHandlePtr, resetRuntime = runtimeFactory.NewShardRuntime(key.cookie, tableID)
		factoryElapsedNS = uint64(time.Since(factoryStart))
	} else if shardAware, ok := h.handler.(ShardAwareHandler); ok {
		factoryStart := time.Now()
		handler = shardAware.NewShardHandler(key.cookie, tableID)
		factoryElapsedNS = uint64(time.Since(factoryStart))
	}
	if directHandle == nil && directHandlePtr == nil {
		if directAware, ok := h.handler.(DirectShardAwareHandler); ok {
			directStart := time.Now()
			directHandle, directHandlePtr = directAware.NewDirectShardFuncs(key.cookie, tableID)
			factoryElapsedNS += uint64(time.Since(directStart))
		}
	}

	shard := &shardRuntime{
		state:           &shardRuntimeState{},
		handler:         handler,
		directHandle:    directHandle,
		directHandlePtr: directHandlePtr,
		resetRuntime:    resetRuntime,
	}
	storeStart := time.Now()
	actual, loaded := h.shards.LoadOrStore(key, shard)
	storeElapsedNS := uint64(time.Since(storeStart))
	if !loaded {
		createElapsedNS := uint64(time.Since(createStart))
		shard.debugFactoryNS = factoryElapsedNS
		shard.debugStoreNS = storeElapsedNS
		shard.debugCreateNS = createElapsedNS
		// #region debug-point D:shard-runtime
		reportFPMThroughputDebug("D", "internal/fpm/shared_handler.go:getOrCreateShard", "[DEBUG] shard runtime created", map[string]any{
			"cookie":            key.cookie,
			"table_id":          tableID,
			"handler_type":      fmt.Sprintf("%T", handler),
			"root_handler_type": fmt.Sprintf("%T", h.handler),
			"direct_handle":     directHandle != nil,
			"direct_handle_ptr": directHandlePtr != nil,
			"executor_count":    h.executorConfig.withDefaults().Count,
			"mailbox_batch":     h.executorConfig.withDefaults().MailboxBatch,
			"ingress_capacity":  h.executorConfig.withDefaults().IngressCapacity,
		})
		// #endregion
	}
	return actual.(*shardRuntime)
}

func (h *ShardedRouteHandler) lookupShard(key shardKey) (*shardRuntime, bool) {
	shard, ok := h.shards.Load(key)
	if !ok {
		return nil, false
	}
	return shard.(*shardRuntime), true
}

func (h *ShardedRouteHandler) ReportRemainingScalingTailSummary(cookie netns.Cookie, reason string) {
	shard, ok := h.lookupShard(shardKey{cookie: cookie})
	if !ok || shard == nil || shard.handler == nil {
		return
	}
	reporter, ok := shard.handler.(RemainingScalingTailShardReporter)
	if !ok {
		return
	}
	reporter.ReportRemainingScalingTailShardSummary(reason)
}

func (h *ShardedRouteHandler) ProcessedCount() uint64 {
	var processed uint64
	h.shards.Range(func(_, value any) bool {
		processed += value.(*shardRuntime).state.processed.Load()
		return true
	})
	return processed
}

func (h *ShardedRouteHandler) ProcessedCountForShard(cookie netns.Cookie, tableID uint32) uint64 {
	key := shardKey{cookie: cookie}
	if shard, ok := h.shards.Load(key); ok {
		return shard.(*shardRuntime).state.processed.Load()
	}
	return 0
}

func (h *ShardedRouteHandler) WaitProcessed(target uint64, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for {
		if h.ProcessedCount() >= target {
			return true
		}
		if h.ctx != nil {
			select {
			case <-h.ctx.Done():
				return false
			default:
			}
		}
		if time.Now().After(deadline) {
			return h.ProcessedCount() >= target
		}
		time.Sleep(200 * time.Microsecond)
	}
}

func (h *ShardedRouteHandler) WaitProcessedForShard(cookie netns.Cookie, tableID uint32, target uint64, timeout time.Duration) bool {
	key := shardKey{cookie: cookie}
	shard := h.getOrCreateShard(key, tableID)
	deadline := time.Now().Add(timeout)
	for {
		if shard.state.processed.Load() >= target {
			return true
		}
		if h.ctx != nil {
			select {
			case <-h.ctx.Done():
				return false
			default:
			}
		}
		if time.Now().After(deadline) {
			return shard.state.processed.Load() >= target
		}
		time.Sleep(200 * time.Microsecond)
	}
}

func (h *ShardedRouteHandler) SyncShard(cookie netns.Cookie, tableID uint32, timeout time.Duration) bool {
	key := shardKey{cookie: cookie}
	shard, ok := h.lookupShard(key)
	if !ok {
		return true
	}
	target := shard.state.dispatched.Load()
	deadline := time.Now().Add(timeout)
	for {
		if shard.state.completed() >= target {
			return true
		}
		if h.ctx != nil {
			select {
			case <-h.ctx.Done():
				return false
			default:
			}
		}
		if time.Now().After(deadline) {
			return shard.state.completed() >= target
		}
		time.Sleep(200 * time.Microsecond)
	}
}

func (h *ShardedRouteHandler) EnableShardProfile(cookie netns.Cookie, tableID uint32) {
	key := shardKey{cookie: cookie}
	if _, loaded := h.profiles.LoadOrStore(key, &shardProfileCounter{}); !loaded {
		h.activeProfiles.Add(1)
	}
}

func (h *ShardedRouteHandler) DisableShardProfile(cookie netns.Cookie, tableID uint32) (ShardProfile, bool) {
	key := shardKey{cookie: cookie}
	profAny, ok := h.profiles.LoadAndDelete(key)
	if !ok || profAny == nil {
		return ShardProfile{}, false
	}
	h.activeProfiles.Add(^uint64(0))
	return profAny.(*shardProfileCounter).snapshot(), true
}

func (h *ShardedRouteHandler) recordProfile(key shardKey, enqueueBlockNS, queueWaitNS, handleNS, innerHandleNS, postHandleNS uint64, direct, ptr bool) {
	if h.activeProfiles.Load() == 0 {
		return
	}
	profAny, ok := h.profiles.Load(key)
	if !ok || profAny == nil {
		return
	}
	profAny.(*shardProfileCounter).record(enqueueBlockNS, queueWaitNS, handleNS, innerHandleNS, postHandleNS, direct, ptr)
}
