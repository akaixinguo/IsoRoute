package fpm

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
	"golang.org/x/sys/unix"
)

type ExecutorConfig struct {
	Count              int
	IngressCapacity    int
	MailboxBatch       int
	MailboxIdleTimeout time.Duration
	IngressDrainBudget int
	CPUs               []int
}

var executorDebugState struct {
	once      sync.Once
	enabled   bool
	apiURL    string
	sessionID string
	client    *http.Client
}

func loadExecutorDebugState() {
	executorDebugState.once.Do(func() {
		content, err := os.ReadFile(".dbg/executor-scaling-gap.env")
		if err != nil {
			return
		}
		executorDebugState.apiURL = "http://127.0.0.1:7777/event"
		executorDebugState.sessionID = "executor-scaling-gap"
		for _, line := range strings.Split(string(content), "\n") {
			if value, ok := strings.CutPrefix(line, "DEBUG_SERVER_URL="); ok {
				executorDebugState.apiURL = value
			} else if value, ok := strings.CutPrefix(line, "DEBUG_SESSION_ID="); ok {
				executorDebugState.sessionID = value
			}
		}
		executorDebugState.client = &http.Client{Timeout: 200 * time.Millisecond}
		executorDebugState.enabled = executorDebugState.apiURL != "" && executorDebugState.sessionID != ""
	})
}

func reportExecutorDebug(hypothesisID, location, msg string, data map[string]any) {
	loadExecutorDebugState()
	if !executorDebugState.enabled {
		return
	}
	payload := map[string]any{
		"sessionId":    executorDebugState.sessionID,
		"runId":        "pre-fix",
		"hypothesisId": hypothesisID,
		"location":     location,
		"msg":          msg,
		"data":         data,
		"ts":           time.Now().UnixMilli(),
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return
	}
	req, err := http.NewRequest(http.MethodPost, executorDebugState.apiURL, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := executorDebugState.client.Do(req)
	if err != nil {
		return
	}
	_ = resp.Body.Close()
}

func (c ExecutorConfig) withDefaults() ExecutorConfig {
	if c.Count <= 0 {
		c.Count = runtime.NumCPU()
		if c.Count <= 0 {
			c.Count = 1
		}
	}
	if c.IngressCapacity <= 0 {
		c.IngressCapacity = 512
	}
	if c.MailboxBatch <= 0 {
		c.MailboxBatch = 64
	}
	if c.MailboxIdleTimeout <= 0 {
		c.MailboxIdleTimeout = 3 * time.Second
	}
	if c.IngressDrainBudget <= 0 {
		c.IngressDrainBudget = 256
	}
	return c
}

type MailboxSnapshot struct {
	Cookie  netns.Cookie `json:"cookie"`
	Pending int          `json:"pending"`
	Active  bool         `json:"active"`
}

type ExecutorSnapshot struct {
	ID                    int               `json:"id"`
	CPU                   int               `json:"cpu"`
	IngressCapacity       int               `json:"ingress_capacity"`
	IngressDepth          int               `json:"ingress_depth"`
	ActiveMailboxes       int               `json:"active_mailboxes"`
	TotalMailboxes        int               `json:"total_mailboxes"`
	PendingRoutes         int               `json:"pending_routes"`
	MaxPendingRoutes      uint64            `json:"max_pending_routes"`
	RouteEvents           uint64            `json:"route_events"`
	ResetEvents           uint64            `json:"reset_events"`
	DroppedRoutes         uint64            `json:"dropped_routes"`
	BatchRuns             uint64            `json:"batch_runs"`
	BatchRoutes           uint64            `json:"batch_routes"`
	BatchMaxRoutes        uint64            `json:"batch_max_routes"`
	BatchExecNS           uint64            `json:"batch_exec_ns"`
	BatchExecMaxNS        uint64            `json:"batch_exec_max_ns"`
	BatchRequeues         uint64            `json:"batch_requeues"`
	BatchCompletes        uint64            `json:"batch_completes"`
	BatchEmptyPolls       uint64            `json:"batch_empty_polls"`
	IngressDrainCalls     uint64            `json:"ingress_drain_calls"`
	IngressDrains         uint64            `json:"ingress_drains"`
	IngressDrainEmpty     uint64            `json:"ingress_drain_empty"`
	IngressDrainMaxEvents uint64            `json:"ingress_drain_max_events"`
	IngressDrainNS        uint64            `json:"ingress_drain_ns"`
	IngressDrainMaxNS     uint64            `json:"ingress_drain_max_ns"`
	IngressEventsDrained  uint64            `json:"ingress_events_drained"`
	LoopTurns             uint64            `json:"loop_turns"`
	WorkTurns             uint64            `json:"work_turns"`
	IdleTurns             uint64            `json:"idle_turns"`
	DrainThenBatchTurns   uint64            `json:"drain_then_batch_turns"`
	DrainOnlyTurns        uint64            `json:"drain_only_turns"`
	BatchOnlyTurns        uint64            `json:"batch_only_turns"`
	SelectWakeups         uint64            `json:"select_wakeups"`
	SelectWakeIngress     uint64            `json:"select_wake_ingress"`
	SelectWakeSnapshot    uint64            `json:"select_wake_snapshot"`
	SelectWakeReclaim     uint64            `json:"select_wake_reclaim"`
	SelectWakeContext     uint64            `json:"select_wake_context"`
	SelectWakeFollowWork  uint64            `json:"select_wake_follow_work"`
	SelectWakeFollowIdle  uint64            `json:"select_wake_follow_idle"`
	SelectWaitNS          uint64            `json:"select_wait_ns"`
	SelectWaitMaxNS       uint64            `json:"select_wait_max_ns"`
	TopMailboxes          []MailboxSnapshot `json:"top_mailboxes,omitempty"`
}

type executorSnapshotRequest struct {
	topN  int
	reply chan ExecutorSnapshot
}

type executorEventKind uint8

const (
	executorEventRoute executorEventKind = iota
	executorEventReset
	executorEventMailboxReady
)

type executorEvent struct {
	kind           executorEventKind
	cookie         netns.Cookie
	mailbox        *routeMailbox
	next           *executorEvent
	update         route.Update
	profiled       bool
	enqueuedAt     time.Time
	enqueueBlockNS uint64
	done           chan error
}

var executorEventPool = sync.Pool{
	New: func() any {
		return &executorEvent{}
	},
}

func acquireExecutorEvent() *executorEvent {
	return executorEventPool.Get().(*executorEvent)
}

func releaseExecutorEvent(ev *executorEvent) {
	if ev == nil {
		return
	}
	ev.kind = 0
	ev.cookie = 0
	ev.mailbox = nil
	ev.next = nil
	ev.update = route.Update{}
	ev.profiled = false
	ev.enqueuedAt = time.Time{}
	ev.enqueueBlockNS = 0
	ev.done = nil
	executorEventPool.Put(ev)
}

type routeMailbox struct {
	cookie     netns.Cookie
	queue      []*executorEvent
	head       int
	tail       int
	size       int
	active     bool
	lastActive time.Time
	ready      atomic.Uint32
	remoteHead atomic.Pointer[executorEvent]
	remoteSize atomic.Uint64
}

func (m *routeMailbox) pending() int {
	return m.size
}

func (m *routeMailbox) totalPending() int {
	total := uint64(m.size) + m.remoteSize.Load()
	if total > uint64(^uint(0)>>1) {
		return int(^uint(0) >> 1)
	}
	return int(total)
}

func (m *routeMailbox) ensureCapacity(minCapacity int) {
	if len(m.queue) >= minCapacity {
		return
	}
	newCap := len(m.queue)
	if newCap == 0 {
		newCap = 1
	}
	for newCap < minCapacity {
		newCap *= 2
	}
	newQueue := make([]*executorEvent, newCap)
	for i := 0; i < m.size; i++ {
		if len(m.queue) == 0 {
			break
		}
		newQueue[i] = m.queue[(m.head+i)%len(m.queue)]
	}
	m.queue = newQueue
	m.head = 0
	m.tail = m.size
}

func (m *routeMailbox) push(ev *executorEvent) {
	beforeCap := len(m.queue)
	if beforeCap == 0 {
		m.ensureCapacity(1)
	}
	if m.size == len(m.queue) {
		m.ensureCapacity(m.size + 1)
	}
	m.queue[m.tail] = ev
	m.tail = (m.tail + 1) % len(m.queue)
	m.size++
	if afterCap := len(m.queue); afterCap != beforeCap {
		// #region debug-point A:mailbox-growth
		reportExecutorDebug("A", "internal/fpm/executor.go:routeMailbox.push", "[DEBUG] mailbox queue capacity grew", map[string]any{
			"cookie":           m.cookie,
			"before_cap":       beforeCap,
			"after_cap":        afterCap,
			"pending":          m.pending(),
			"event_bytes":      int(unsafe.Sizeof(executorEvent{})),
			"queue_slot_bytes": int(unsafe.Sizeof((*executorEvent)(nil))),
		})
		// #endregion
	}
}

func (m *routeMailbox) pushRemote(ev *executorEvent) {
	if ev == nil {
		return
	}
	ev.next = nil
	for {
		head := m.remoteHead.Load()
		ev.next = head
		if m.remoteHead.CompareAndSwap(head, ev) {
			m.remoteSize.Add(1)
			return
		}
	}
}

func (m *routeMailbox) swapRemote() *executorEvent {
	head := m.remoteHead.Swap(nil)
	if head == nil {
		return nil
	}
	count := uint64(0)
	for node := head; node != nil; node = node.next {
		count++
	}
	if count > 0 {
		m.remoteSize.Add(^uint64(count - 1))
	}
	return head
}

func (m *routeMailbox) pop() (*executorEvent, bool) {
	if m.size == 0 {
		return nil, false
	}
	ev := m.queue[m.head]
	m.queue[m.head] = nil
	m.head = (m.head + 1) % len(m.queue)
	m.size--
	if m.size == 0 {
		m.head = 0
		m.tail = 0
	}
	return ev, true
}

func (m *routeMailbox) clear() int {
	dropped := 0
	for i := 0; i < m.size; i++ {
		idx := (m.head + i) % len(m.queue)
		ev := m.queue[idx]
		if ev != nil && ev.kind == executorEventRoute {
			dropped++
		}
		releaseExecutorEvent(ev)
		m.queue[idx] = nil
	}
	m.head = 0
	m.tail = 0
	m.size = 0
	m.active = false
	m.lastActive = time.Now()
	return dropped
}

type activeMailboxQueue struct {
	items []*routeMailbox
	head  int
	tail  int
	size  int
}

func (q *activeMailboxQueue) pending() int {
	return q.size
}

func (q *activeMailboxQueue) ensureCapacity(minCapacity int) {
	if len(q.items) >= minCapacity {
		return
	}
	newCap := len(q.items)
	if newCap == 0 {
		newCap = 1
	}
	for newCap < minCapacity {
		newCap *= 2
	}
	newItems := make([]*routeMailbox, newCap)
	for i := 0; i < q.size; i++ {
		if len(q.items) == 0 {
			break
		}
		newItems[i] = q.items[(q.head+i)%len(q.items)]
	}
	q.items = newItems
	q.head = 0
	q.tail = q.size
}

func (q *activeMailboxQueue) push(mb *routeMailbox) {
	beforeCap := len(q.items)
	if beforeCap == 0 {
		q.ensureCapacity(1)
	}
	if q.size == len(q.items) {
		q.ensureCapacity(q.size + 1)
	}
	q.items[q.tail] = mb
	q.tail = (q.tail + 1) % len(q.items)
	q.size++
	if afterCap := len(q.items); afterCap != beforeCap {
		// #region debug-point B:active-queue-growth
		reportExecutorDebug("B", "internal/fpm/executor.go:activeMailboxQueue.push", "[DEBUG] active mailbox queue capacity grew", map[string]any{
			"before_cap": beforeCap,
			"after_cap":  afterCap,
			"pending":    q.pending(),
		})
		// #endregion
	}
}

func (q *activeMailboxQueue) pop() (*routeMailbox, bool) {
	if q.size == 0 {
		return nil, false
	}
	mb := q.items[q.head]
	q.items[q.head] = nil
	q.head = (q.head + 1) % len(q.items)
	q.size--
	if q.size == 0 {
		q.head = 0
		q.tail = 0
	}
	return mb, true
}

type routeExecutor struct {
	id                    int
	handler               *ShardedRouteHandler
	ingress               chan *executorEvent
	snapshotReq           chan executorSnapshotRequest
	mailboxes             map[netns.Cookie]*routeMailbox
	active                activeMailboxQueue
	mailboxBatch          int
	mailboxIdleTimeout    time.Duration
	ingressDrainBudget    int
	cpu                   int
	mailboxInitCap        int
	activeMailboxCount    int
	pendingRoutes         atomic.Int64
	maxPendingRoutes      atomic.Uint64
	routeEvents           uint64
	resetEvents           uint64
	droppedRoutes         uint64
	batchRuns             uint64
	batchRoutes           uint64
	batchMaxRoutes        uint64
	batchExecNS           uint64
	batchExecMaxNS        uint64
	batchRequeues         uint64
	batchCompletes        uint64
	batchEmptyPolls       uint64
	ingressDrainCalls     uint64
	ingressDrains         uint64
	ingressDrainEmpty     uint64
	ingressDrainMaxEvents uint64
	ingressDrainNS        uint64
	ingressDrainMaxNS     uint64
	ingressEvents         uint64
	loopTurns             uint64
	workTurns             uint64
	idleTurns             uint64
	drainThenBatchTurns   uint64
	drainOnlyTurns        uint64
	batchOnlyTurns        uint64
	selectWakeups         uint64
	selectWakeIngress     uint64
	selectWakeSnapshot    uint64
	selectWakeReclaim     uint64
	selectWakeContext     uint64
	selectWakeFollowWork  uint64
	selectWakeFollowIdle  uint64
	selectWaitNS          uint64
	selectWaitMaxNS       uint64
	selectWakePending     bool
	debugLastBacklogLog   time.Time
}

func newRouteExecutor(id int, cfg ExecutorConfig, handler *ShardedRouteHandler) *routeExecutor {
	cpu := -1
	if len(cfg.CPUs) > 0 {
		cpu = cfg.CPUs[id%len(cfg.CPUs)]
	}
	mailboxInitCap := cfg.MailboxBatch
	if mailboxInitCap < 16 {
		mailboxInitCap = 16
	}
	if cfg.IngressCapacity > 0 && mailboxInitCap > cfg.IngressCapacity {
		mailboxInitCap = cfg.IngressCapacity
	}
	if mailboxInitCap <= 0 {
		mailboxInitCap = 16
	}
	activeInitCap := cfg.IngressCapacity / 4
	if activeInitCap < 64 {
		activeInitCap = 64
	}
	if activeInitCap > cfg.IngressCapacity && cfg.IngressCapacity > 0 {
		activeInitCap = cfg.IngressCapacity
	}
	if activeInitCap <= 0 {
		activeInitCap = 64
	}
	exec := &routeExecutor{
		id:                 id,
		handler:            handler,
		ingress:            make(chan *executorEvent, cfg.IngressCapacity),
		snapshotReq:        make(chan executorSnapshotRequest, 1),
		mailboxes:          make(map[netns.Cookie]*routeMailbox, activeInitCap),
		active:             activeMailboxQueue{items: make([]*routeMailbox, activeInitCap)},
		mailboxBatch:       cfg.MailboxBatch,
		mailboxIdleTimeout: cfg.MailboxIdleTimeout,
		ingressDrainBudget: cfg.IngressDrainBudget,
		cpu:                cpu,
		mailboxInitCap:     mailboxInitCap,
	}
	// #region debug-point C:executor-init
	reportExecutorDebug("C", "internal/fpm/executor.go:newRouteExecutor", "[DEBUG] executor initialized", map[string]any{
		"executor_id":       id,
		"cpu":               cpu,
		"ingress_capacity":  cfg.IngressCapacity,
		"mailbox_batch":     cfg.MailboxBatch,
		"mailbox_init_cap":  mailboxInitCap,
		"active_init_cap":   activeInitCap,
		"ingress_drain":     cfg.IngressDrainBudget,
		"mailbox_idle_ms":   cfg.MailboxIdleTimeout.Milliseconds(),
		"event_bytes":       int(unsafe.Sizeof(executorEvent{})),
		"queue_slot_bytes":  int(unsafe.Sizeof((*executorEvent)(nil))),
		"mailbox_ptr_bytes": int(unsafe.Sizeof(routeMailbox{})),
	})
	// #endregion
	return exec
}

func (e *routeExecutor) run(ctx context.Context) {
	if e.cpu >= 0 {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		var set unix.CPUSet
		set.Set(e.cpu)
		_ = unix.SchedSetaffinity(0, &set)
	}

	reclaimTicker := time.NewTicker(time.Second)
	defer reclaimTicker.Stop()

	for {
		e.serveSnapshotRequests(2)
		drained := e.drainIngress(e.currentIngressDrainLimit())
		ranBatch, batchProcessed := e.runOneMailboxBatch()
		if drained > 0 || batchProcessed > 0 {
			e.recordLoopTurn(drained, batchProcessed, false)
		}
		if ranBatch {
			e.serveSnapshotRequests(1)
			select {
			case <-reclaimTicker.C:
				e.reclaimIdleMailboxes()
			default:
			}
			continue
		}
		if drained > 0 {
			select {
			case <-reclaimTicker.C:
				e.reclaimIdleMailboxes()
			default:
			}
			continue
		}

		e.recordLoopTurn(drained, batchProcessed, true)
		waitStart := time.Now()
		select {
		case <-ctx.Done():
			e.recordSelectWake(waitStart, &e.selectWakeContext)
			return
		case req := <-e.snapshotReq:
			e.recordSelectWake(waitStart, &e.selectWakeSnapshot)
			req.reply <- e.snapshotState(req.topN)
			close(req.reply)
		case <-reclaimTicker.C:
			e.recordSelectWake(waitStart, &e.selectWakeReclaim)
			e.reclaimIdleMailboxes()
		case ev := <-e.ingress:
			e.recordSelectWake(waitStart, &e.selectWakeIngress)
			e.acceptEvent(ev)
		}
	}
}

func (e *routeExecutor) recordSelectWake(waitStart time.Time, target *uint64) {
	waitNS := uint64(0)
	if !waitStart.IsZero() {
		waitNS = uint64(time.Since(waitStart))
		e.selectWaitNS += waitNS
		if waitNS > e.selectWaitMaxNS {
			e.selectWaitMaxNS = waitNS
		}
	}
	e.selectWakeups++
	if target != nil {
		*target = *target + 1
	}
	e.selectWakePending = true
}

func (e *routeExecutor) recordIngressDrain(start time.Time, drained int) {
	elapsedNS := uint64(0)
	if !start.IsZero() {
		elapsedNS = uint64(time.Since(start))
		e.ingressDrainNS += elapsedNS
		if elapsedNS > e.ingressDrainMaxNS {
			e.ingressDrainMaxNS = elapsedNS
		}
	}
	e.ingressDrainCalls++
	if drained == 0 {
		e.ingressDrainEmpty++
		return
	}
	e.ingressDrains++
	e.ingressEvents += uint64(drained)
	if uint64(drained) > e.ingressDrainMaxEvents {
		e.ingressDrainMaxEvents = uint64(drained)
	}
}

func (e *routeExecutor) recordBatchExec(start time.Time, processed int) {
	if processed <= 0 {
		return
	}
	elapsedNS := uint64(0)
	if !start.IsZero() {
		elapsedNS = uint64(time.Since(start))
		e.batchExecNS += elapsedNS
		if elapsedNS > e.batchExecMaxNS {
			e.batchExecMaxNS = elapsedNS
		}
	}
	if uint64(processed) > e.batchMaxRoutes {
		e.batchMaxRoutes = uint64(processed)
	}
}

func (e *routeExecutor) recordLoopTurn(drained, batchProcessed int, blocked bool) {
	e.loopTurns++
	didWork := drained > 0 || batchProcessed > 0
	if didWork {
		e.workTurns++
		switch {
		case drained > 0 && batchProcessed > 0:
			e.drainThenBatchTurns++
		case drained > 0:
			e.drainOnlyTurns++
		case batchProcessed > 0:
			e.batchOnlyTurns++
		}
	} else if blocked {
		e.idleTurns++
	}
	if !e.selectWakePending {
		return
	}
	switch {
	case didWork:
		e.selectWakeFollowWork++
		e.selectWakePending = false
	case blocked:
		e.selectWakeFollowIdle++
		e.selectWakePending = false
	}
}

func (e *routeExecutor) currentIngressDrainLimit() int {
	limit := e.ingressDrainBudget
	if limit <= 0 {
		limit = 1
	}
	queued := len(e.ingress)
	ingressCap := cap(e.ingress)
	if e.activeMailboxCount == 0 {
		// When an executor receives a cold burst, move more events out of the
		// ingress channel immediately so the work becomes visible to mailbox
		// scheduling sooner.
		if queued >= limit {
			if ingressCap > 0 {
				return minInt(ingressCap, limit*2)
			}
			return limit * 2
		}
		return limit
	}

	// Keep mailbox-first as the default, but allow a bounded ingress burst when
	// only a couple of mailboxes are hot and the executor ingress is piling up.
	if e.activeMailboxCount <= 2 {
		if ingressCap > 0 && queued >= ingressCap/2 {
			return minInt(limit, 16)
		}
		if queued >= e.mailboxBatch {
			return minInt(limit, 4)
		}
	}
	return 1
}

func (e *routeExecutor) currentMailboxRunLimit(mb *routeMailbox) int {
	pending := mb.pending()
	if pending <= 0 {
		return 0
	}

	limit := e.mailboxBatch
	if limit <= 0 {
		limit = 1
	}
	if pending < limit {
		limit = pending
	}

	// If only one or two mailboxes are active on this executor, we can afford
	// a larger burst to reduce local hot-key spikes without broad fairness loss.
	burstLimit := limit
	switch {
	case e.activeMailboxCount <= 1:
		burstLimit = e.mailboxBatch * 4
	case e.activeMailboxCount == 2:
		burstLimit = e.mailboxBatch * 2
	}
	if burstLimit <= 0 {
		burstLimit = limit
	}
	if burstLimit > pending {
		burstLimit = pending
	}
	if burstLimit > limit {
		limit = burstLimit
	}
	return limit
}

func (e *routeExecutor) drainIngress(limit int) int {
	start := time.Now()
	drained := 0
	for i := 0; i < limit; i++ {
		select {
		case ev := <-e.ingress:
			drained += e.acceptEvent(ev)
		default:
			e.recordIngressDrain(start, drained)
			return drained
		}
	}
	e.recordIngressDrain(start, drained)
	return drained
}

func (e *routeExecutor) serveSnapshotRequests(limit int) {
	for i := 0; i < limit; i++ {
		select {
		case req := <-e.snapshotReq:
			req.reply <- e.snapshotState(req.topN)
			close(req.reply)
		default:
			return
		}
	}
}

func (e *routeExecutor) acceptEvent(ev *executorEvent) int {
	if ev == nil {
		return 0
	}
	if ev.kind == executorEventReset {
		e.resetEvents++
		err := e.handleReset(ev.cookie)
		if ev.done != nil {
			ev.done <- err
			close(ev.done)
		}
		releaseExecutorEvent(ev)
		return 0
	}
	if ev.kind == executorEventMailboxReady {
		drained := e.acceptMailboxReady(ev.mailbox)
		releaseExecutorEvent(ev)
		return drained
	}

	e.routeEvents++
	mb := e.getOrCreateMailbox(ev.cookie)
	mb.push(ev)
	e.pendingRoutes.Add(1)
	e.updateMaxPendingRoutes()
	if !mb.active {
		mb.ready.Store(1)
		mb.active = true
		e.active.push(mb)
		e.activeMailboxCount++
	}
	if cap(e.ingress) > 0 && len(e.ingress) >= cap(e.ingress)/2 && time.Since(e.debugLastBacklogLog) >= 200*time.Millisecond {
		e.debugLastBacklogLog = time.Now()
		// #region debug-point D:executor-backlog
		reportExecutorDebug("D", "internal/fpm/executor.go:acceptEvent", "[DEBUG] executor backlog exceeded half ingress capacity", map[string]any{
			"executor_id":      e.id,
			"ingress_depth":    len(e.ingress),
			"ingress_capacity": cap(e.ingress),
			"pending_routes":   e.pendingRoutes.Load(),
			"active_mailboxes": e.activeMailboxCount,
			"total_mailboxes":  len(e.mailboxes),
			"route_events":     e.routeEvents,
			"batch_routes":     e.batchRoutes,
			"ingress_events":   e.ingressEvents,
			"event_bytes":      int(unsafe.Sizeof(executorEvent{})),
			"queue_slot_bytes": int(unsafe.Sizeof((*executorEvent)(nil))),
		})
		// #endregion
	}
	return 1
}

func (e *routeExecutor) getOrCreateMailbox(cookie netns.Cookie) *routeMailbox {
	if mb, ok := e.mailboxes[cookie]; ok {
		return mb
	}
	if shard, ok := e.handler.lookupShard(shardKey{cookie: cookie}); ok {
		if mb := shard.mailbox.Load(); mb != nil {
			e.mailboxes[cookie] = mb
			return mb
		}
	}
	mb := &routeMailbox{
		cookie:     cookie,
		queue:      make([]*executorEvent, e.mailboxInitCap),
		lastActive: time.Now(),
	}
	e.mailboxes[cookie] = mb
	return mb
}

func (e *routeExecutor) bindMailbox(mb *routeMailbox) *routeMailbox {
	if mb == nil {
		return nil
	}
	if existing, ok := e.mailboxes[mb.cookie]; ok {
		return existing
	}
	e.mailboxes[mb.cookie] = mb
	return mb
}

func (e *routeExecutor) acceptMailboxReady(mb *routeMailbox) int {
	mb = e.bindMailbox(mb)
	if mb == nil {
		return 0
	}
	drained := e.moveRemoteToLocal(mb)
	if drained == 0 {
		e.tryDeactivateMailbox(mb)
		return 0
	}
	e.routeEvents += uint64(drained)
	if !mb.active && mb.pending() > 0 {
		mb.active = true
		e.active.push(mb)
		e.activeMailboxCount++
	}
	return drained
}

func (e *routeExecutor) moveRemoteToLocal(mb *routeMailbox) int {
	mb = e.bindMailbox(mb)
	if mb == nil {
		return 0
	}
	head := mb.swapRemote()
	if head == nil {
		return 0
	}
	var rev *executorEvent
	count := 0
	for head != nil {
		next := head.next
		head.next = rev
		rev = head
		head = next
		count++
	}
	for rev != nil {
		next := rev.next
		rev.next = nil
		mb.push(rev)
		rev = next
	}
	return count
}

func (e *routeExecutor) dropRemoteMailbox(mb *routeMailbox) int {
	mb = e.bindMailbox(mb)
	if mb == nil {
		return 0
	}
	head := mb.swapRemote()
	dropped := 0
	for head != nil {
		next := head.next
		head.next = nil
		if head.kind == executorEventRoute {
			dropped++
		}
		releaseExecutorEvent(head)
		head = next
	}
	return dropped
}

// testHookAfterMailboxReadyReset is nil in production. Tests may set it to
// deterministically exercise the narrow race window inside
// tryDeactivateMailbox between mb.ready.Store(0) and the subsequent
// moveRemoteToLocal check.
var testHookAfterMailboxReadyReset func(*routeMailbox)

func (e *routeExecutor) tryDeactivateMailbox(mb *routeMailbox) bool {
	mb = e.bindMailbox(mb)
	if mb == nil {
		return false
	}
	if mb.pending() > 0 {
		return false
	}
	if moved := e.moveRemoteToLocal(mb); moved > 0 {
		e.routeEvents += uint64(moved)
		if !mb.active {
			mb.active = true
			e.activeMailboxCount++
		}
		e.active.push(mb)
		return false
	}
	if mb.active && e.activeMailboxCount > 0 {
		e.activeMailboxCount--
	}
	mb.active = false
	mb.lastActive = time.Now()
	mb.ready.Store(0)
	if testHookAfterMailboxReadyReset != nil {
		// Test-only seam: lets tests deterministically inject a racing
		// producer's pushRemote+ready.CompareAndSwap(0, 1) into the exact
		// window this function's own race-handling logic is defending
		// against, instead of relying on goroutine scheduling luck.
		testHookAfterMailboxReadyReset(mb)
	}
	if moved := e.moveRemoteToLocal(mb); moved > 0 {
		// A producer's pushRemote raced with our Store(0)/moveRemoteToLocal
		// above and is now visible to us: moved > 0 already proves there is
		// real pending work sitting in mb's local queue. That work must be
		// scheduled regardless of who wins the mb.ready CAS below, because
		// mb.active/e.active membership (not mb.ready) is what actually
		// gates whether this executor will ever look at the mailbox again.
		//
		// The previous version only reactivated the mailbox when it also
		// won mb.ready.CompareAndSwap(0, 1). When that CAS lost (a racing
		// producer had already flipped ready to 1 and is relying on us,
		// the current owner of the drained data, to process it), this
		// function fell through to `return true`, silently reporting
		// "successfully deactivated" while leaving moved-in routes stuck
		// in mb.queue with active=false and no entry in e.active. Nothing
		// ever revisits such a mailbox again: the producer's own
		// mailboxReady token later finds the remote queue empty (we just
		// drained it) and calls tryDeactivateMailbox again, which now
		// returns false immediately via the pending()>0 guard at the top
		// without fixing anything. The mailbox is orphaned permanently.
		e.routeEvents += uint64(moved)
		mb.active = true
		e.active.push(mb)
		e.activeMailboxCount++
		mb.ready.CompareAndSwap(0, 1)
		return false
	}
	return true
}

func (e *routeExecutor) updateMaxPendingRoutes() {
	current := uint64(e.pendingRoutes.Load())
	for {
		maxCurrent := e.maxPendingRoutes.Load()
		if current <= maxCurrent {
			return
		}
		if e.maxPendingRoutes.CompareAndSwap(maxCurrent, current) {
			return
		}
	}
}

func (e *routeExecutor) handleReset(cookie netns.Cookie) error {
	mb, ok := e.mailboxes[cookie]
	if !ok {
		if shard, found := e.handler.lookupShard(shardKey{cookie: cookie}); found {
			mb = shard.mailbox.Load()
			ok = mb != nil
		}
	}
	if ok && mb != nil {
		wasActive := mb.active
		dropped := mb.clear()
		if remote := e.dropRemoteMailbox(mb); remote > 0 {
			dropped += remote
		}
		if dropped > 0 {
			e.pendingRoutes.Add(int64(-dropped))
			e.droppedRoutes += uint64(dropped)
			if shard, ok := e.handler.lookupShard(shardKey{cookie: cookie}); ok {
				shard.state.dropped.Add(uint64(dropped))
			}
		}
		mb.ready.Store(0)
		if wasActive && e.activeMailboxCount > 0 {
			e.activeMailboxCount--
		}
	}
	if shard, ok := e.handler.lookupShard(shardKey{cookie: cookie}); ok && shard.resetRuntime != nil {
		shard.resetRuntime()
	}
	return e.handler.cleanupCookieState(cookie)
}

func (e *routeExecutor) runOneMailboxBatch() (bool, int) {
	mb, ok := e.active.pop()
	if !ok {
		return false, 0
	}
	if mb == nil || !mb.active || mb.pending() == 0 {
		e.batchEmptyPolls++
		if mb != nil {
			if mb.active && e.activeMailboxCount > 0 {
				e.activeMailboxCount--
			}
			mb.active = false
			mb.lastActive = time.Now()
		}
		return true, 0
	}

	limit := e.currentMailboxRunLimit(mb)
	start := time.Now()
	processed := 0
	for i := 0; i < limit; i++ {
		ev, ok := mb.pop()
		if !ok {
			break
		}
		e.pendingRoutes.Add(-1)
		e.handleRouteEvent(ev)
		processed++
	}
	if processed > 0 {
		e.batchRuns++
		e.batchRoutes += uint64(processed)
		e.recordBatchExec(start, processed)
	}

	if mb.pending() > 0 {
		if processed > 0 {
			e.batchRequeues++
		}
		e.active.push(mb)
	} else {
		if e.tryDeactivateMailbox(mb) {
			if processed > 0 {
				e.batchCompletes++
			}
		} else if processed > 0 {
			e.batchRequeues++
		}
	}
	return true, processed
}

func (e *routeExecutor) handleRouteEvent(ev *executorEvent) {
	if ev == nil {
		return
	}
	key := shardKey{cookie: ev.cookie}
	shard := e.handler.getOrCreateShard(key, ev.update.TableID)
	e.handler.handleQueuedRoute(key, shard, ev.cookie, ev.update, ev.profiled, ev.enqueuedAt, ev.enqueueBlockNS)
	releaseExecutorEvent(ev)
}

func (e *routeExecutor) reclaimIdleMailboxes() {
	if e.mailboxIdleTimeout <= 0 {
		return
	}
	now := time.Now()
	for cookie, mb := range e.mailboxes {
		if mb == nil || mb.active || mb.pending() > 0 {
			continue
		}
		if now.Sub(mb.lastActive) >= e.mailboxIdleTimeout {
			delete(e.mailboxes, cookie)
		}
	}
}

func (e *routeExecutor) snapshot(ctx context.Context, topN int) (ExecutorSnapshot, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	reply := make(chan ExecutorSnapshot, 1)
	req := executorSnapshotRequest{
		topN:  topN,
		reply: reply,
	}
	select {
	case e.snapshotReq <- req:
	case <-ctx.Done():
		return ExecutorSnapshot{}, ctx.Err()
	}
	select {
	case snap := <-reply:
		return snap, nil
	case <-ctx.Done():
		return ExecutorSnapshot{}, ctx.Err()
	}
}

func (e *routeExecutor) snapshotState(topN int) ExecutorSnapshot {
	snap := ExecutorSnapshot{
		ID:                    e.id,
		CPU:                   e.cpu,
		IngressCapacity:       cap(e.ingress),
		IngressDepth:          len(e.ingress),
		ActiveMailboxes:       e.activeMailboxCount,
		TotalMailboxes:        len(e.mailboxes),
		PendingRoutes:         int(e.pendingRoutes.Load()),
		MaxPendingRoutes:      e.maxPendingRoutes.Load(),
		RouteEvents:           e.routeEvents,
		ResetEvents:           e.resetEvents,
		DroppedRoutes:         e.droppedRoutes,
		BatchRuns:             e.batchRuns,
		BatchRoutes:           e.batchRoutes,
		BatchMaxRoutes:        e.batchMaxRoutes,
		BatchExecNS:           e.batchExecNS,
		BatchExecMaxNS:        e.batchExecMaxNS,
		BatchRequeues:         e.batchRequeues,
		BatchCompletes:        e.batchCompletes,
		BatchEmptyPolls:       e.batchEmptyPolls,
		IngressDrainCalls:     e.ingressDrainCalls,
		IngressDrains:         e.ingressDrains,
		IngressDrainEmpty:     e.ingressDrainEmpty,
		IngressDrainMaxEvents: e.ingressDrainMaxEvents,
		IngressDrainNS:        e.ingressDrainNS,
		IngressDrainMaxNS:     e.ingressDrainMaxNS,
		IngressEventsDrained:  e.ingressEvents,
		LoopTurns:             e.loopTurns,
		WorkTurns:             e.workTurns,
		IdleTurns:             e.idleTurns,
		DrainThenBatchTurns:   e.drainThenBatchTurns,
		DrainOnlyTurns:        e.drainOnlyTurns,
		BatchOnlyTurns:        e.batchOnlyTurns,
		SelectWakeups:         e.selectWakeups,
		SelectWakeIngress:     e.selectWakeIngress,
		SelectWakeSnapshot:    e.selectWakeSnapshot,
		SelectWakeReclaim:     e.selectWakeReclaim,
		SelectWakeContext:     e.selectWakeContext,
		SelectWakeFollowWork:  e.selectWakeFollowWork,
		SelectWakeFollowIdle:  e.selectWakeFollowIdle,
		SelectWaitNS:          e.selectWaitNS,
		SelectWaitMaxNS:       e.selectWaitMaxNS,
	}
	if topN <= 0 {
		return snap
	}

	mailboxes := make([]MailboxSnapshot, 0, len(e.mailboxes))
	for _, mb := range e.mailboxes {
		if mb == nil {
			continue
		}
		pending := mb.pending()
		remotePending := int(mb.remoteSize.Load())
		pending += remotePending
		if pending <= 0 {
			continue
		}
		mailboxes = append(mailboxes, MailboxSnapshot{
			Cookie:  mb.cookie,
			Pending: pending,
			Active:  mb.active,
		})
	}
	sort.Slice(mailboxes, func(i, j int) bool {
		if mailboxes[i].Pending == mailboxes[j].Pending {
			return mailboxes[i].Cookie < mailboxes[j].Cookie
		}
		return mailboxes[i].Pending > mailboxes[j].Pending
	})
	if topN < len(mailboxes) {
		mailboxes = mailboxes[:topN]
	}
	snap.TopMailboxes = mailboxes
	return snap
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}
