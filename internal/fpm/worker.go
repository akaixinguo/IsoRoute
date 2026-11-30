package fpm

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
	"golang.org/x/sys/unix"
)

var fpmThroughputDebugState struct {
	once      sync.Once
	enabled   bool
	apiURL    string
	sessionID string
	client    *http.Client
}

var remainingScalingTailDebugState struct {
	once      sync.Once
	enabled   bool
	apiURL    string
	sessionID string
	client    *http.Client
}

var rawSyscallTailDebugState struct {
	once      sync.Once
	enabled   bool
	apiURL    string
	sessionID string
	client    *http.Client
}

func loadFPMThroughputDebugState() {
	fpmThroughputDebugState.once.Do(func() {
		content, err := os.ReadFile(".dbg/fpm-throughput-low.env")
		if err != nil {
			return
		}
		fpmThroughputDebugState.apiURL = "http://127.0.0.1:7777/event"
		fpmThroughputDebugState.sessionID = "fpm-throughput-low"
		for _, line := range strings.Split(string(content), "\n") {
			if value, ok := strings.CutPrefix(line, "DEBUG_SERVER_URL="); ok {
				fpmThroughputDebugState.apiURL = value
			} else if value, ok := strings.CutPrefix(line, "DEBUG_SESSION_ID="); ok {
				fpmThroughputDebugState.sessionID = value
			}
		}
		fpmThroughputDebugState.client = &http.Client{Timeout: 200 * time.Millisecond}
		fpmThroughputDebugState.enabled = fpmThroughputDebugState.apiURL != "" && fpmThroughputDebugState.sessionID != ""
	})
}

func reportFPMThroughputDebug(hypothesisID, location, msg string, data map[string]any) {
	loadFPMThroughputDebugState()
	if !fpmThroughputDebugState.enabled {
		return
	}
	payload := map[string]any{
		"sessionId":    fpmThroughputDebugState.sessionID,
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
	req, err := http.NewRequest(http.MethodPost, fpmThroughputDebugState.apiURL, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := fpmThroughputDebugState.client.Do(req)
	if err != nil {
		return
	}
	_ = resp.Body.Close()
}

func loadRemainingScalingTailDebugState() {
	remainingScalingTailDebugState.once.Do(func() {
		content, err := os.ReadFile(".dbg/remaining-scaling-tail.env")
		if err != nil {
			return
		}
		remainingScalingTailDebugState.apiURL = "http://127.0.0.1:7777/event"
		remainingScalingTailDebugState.sessionID = "remaining-scaling-tail"
		for _, line := range strings.Split(string(content), "\n") {
			if value, ok := strings.CutPrefix(line, "DEBUG_SERVER_URL="); ok {
				remainingScalingTailDebugState.apiURL = value
			} else if value, ok := strings.CutPrefix(line, "DEBUG_SESSION_ID="); ok {
				remainingScalingTailDebugState.sessionID = value
			}
		}
		remainingScalingTailDebugState.client = &http.Client{Timeout: 200 * time.Millisecond}
		remainingScalingTailDebugState.enabled = remainingScalingTailDebugState.apiURL != "" && remainingScalingTailDebugState.sessionID != ""
	})
}

func reportRemainingScalingTailDebug(hypothesisID, location, msg string, data map[string]any) {
	loadRemainingScalingTailDebugState()
	if !remainingScalingTailDebugState.enabled {
		return
	}
	payload := map[string]any{
		"sessionId":    remainingScalingTailDebugState.sessionID,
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
	req, err := http.NewRequest(http.MethodPost, remainingScalingTailDebugState.apiURL, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := remainingScalingTailDebugState.client.Do(req)
	if err != nil {
		return
	}
	_ = resp.Body.Close()
}

func loadRawSyscallTailDebugState() {
	rawSyscallTailDebugState.once.Do(func() {
		content, err := os.ReadFile(".dbg/raw-syscall-tail.env")
		if err != nil {
			return
		}
		rawSyscallTailDebugState.apiURL = "http://127.0.0.1:7777/event"
		rawSyscallTailDebugState.sessionID = "raw-syscall-tail"
		for _, line := range strings.Split(string(content), "\n") {
			if value, ok := strings.CutPrefix(line, "DEBUG_SERVER_URL="); ok {
				rawSyscallTailDebugState.apiURL = value
			} else if value, ok := strings.CutPrefix(line, "DEBUG_SESSION_ID="); ok {
				rawSyscallTailDebugState.sessionID = value
			}
		}
		rawSyscallTailDebugState.client = &http.Client{Timeout: 200 * time.Millisecond}
		rawSyscallTailDebugState.enabled = rawSyscallTailDebugState.apiURL != "" && rawSyscallTailDebugState.sessionID != ""
	})
}

func reportRawSyscallTailDebug(hypothesisID, location, msg string, data map[string]any) {
	loadRawSyscallTailDebugState()
	if !rawSyscallTailDebugState.enabled {
		return
	}
	payload := map[string]any{
		"sessionId":    rawSyscallTailDebugState.sessionID,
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
	req, err := http.NewRequest(http.MethodPost, rawSyscallTailDebugState.apiURL, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := rawSyscallTailDebugState.client.Do(req)
	if err != nil {
		return
	}
	_ = resp.Body.Close()
}

// Worker handles a single FPM connection.
type Worker struct {
	conn         net.Conn
	cookie       netns.Cookie
	handler      RouteHandler
	boundHandler BoundRouteHandler
	boundTableID uint32
	filter       route.Filter
	logger       *slog.Logger
	decoder      *Decoder
	cpu          int
	canary       *CanaryMonitor
	inlineHandle bool

	// 统计
	routesReceived             uint64
	routesFiltered             uint64
	routesHandled              uint64
	errors                     uint64
	debugStart                 time.Time
	debugHandleNS              uint64
	debugDecodeNS              uint64
	debugMaxDecodeNS           uint64
	debugHandleWallNS          uint64
	debugMaxHandleWallNS       uint64
	debugPostHandleGapNS       uint64
	debugMaxPostHandleGapNS    uint64
	debugNoSpace               uint64
	debugLogged                bool
	debugEnabled               bool
	debugLogEnabled            bool
	firstRecvAt                time.Time
	lastRecvAt                 time.Time
	firstHandleAt              time.Time
	lastHandleAt               time.Time
	lastHandleDoneAt           time.Time
	lastProgressAt             time.Time
	lastProgressHandled        uint64
	firstBindRouteNS           uint64
	firstRouteCallNS           uint64
	firstBindFactoryNS         uint64
	firstBindStoreNS           uint64
	firstBindCreateNS          uint64
	firstRouteBreakdownReady   bool
	firstDirectPtrNS           uint64
	firstRouteTableID          uint32
	firstManagerBreakdownReady bool
}

// WorkerConfig holds configuration for a Worker.
type WorkerConfig struct {
	Conn         net.Conn
	Cookie       netns.Cookie
	Handler      RouteHandler
	Filter       route.Filter
	Logger       *slog.Logger
	CPU          int
	Canary       *CanaryMonitor
	InlineHandle bool
}

// WorkerStats holds statistics for a Worker.
type WorkerStats struct {
	RoutesReceived uint64
	RoutesFiltered uint64
	RoutesHandled  uint64
	Errors         uint64
}

type WorkerSnapshot struct {
	Remote string       `json:"remote"`
	Cookie netns.Cookie `json:"cookie"`
	CPU    int          `json:"cpu"`
	Stats  WorkerStats  `json:"stats"`
}

// NewWorker creates a new FPM worker.
func NewWorker(config WorkerConfig) *Worker {
	logger := config.Logger
	if logger == nil {
		logger = slog.Default()
	}
	loadFPMThroughputDebugState()
	loadRemainingScalingTailDebugState()
	loadRawSyscallTailDebugState()

	filter := config.Filter
	if filter == nil {
		filter = route.AllowAll()
	}

	return &Worker{
		conn:            config.Conn,
		cookie:          config.Cookie,
		handler:         config.Handler,
		filter:          filter,
		logger:          logger,
		decoder:         NewDecoder(config.Conn),
		cpu:             config.CPU,
		canary:          config.Canary,
		inlineHandle:    config.InlineHandle,
		debugEnabled:    fpmThroughputDebugState.enabled || remainingScalingTailDebugState.enabled || rawSyscallTailDebugState.enabled,
		debugLogEnabled: logger.Enabled(context.Background(), slog.LevelDebug),
	}
}

// Run processes FPM messages until the connection is closed or ctx is cancelled.
func (w *Worker) Run(ctx context.Context) (err error) {
	if w.cpu >= 0 {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		var set unix.CPUSet
		set.Set(w.cpu)
		if affinityErr := unix.SchedSetaffinity(0, &set); affinityErr != nil {
			w.logger.Warn("failed to set worker affinity", "cookie", w.cookie, "cpu", w.cpu, "error", affinityErr)
		}
	}
	start := time.Now()
	w.debugStart = start
	remoteAddr := w.conn.RemoteAddr().String()
	// #region debug-point E:worker-start
	reportFPMThroughputDebug("E", "internal/fpm/worker.go:Run", "[DEBUG] worker started", map[string]any{
		"remote":        remoteAddr,
		"cookie":        w.cookie,
		"cpu":           w.cpu,
		"inline_handle": w.inlineHandle,
		"handler_type":  fmt.Sprintf("%T", w.handler),
	})
	// #region debug-point B:remaining-worker-start
	reportRemainingScalingTailDebug("B", "internal/fpm/worker.go:Run", "[DEBUG] remaining scaling worker started", map[string]any{
		"remote":        remoteAddr,
		"cookie":        w.cookie,
		"cpu":           w.cpu,
		"inline_handle": w.inlineHandle,
		"handler_type":  fmt.Sprintf("%T", w.handler),
	})
	// #endregion
	// #endregion
	defer func() {
		elapsed := time.Since(start)
		received := atomic.LoadUint64(&w.routesReceived)
		handled := atomic.LoadUint64(&w.routesHandled)
		filtered := atomic.LoadUint64(&w.routesFiltered)
		errors := atomic.LoadUint64(&w.errors)
		noSpace := atomic.LoadUint64(&w.debugNoSpace)
		avgHandleNS := uint64(0)
		if handled > 0 {
			avgHandleNS = atomic.LoadUint64(&w.debugHandleNS) / handled
		}
		avgDecodeNS := uint64(0)
		if received > 0 {
			avgDecodeNS = atomic.LoadUint64(&w.debugDecodeNS) / received
		}
		avgHandleWallNS := uint64(0)
		if handled > 0 {
			avgHandleWallNS = atomic.LoadUint64(&w.debugHandleWallNS) / handled
		}
		avgPostHandleGapNS := uint64(0)
		if handled > 1 {
			avgPostHandleGapNS = atomic.LoadUint64(&w.debugPostHandleGapNS) / (handled - 1)
		}
		maxDecodeNS := atomic.LoadUint64(&w.debugMaxDecodeNS)
		maxHandleWallNS := atomic.LoadUint64(&w.debugMaxHandleWallNS)
		maxPostHandleGapNS := atomic.LoadUint64(&w.debugMaxPostHandleGapNS)
		firstManagerBreakdown := FirstRouteBreakdown{}
		if w.firstRouteTableID != 0 {
			if provider, ok := w.handler.(FirstRouteBreakdownProvider); ok {
				firstManagerBreakdown, w.firstManagerBreakdownReady = provider.FirstRouteBreakdown(w.cookie, w.firstRouteTableID)
			}
		}
		firstRecvUnix := int64(0)
		lastRecvUnix := int64(0)
		firstHandleUnix := int64(0)
		lastHandleUnix := int64(0)
		firstRecvLagNS := int64(0)
		firstHandleLagNS := int64(0)
		recvToHandleFirstNS := int64(0)
		if !w.firstRecvAt.IsZero() {
			firstRecvUnix = w.firstRecvAt.UnixNano()
			firstRecvLagNS = w.firstRecvAt.Sub(start).Nanoseconds()
		}
		if !w.lastRecvAt.IsZero() {
			lastRecvUnix = w.lastRecvAt.UnixNano()
		}
		if !w.firstHandleAt.IsZero() {
			firstHandleUnix = w.firstHandleAt.UnixNano()
			firstHandleLagNS = w.firstHandleAt.Sub(start).Nanoseconds()
		}
		if !w.lastHandleAt.IsZero() {
			lastHandleUnix = w.lastHandleAt.UnixNano()
		}
		if !w.firstRecvAt.IsZero() && !w.firstHandleAt.IsZero() {
			recvToHandleFirstNS = w.firstHandleAt.Sub(w.firstRecvAt).Nanoseconds()
		}
		if reporter, ok := w.handler.(RemainingScalingTailSummaryReporter); ok {
			reporter.ReportRemainingScalingTailSummary(w.cookie, "worker-finished")
		}
		// #region debug-point A:worker-finish
		reportFPMThroughputDebug("A", "internal/fpm/worker.go:Run", "[DEBUG] worker finished", map[string]any{
			"remote":                       remoteAddr,
			"cookie":                       w.cookie,
			"elapsed_ms":                   elapsed.Milliseconds(),
			"routes_received":              received,
			"routes_filtered":              filtered,
			"routes_handled":               handled,
			"errors":                       errors,
			"no_space_errors":              noSpace,
			"avg_handle_ns":                avgHandleNS,
			"avg_decode_ns":                avgDecodeNS,
			"max_decode_ns":                maxDecodeNS,
			"avg_handle_wall_ns":           avgHandleWallNS,
			"max_handle_wall_ns":           maxHandleWallNS,
			"avg_post_handle_gap_ns":       avgPostHandleGapNS,
			"max_post_handle_gap_ns":       maxPostHandleGapNS,
			"first_bind_route_ns":          w.firstBindRouteNS,
			"first_route_call_ns":          w.firstRouteCallNS,
			"first_bind_factory_ns":        w.firstBindFactoryNS,
			"first_bind_store_ns":          w.firstBindStoreNS,
			"first_bind_create_ns":         w.firstBindCreateNS,
			"first_direct_ptr_ns":          w.firstDirectPtrNS,
			"first_breakdown_ready":        w.firstRouteBreakdownReady,
			"first_manager_total_ns":       firstManagerBreakdown.TotalNS,
			"first_manager_route_ns":       firstManagerBreakdown.RouteNS,
			"first_manager_base_ns":        firstManagerBreakdown.BaseNS,
			"first_manager_local_if_ns":    firstManagerBreakdown.LocalIfNS,
			"first_manager_prepare_ns":     firstManagerBreakdown.PrepareNS,
			"first_manager_fib_ns":         firstManagerBreakdown.FibUpdateNS,
			"first_manager_install_mon_ns": firstManagerBreakdown.InstallMonNS,
			"first_manager_ready":          w.firstManagerBreakdownReady,
			"receive_rps":                  float64(received) / maxFloatSeconds(elapsed),
			"successful_enqueue":           float64(handled) / maxFloatSeconds(elapsed),
			"error_string":                 errorString(err),
			"inline_handle":                w.inlineHandle,
			"first_recv_unix_ns":           firstRecvUnix,
			"last_recv_unix_ns":            lastRecvUnix,
			"first_handle_unix_ns":         firstHandleUnix,
			"last_handle_unix_ns":          lastHandleUnix,
			"first_recv_lag_ns":            firstRecvLagNS,
			"first_handle_lag_ns":          firstHandleLagNS,
			"recv_to_first_handle_ns":      recvToHandleFirstNS,
		})
		// #region debug-point B:remaining-worker-finish
		reportRemainingScalingTailDebug("B", "internal/fpm/worker.go:Run", "[DEBUG] remaining scaling worker finished", map[string]any{
			"remote":                       remoteAddr,
			"cookie":                       w.cookie,
			"cpu":                          w.cpu,
			"elapsed_ms":                   elapsed.Milliseconds(),
			"routes_received":              received,
			"routes_filtered":              filtered,
			"routes_handled":               handled,
			"errors":                       errors,
			"no_space_errors":              noSpace,
			"avg_handle_ns":                avgHandleNS,
			"avg_decode_ns":                avgDecodeNS,
			"max_decode_ns":                maxDecodeNS,
			"avg_handle_wall_ns":           avgHandleWallNS,
			"max_handle_wall_ns":           maxHandleWallNS,
			"avg_post_handle_gap_ns":       avgPostHandleGapNS,
			"max_post_handle_gap_ns":       maxPostHandleGapNS,
			"first_bind_route_ns":          w.firstBindRouteNS,
			"first_route_call_ns":          w.firstRouteCallNS,
			"first_bind_factory_ns":        w.firstBindFactoryNS,
			"first_bind_store_ns":          w.firstBindStoreNS,
			"first_bind_create_ns":         w.firstBindCreateNS,
			"first_direct_ptr_ns":          w.firstDirectPtrNS,
			"first_breakdown_ready":        w.firstRouteBreakdownReady,
			"first_manager_total_ns":       firstManagerBreakdown.TotalNS,
			"first_manager_route_ns":       firstManagerBreakdown.RouteNS,
			"first_manager_base_ns":        firstManagerBreakdown.BaseNS,
			"first_manager_local_if_ns":    firstManagerBreakdown.LocalIfNS,
			"first_manager_prepare_ns":     firstManagerBreakdown.PrepareNS,
			"first_manager_fib_ns":         firstManagerBreakdown.FibUpdateNS,
			"first_manager_install_mon_ns": firstManagerBreakdown.InstallMonNS,
			"first_manager_ready":          w.firstManagerBreakdownReady,
			"receive_rps":                  float64(received) / maxFloatSeconds(elapsed),
			"successful_enqueue":           float64(handled) / maxFloatSeconds(elapsed),
			"error_string":                 errorString(err),
			"inline_handle":                w.inlineHandle,
			"first_recv_unix_ns":           firstRecvUnix,
			"last_recv_unix_ns":            lastRecvUnix,
			"first_handle_unix_ns":         firstHandleUnix,
			"last_handle_unix_ns":          lastHandleUnix,
			"first_recv_lag_ns":            firstRecvLagNS,
			"first_handle_lag_ns":          firstHandleLagNS,
			"recv_to_first_handle_ns":      recvToHandleFirstNS,
		})
		// #endregion
		// #region debug-point B:raw-syscall-worker-finish
		reportRawSyscallTailDebug("E", "internal/fpm/worker.go:Run", "[DEBUG] raw syscall tail worker finished", map[string]any{
			"remote":                       remoteAddr,
			"cookie":                       w.cookie,
			"cpu":                          w.cpu,
			"elapsed_ms":                   elapsed.Milliseconds(),
			"routes_received":              received,
			"routes_filtered":              filtered,
			"routes_handled":               handled,
			"errors":                       errors,
			"no_space_errors":              noSpace,
			"avg_handle_ns":                avgHandleNS,
			"avg_decode_ns":                avgDecodeNS,
			"max_decode_ns":                maxDecodeNS,
			"avg_handle_wall_ns":           avgHandleWallNS,
			"max_handle_wall_ns":           maxHandleWallNS,
			"avg_post_handle_gap_ns":       avgPostHandleGapNS,
			"max_post_handle_gap_ns":       maxPostHandleGapNS,
			"first_bind_route_ns":          w.firstBindRouteNS,
			"first_route_call_ns":          w.firstRouteCallNS,
			"first_bind_factory_ns":        w.firstBindFactoryNS,
			"first_bind_store_ns":          w.firstBindStoreNS,
			"first_bind_create_ns":         w.firstBindCreateNS,
			"first_direct_ptr_ns":          w.firstDirectPtrNS,
			"first_breakdown_ready":        w.firstRouteBreakdownReady,
			"first_manager_total_ns":       firstManagerBreakdown.TotalNS,
			"first_manager_route_ns":       firstManagerBreakdown.RouteNS,
			"first_manager_base_ns":        firstManagerBreakdown.BaseNS,
			"first_manager_local_if_ns":    firstManagerBreakdown.LocalIfNS,
			"first_manager_prepare_ns":     firstManagerBreakdown.PrepareNS,
			"first_manager_fib_ns":         firstManagerBreakdown.FibUpdateNS,
			"first_manager_install_mon_ns": firstManagerBreakdown.InstallMonNS,
			"first_manager_ready":          w.firstManagerBreakdownReady,
			"receive_rps":                  float64(received) / maxFloatSeconds(elapsed),
			"successful_enqueue":           float64(handled) / maxFloatSeconds(elapsed),
			"error_string":                 errorString(err),
			"inline_handle":                w.inlineHandle,
			"first_recv_unix_ns":           firstRecvUnix,
			"last_recv_unix_ns":            lastRecvUnix,
			"first_handle_unix_ns":         firstHandleUnix,
			"last_handle_unix_ns":          lastHandleUnix,
			"first_recv_lag_ns":            firstRecvLagNS,
			"first_handle_lag_ns":          firstHandleLagNS,
			"recv_to_first_handle_ns":      recvToHandleFirstNS,
		})
		// #endregion
		// #endregion
	}()
	err = w.readLoop(ctx)
	return err
}

func (w *Worker) readLoop(ctx context.Context) error {
	remoteAddr := w.conn.RemoteAddr().String()

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
		}

		// 读取下一条 FPM 消息
		decodeStart := time.Now()
		update, err := w.decoder.Decode()
		decodeElapsedNS := uint64(time.Since(decodeStart))
		atomic.AddUint64(&w.debugDecodeNS, decodeElapsedNS)
		for {
			prev := atomic.LoadUint64(&w.debugMaxDecodeNS)
			if decodeElapsedNS <= prev || atomic.CompareAndSwapUint64(&w.debugMaxDecodeNS, prev, decodeElapsedNS) {
				break
			}
		}
		if err != nil {
			var skip SkipError
			if errors.As(err, &skip) {
				atomic.AddUint64(&w.errors, 1)
				if w.logger.Enabled(ctx, slog.LevelDebug) {
					w.logger.Debug("skip fpm message", "remote", remoteAddr, "error", skip.Err)
				}
				continue
			}

			if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
				return err
			}

			atomic.AddUint64(&w.errors, 1)
			return fmt.Errorf("decode error: %w", err)
		}

		received := atomic.AddUint64(&w.routesReceived, 1)
		now := time.Now()
		if received == 1 {
			w.firstRecvAt = now
		}
		w.lastRecvAt = now
		if w.canary != nil && w.canary.enabledFast.Load() {
			w.canary.RecordReceive(w.cookie, update)
		}
		if received == 1 || received%100000 == 0 {
			elapsed := time.Since(w.debugStart)
			// #region debug-point A:worker-progress
			reportFPMThroughputDebug("A", "internal/fpm/worker.go:readLoop", "[DEBUG] worker progress", map[string]any{
				"remote":          remoteAddr,
				"cookie":          w.cookie,
				"routes_received": received,
				"routes_filtered": atomic.LoadUint64(&w.routesFiltered),
				"routes_handled":  atomic.LoadUint64(&w.routesHandled),
				"errors":          atomic.LoadUint64(&w.errors),
				"no_space_errors": atomic.LoadUint64(&w.debugNoSpace),
				"elapsed_ms":      elapsed.Milliseconds(),
				"receive_rps":     float64(received) / maxFloatSeconds(elapsed),
				"successful_rps":  float64(atomic.LoadUint64(&w.routesHandled)) / maxFloatSeconds(elapsed),
				"inline_handle":   w.inlineHandle,
			})
			// #endregion
		}

		// 应用过滤器
		if !w.filter.Allow(update) {
			atomic.AddUint64(&w.routesFiltered, 1)
			if w.debugLogEnabled {
				w.logger.Debug("route filtered",
					"remote", remoteAddr,
					"route", update.String(),
				)
			}
			continue
		}

		w.handleUpdate(ctx, update)
	}
}

func (w *Worker) handleUpdate(ctx context.Context, update route.Update) {
	if w.debugLogEnabled {
		w.logger.Debug("route update",
			"cookie", w.cookie,
			"op", update.Op.String(),
			"prefix", update.PrefixString(),
			"table", update.TableID,
			"protocol", route.ProtocolName(update.Protocol),
			"scope", route.ScopeName(update.Scope),
		)
	}

	if w.handler != nil {
		err := error(nil)
		handled := false
		firstRouteProbe := atomic.LoadUint64(&w.routesHandled) == 0
		bindElapsedNS := uint64(0)
		routeCallElapsedNS := uint64(0)
		if firstRouteProbe {
			w.firstRouteTableID = update.TableID
		}
		handleMark := time.Now()
		var handleStart time.Time
		if w.debugEnabled {
			handleStart = handleMark
		}
		if w.firstHandleAt.IsZero() {
			w.firstHandleAt = handleMark
		}
		if !w.lastHandleDoneAt.IsZero() {
			postHandleGapNS := uint64(handleMark.Sub(w.lastHandleDoneAt))
			atomic.AddUint64(&w.debugPostHandleGapNS, postHandleGapNS)
			for {
				prev := atomic.LoadUint64(&w.debugMaxPostHandleGapNS)
				if postHandleGapNS <= prev || atomic.CompareAndSwapUint64(&w.debugMaxPostHandleGapNS, prev, postHandleGapNS) {
					break
				}
			}
		}
		w.lastHandleAt = handleMark
		if w.inlineHandle {
			if binder, ok := w.handler.(BoundRouteBinder); ok {
				if w.boundHandler == nil || w.boundTableID != update.TableID {
					bindStart := time.Now()
					w.boundHandler = binder.BindRoute(w.cookie, update.TableID)
					if firstRouteProbe {
						bindElapsedNS = uint64(time.Since(bindStart))
						w.firstBindRouteNS = bindElapsedNS
						w.firstBindFactoryNS, w.firstBindStoreNS, w.firstBindCreateNS, w.firstRouteBreakdownReady = firstRouteDebugFromBound(w.boundHandler)
					}
					w.boundTableID = update.TableID
				}
				if w.boundHandler != nil {
					handled = true
					if !w.debugLogged {
						w.debugLogged = true
						// #region debug-point D:worker-dispatch
						reportFPMThroughputDebug("D", "internal/fpm/worker.go:handleUpdate", "[DEBUG] worker dispatch path", map[string]any{
							"cookie":        w.cookie,
							"dispatch":      "bound_inline_ptr",
							"handler_type":  fmt.Sprintf("%T", w.handler),
							"inline_handle": w.inlineHandle,
						})
						// #endregion
					}
					callStart := time.Now()
					err = w.boundHandler.HandlePtr(&update)
					if firstRouteProbe {
						routeCallElapsedNS = uint64(time.Since(callStart))
						w.firstDirectPtrNS, _ = firstDirectPtrDebugFromBound(w.boundHandler)
					}
				}
			}
			if !handled {
				if inlineHandler, ok := w.handler.(InlineRouteHandler); ok {
					handled = true
					if !w.debugLogged {
						w.debugLogged = true
						// #region debug-point D:worker-dispatch
						reportFPMThroughputDebug("D", "internal/fpm/worker.go:handleUpdate", "[DEBUG] worker dispatch path", map[string]any{
							"cookie":        w.cookie,
							"dispatch":      "inline",
							"handler_type":  fmt.Sprintf("%T", w.handler),
							"inline_handle": w.inlineHandle,
						})
						// #endregion
					}
					callStart := time.Now()
					err = inlineHandler.HandleRouteInline(w.cookie, &update)
					if firstRouteProbe {
						routeCallElapsedNS = uint64(time.Since(callStart))
					}
				}
			}
		}
		if !handled {
			if ptrHandler, ok := w.handler.(RouteHandlerPtr); ok {
				if !w.debugLogged {
					w.debugLogged = true
					// #region debug-point D:worker-dispatch
					reportFPMThroughputDebug("D", "internal/fpm/worker.go:handleUpdate", "[DEBUG] worker dispatch path", map[string]any{
						"cookie":        w.cookie,
						"dispatch":      "ptr",
						"handler_type":  fmt.Sprintf("%T", w.handler),
						"inline_handle": w.inlineHandle,
					})
					// #endregion
				}
				callStart := time.Now()
				err = ptrHandler.HandleRoutePtr(w.cookie, &update)
				if firstRouteProbe {
					routeCallElapsedNS = uint64(time.Since(callStart))
				}
			} else {
				if !w.debugLogged {
					w.debugLogged = true
					// #region debug-point D:worker-dispatch
					reportFPMThroughputDebug("D", "internal/fpm/worker.go:handleUpdate", "[DEBUG] worker dispatch path", map[string]any{
						"cookie":        w.cookie,
						"dispatch":      "value",
						"handler_type":  fmt.Sprintf("%T", w.handler),
						"inline_handle": w.inlineHandle,
					})
					// #endregion
				}
				callStart := time.Now()
				err = w.handler.HandleRoute(w.cookie, update)
				if firstRouteProbe {
					routeCallElapsedNS = uint64(time.Since(callStart))
				}
			}
		}
		if firstRouteProbe {
			w.firstRouteCallNS = routeCallElapsedNS
		}
		if w.debugEnabled {
			handleElapsedNS := uint64(time.Since(handleStart))
			atomic.AddUint64(&w.debugHandleNS, handleElapsedNS)
			atomic.AddUint64(&w.debugHandleWallNS, handleElapsedNS)
			for {
				prev := atomic.LoadUint64(&w.debugMaxHandleWallNS)
				if handleElapsedNS <= prev || atomic.CompareAndSwapUint64(&w.debugMaxHandleWallNS, prev, handleElapsedNS) {
					break
				}
			}
		}
		if err != nil {
			atomic.AddUint64(&w.errors, 1)
			if w.debugEnabled && strings.Contains(err.Error(), "no space left on device") {
				atomic.AddUint64(&w.debugNoSpace, 1)
			}
			w.logger.Error("handle route error",
				"route", update.String(),
				"error", err,
			)
			return
		}
		w.lastHandleDoneAt = time.Now()
	}

	atomic.AddUint64(&w.routesHandled, 1)
	handledCount := atomic.LoadUint64(&w.routesHandled)
	if handledCount == 1 || handledCount%25000 == 0 {
		w.lastProgressAt = time.Now()
		w.lastProgressHandled = handledCount
	}
}

// Stats returns the worker statistics.
func (w *Worker) Stats() WorkerStats {
	return WorkerStats{
		RoutesReceived: atomic.LoadUint64(&w.routesReceived),
		RoutesFiltered: atomic.LoadUint64(&w.routesFiltered),
		RoutesHandled:  atomic.LoadUint64(&w.routesHandled),
		Errors:         atomic.LoadUint64(&w.errors),
	}
}

// ResetStats clears worker counters so benchmark snapshots can measure deltas.
func (w *Worker) ResetStats() {
	atomic.StoreUint64(&w.routesReceived, 0)
	atomic.StoreUint64(&w.routesFiltered, 0)
	atomic.StoreUint64(&w.routesHandled, 0)
	atomic.StoreUint64(&w.errors, 0)
}

// Cookie returns the netns cookie for this worker.
func (w *Worker) Cookie() netns.Cookie {
	return w.cookie
}

// CPU returns the assigned worker CPU, or -1 if unset.
func (w *Worker) CPU() int {
	return w.cpu
}

func maxFloatSeconds(d time.Duration) float64 {
	if d <= 0 {
		return 1e-9
	}
	return d.Seconds()
}

func errorString(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}
