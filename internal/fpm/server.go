// Package fpm implements an FPM (Forwarding Plane Manager) protocol server.
package fpm

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/discovery"
	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

// RouteHandler is called when a route update is received.
type RouteHandler interface {
	// HandleRoute processes a route update.
	// cookie is the netns cookie of the container that sent the update.
	HandleRoute(cookie netns.Cookie, update route.Update) error
}

// RouteHandlerPtr is an optional fast path for handlers that can process a
// route update by pointer, avoiding an extra value copy on hot paths.
type RouteHandlerPtr interface {
	HandleRoutePtr(cookie netns.Cookie, update *route.Update) error
}

// RouteCookieCleaner is an optional hook for handlers that can clear all
// route state associated with a router cookie before a fresh FPM resync.
type RouteCookieCleaner interface {
	CleanupCookie(cookie netns.Cookie) error
}

// RouteCookieStateChecker optionally reports whether a cookie currently has any
// runtime or manager state that actually needs cleanup before a fresh resync.
type RouteCookieStateChecker interface {
	HasCookieState(cookie netns.Cookie) bool
}

// InlineRouteHandler optionally handles a route update synchronously in the
// worker read loop, bypassing the executor/mailbox path while preserving the
// handler's shard/runtime semantics.
type InlineRouteHandler interface {
	HandleRouteInline(cookie netns.Cookie, update *route.Update) error
}

// BoundRouteHandler is a cookie-scoped hot-path handler that avoids repeating
// global handler lookup on every route update.
type BoundRouteHandler interface {
	Handle(update route.Update) error
	HandlePtr(update *route.Update) error
}

// BoundRouteBinder binds a connection's cookie to a reusable hot-path handler.
type BoundRouteBinder interface {
	BindRoute(cookie netns.Cookie, tableID uint32) BoundRouteHandler
}

type FirstRouteBreakdown struct {
	TotalNS      uint64
	RouteNS      uint64
	BaseNS       uint64
	LocalIfNS    uint64
	PrepareNS    uint64
	FibUpdateNS  uint64
	InstallMonNS uint64
}

type FirstRouteBreakdownProvider interface {
	FirstRouteBreakdown(cookie netns.Cookie, tableID uint32) (FirstRouteBreakdown, bool)
}

// DirectShardAwareHandler optionally exposes bound concrete fast-path
// functions for a specific shard, avoiding per-update RouteHandler dispatch.
type DirectShardAwareHandler interface {
	NewDirectShardFuncs(cookie netns.Cookie, tableID uint32) (func(route.Update) error, func(*route.Update) error)
}

// RouteHandlerFunc is a function that implements RouteHandler.
type RouteHandlerFunc func(netns.Cookie, route.Update) error

func (f RouteHandlerFunc) HandleRoute(cookie netns.Cookie, update route.Update) error {
	return f(cookie, update)
}

// Server is an FPM protocol server.
type Server struct {
	addr          string
	registry      *discovery.Registry
	handler       RouteHandler
	filter        route.Filter
	logger        *slog.Logger
	canary        *CanaryMonitor
	inlineHandle  bool
	workerCPUs    []int
	workerOrdinal atomic.Uint64

	listener  net.Listener
	wg        sync.WaitGroup
	workers   map[string]*Worker // key: remote address
	cookies   map[netns.Cookie]int
	cleanedAt map[netns.Cookie]time.Time
	mu        sync.Mutex
}

type WorkerStateSnapshot struct {
	ActiveConnections int              `json:"active_connections"`
	Workers           []WorkerSnapshot `json:"workers"`
}

// ServerConfig holds configuration for the FPM server.
type ServerConfig struct {
	// Addr is the address to listen on (e.g., ":2620").
	Addr string

	// Registry is used to look up container info by IP.
	Registry *discovery.Registry

	// Handler is called for each route update (optional).
	// If nil, routes are just logged.
	Handler RouteHandler

	// Filter is used to filter routes (optional).
	// If nil, all routes are accepted.
	Filter route.Filter

	// Logger is the logger to use (optional).
	Logger *slog.Logger

	// Canary records timestamps for a selected route update.
	Canary *CanaryMonitor

	// InlineHandle runs route handling in the connection read loop, bypassing
	// the shared handler executor/mailbox path when the handler supports it.
	InlineHandle bool
}

func parseCPUList(s string) ([]int, error) {
	if s == "" {
		return nil, nil
	}
	parts := strings.Split(s, ",")
	out := make([]int, 0, len(parts))
	seen := make(map[int]struct{}, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if strings.Contains(p, "-") {
			ab := strings.SplitN(p, "-", 2)
			if len(ab) != 2 {
				return nil, fmt.Errorf("invalid cpu range: %q", p)
			}
			a, err := strconv.Atoi(strings.TrimSpace(ab[0]))
			if err != nil {
				return nil, fmt.Errorf("invalid cpu: %q", p)
			}
			b, err := strconv.Atoi(strings.TrimSpace(ab[1]))
			if err != nil {
				return nil, fmt.Errorf("invalid cpu: %q", p)
			}
			if a > b {
				a, b = b, a
			}
			for cpu := a; cpu <= b; cpu++ {
				if cpu < 0 {
					return nil, fmt.Errorf("invalid cpu: %d", cpu)
				}
				if _, ok := seen[cpu]; ok {
					continue
				}
				seen[cpu] = struct{}{}
				out = append(out, cpu)
			}
			continue
		}
		cpu, err := strconv.Atoi(p)
		if err != nil {
			return nil, fmt.Errorf("invalid cpu: %q", p)
		}
		if cpu < 0 {
			return nil, fmt.Errorf("invalid cpu: %d", cpu)
		}
		if _, ok := seen[cpu]; ok {
			continue
		}
		seen[cpu] = struct{}{}
		out = append(out, cpu)
	}
	return out, nil
}

func socketCPUs() (map[int][]int, error) {
	paths, err := filepath.Glob("/sys/devices/system/cpu/cpu[0-9]*/topology/physical_package_id")
	if err != nil {
		return nil, err
	}
	out := make(map[int][]int)
	for _, p := range paths {
		base := filepath.Base(filepath.Dir(filepath.Dir(p)))
		if !strings.HasPrefix(base, "cpu") {
			continue
		}
		cpuID, err := strconv.Atoi(strings.TrimPrefix(base, "cpu"))
		if err != nil || cpuID < 0 {
			continue
		}
		onlinePath := filepath.Join(filepath.Dir(filepath.Dir(p)), "online")
		if b, err := os.ReadFile(onlinePath); err == nil {
			if strings.TrimSpace(string(b)) == "0" {
				continue
			}
		}
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		socketID, err := strconv.Atoi(strings.TrimSpace(string(b)))
		if err != nil {
			continue
		}
		out[socketID] = append(out[socketID], cpuID)
	}
	for s := range out {
		sort.Ints(out[s])
	}
	return out, nil
}

func interleaveCPUsBySocket(m map[int][]int) []int {
	if len(m) == 0 {
		return nil
	}
	sockets := make([]int, 0, len(m))
	for s := range m {
		sockets = append(sockets, s)
	}
	sort.Ints(sockets)
	maxLen := 0
	for _, s := range sockets {
		if len(m[s]) > maxLen {
			maxLen = len(m[s])
		}
	}
	out := make([]int, 0, maxLen*len(sockets))
	for i := 0; i < maxLen; i++ {
		for _, s := range sockets {
			if i < len(m[s]) {
				out = append(out, m[s][i])
			}
		}
	}
	return out
}

// NewServer creates a new FPM server.
func NewServer(config ServerConfig) *Server {
	logger := config.Logger
	if logger == nil {
		logger = slog.Default()
	}

	filter := config.Filter
	if filter == nil {
		filter = route.AllowAll()
	}

	workerAffinity := strings.TrimSpace(os.Getenv("FPM_AGENT_WORKER_AFFINITY"))
	var workerCPUs []int
	if workerAffinity == "auto" {
		n := runtime.NumCPU()
		workerCPUs = make([]int, 0, n)
		for i := 0; i < n; i++ {
			workerCPUs = append(workerCPUs, i)
		}
	} else if workerAffinity == "auto-socket" {
		if m, err := socketCPUs(); err == nil {
			workerCPUs = interleaveCPUsBySocket(m)
		}
	} else if strings.HasPrefix(workerAffinity, "socket") {
		socketIDStr := strings.TrimPrefix(workerAffinity, "socket")
		if socketID, err := strconv.Atoi(socketIDStr); err == nil {
			if m, err := socketCPUs(); err == nil {
				workerCPUs = m[socketID]
			}
		}
	} else if workerAffinity != "" {
		if list, err := parseCPUList(workerAffinity); err == nil {
			workerCPUs = list
		}
	}

	return &Server{
		addr:         config.Addr,
		registry:     config.Registry,
		handler:      config.Handler,
		filter:       filter,
		logger:       logger,
		canary:       config.Canary,
		inlineHandle: config.InlineHandle,
		workerCPUs:   workerCPUs,
		workers:      make(map[string]*Worker),
		cookies:      make(map[netns.Cookie]int),
		cleanedAt:    make(map[netns.Cookie]time.Time),
	}
}

// Run starts the FPM server. It blocks until ctx is cancelled.
func (s *Server) Run(ctx context.Context) error {
	var err error
	s.listener, err = net.Listen("tcp", s.addr)
	if err != nil {
		return fmt.Errorf("listen %s: %w", s.addr, err)
	}
	defer s.listener.Close()

	s.logger.Info("FPM server started", "addr", s.addr)

	// 监听 context 取消
	go func() {
		<-ctx.Done()
		s.listener.Close()
	}()

	for {
		conn, err := s.listener.Accept()
		if err != nil {
			// 退出原因更明确
			if ctx.Err() != nil {
				s.logger.Debug("accept loop exit: context done", "error", ctx.Err())
				break
			}
			if errors.Is(err, net.ErrClosed) {
				s.logger.Debug("accept loop exit: listener closed", "error", err)
				break
			}

			s.logger.Error("accept error", "error", err)
			continue
		}

		s.wg.Add(1)
		go s.handleConn(ctx, conn)
	}

	// 等待所有 worker 完成
	s.wg.Wait()
	s.logger.Info("FPM server stopped")

	return ctx.Err()
}

// handleConn handles a new FPM connection.
func (s *Server) handleConn(ctx context.Context, conn net.Conn) {
	defer s.wg.Done()

	connStart := time.Now()
	remoteAddr := conn.RemoteAddr().String()
	remoteIP := conn.RemoteAddr().(*net.TCPAddr).IP

	// 记录关闭原因
	var closeErr error
	var closeReason string

	defer func() {
		// 先关闭连接，再打印原因（也可以先打印再 close；看你偏好）
		if err := conn.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
			s.logger.Debug("conn close error", "remote", remoteAddr, "error", err)
		}

		// 统一打印关闭原因（debug）
		reason := closeReason
		if reason == "" {
			reason = s.connCloseReason(ctx, closeErr)
		}

		if closeErr != nil {
			s.logger.Debug("FPM connection closed (reason)",
				"remote", remoteAddr,
				"reason", reason,
				"error", closeErr,
			)
			s.logger.Info("FPM connection closed",
				"remote", remoteAddr,
				"reason", reason,
				"error", closeErr,
			)
		} else {
			s.logger.Debug("FPM connection closed (reason)",
				"remote", remoteAddr,
				"reason", reason,
			)
			s.logger.Info("FPM connection closed",
				"remote", remoteAddr,
				"reason", reason,
			)
		}
	}()

	s.logger.Info("new FPM connection", "remote", remoteAddr)

	// 解析 netns cookie
	resolveStart := time.Now()
	cookie, err := s.resolveCookie(ctx, remoteIP)
	if err != nil {
		closeErr = err
		closeReason = "resolve cookie failed"
		s.logger.Warn("failed to resolve cookie, closing connection",
			"remote", remoteAddr,
			"error", err,
		)
		return
	}
	resolveNS := time.Since(resolveStart).Nanoseconds()

	s.logger.Info("FPM connection mapped",
		"remote", remoteAddr,
		"cookie", cookie,
	)

	const cleanupGrace = time.Second
	needCleanup := false
	activeForCookie := 0
	s.mu.Lock()
	activeForCookie = s.cookies[cookie]
	s.cookies[cookie] = activeForCookie + 1
	lastCleanup := s.cleanedAt[cookie]
	needCleanup = activeForCookie == 0 && (lastCleanup.IsZero() || time.Since(lastCleanup) >= cleanupGrace)
	if needCleanup {
		// Reserve the cleanup window immediately so concurrent goroutines
		// for the same cookie observe that a resync reset is already in
		// progress for this burst.
		s.cleanedAt[cookie] = time.Now()
	}
	s.mu.Unlock()
	releaseCookieSlot := func() {
		s.mu.Lock()
		if active := s.cookies[cookie]; active <= 1 {
			delete(s.cookies, cookie)
		} else {
			s.cookies[cookie] = active - 1
		}
		s.mu.Unlock()
	}

	// A reconnect is expected to replay the current full routing state. Clear
	// any old per-cookie state once when the first active connection for that
	// cookie enters the sync window.
	cleanupNS := int64(0)
	if needCleanup {
		cleaner, ok := s.handler.(RouteCookieCleaner)
		if ok {
			if checker, ok := s.handler.(RouteCookieStateChecker); ok && !checker.HasCookieState(cookie) {
				needCleanup = false
				s.logger.Info("skipped cookie cleanup because no prior state exists",
					"remote", remoteAddr,
					"cookie", cookie,
				)
			}
		}
		if needCleanup && ok {
			cleanupStart := time.Now()
			if err := cleaner.CleanupCookie(cookie); err != nil {
				s.mu.Lock()
				delete(s.cleanedAt, cookie)
				s.mu.Unlock()
				releaseCookieSlot()
				closeErr = err
				closeReason = "cleanup cookie state failed"
				s.logger.Warn("failed to cleanup cookie state before resync",
					"remote", remoteAddr,
					"cookie", cookie,
					"error", err,
				)
				return
			}
			cleanupNS = time.Since(cleanupStart).Nanoseconds()
			s.logger.Info("cleared cookie state before FPM resync",
				"remote", remoteAddr,
				"cookie", cookie,
			)
		}
	} else {
		s.logger.Info("skipped duplicate cookie cleanup",
			"remote", remoteAddr,
			"cookie", cookie,
			"active_cookie_connections", activeForCookie+1,
		)
	}

	workerCPU := -1
	if len(s.workerCPUs) > 0 {
		ordinal := s.workerOrdinal.Add(1) - 1
		workerCPU = s.workerCPUs[int(ordinal)%len(s.workerCPUs)]
	}
	worker := NewWorker(WorkerConfig{
		Conn:         conn,
		Cookie:       cookie,
		Handler:      s.handler,
		Filter:       s.filter,
		Logger:       s.logger,
		CPU:          workerCPU,
		Canary:       s.canary,
		InlineHandle: s.inlineHandle,
	})
	// #region debug-point B:conn-setup
	reportFPMThroughputDebug("B", "internal/fpm/server.go:handleConn", "[DEBUG] connection setup complete", map[string]any{
		"remote":                    remoteAddr,
		"cookie":                    cookie,
		"worker_cpu":                workerCPU,
		"resolve_ns":                resolveNS,
		"cleanup_ns":                cleanupNS,
		"need_cleanup":              needCleanup,
		"active_cookie_connections": activeForCookie + 1,
		"accept_to_worker_start_ns": time.Since(connStart).Nanoseconds(),
		"inline_handle":             s.inlineHandle,
	})
	// #region debug-point B:remaining-conn-setup
	reportRemainingScalingTailDebug("B", "internal/fpm/server.go:handleConn", "[DEBUG] remaining scaling connection setup", map[string]any{
		"remote":                    remoteAddr,
		"cookie":                    cookie,
		"worker_cpu":                workerCPU,
		"resolve_ns":                resolveNS,
		"cleanup_ns":                cleanupNS,
		"need_cleanup":              needCleanup,
		"active_cookie_connections": activeForCookie + 1,
		"accept_to_worker_start_ns": time.Since(connStart).Nanoseconds(),
		"inline_handle":             s.inlineHandle,
	})
	// #endregion
	// #endregion

	// 注册 worker
	s.mu.Lock()
	s.workers[remoteAddr] = worker
	s.mu.Unlock()

	// 运行 worker
	if err := worker.Run(ctx); err != nil {
		closeErr = err
		closeReason = s.connCloseReason(ctx, err)

		// 这里保留你原来的逻辑：非 cancel 才 debug
		if !errors.Is(err, context.Canceled) {
			s.logger.Debug("worker finished", "remote", remoteAddr, "error", err)
		}
	} else {
		closeReason = "worker finished normally"
	}

	// 注销 worker
	s.mu.Lock()
	delete(s.workers, remoteAddr)
	if active := s.cookies[cookie]; active <= 1 {
		delete(s.cookies, cookie)
	} else {
		s.cookies[cookie] = active - 1
	}
	s.mu.Unlock()
}

// resolveCookie resolves the netns cookie for a remote IP.
func (s *Server) resolveCookie(ctx context.Context, ip net.IP) (netns.Cookie, error) {
	// 修改策略：不再设置硬性的 10 秒超时，或者设置一个较长的保护性超时（例如 1-2 分钟）
	// 如果你确定元数据最终一定会到达，可以移除 deadline，完全依赖 ctx.Done()

	// 建议：设置 60秒 或 120秒，避免坏死连接永久占用 goroutine
	waitCtx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()

	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()

	for {
		// 1. 尝试查找
		if info, ok := s.registry.LookupByIP(ip); ok {
			return info.Cookie, nil //
		}

		// 2. 等待重试或退出
		select {
		case <-waitCtx.Done():
			// 只有在等待极长时间仍未获取到 cookie 时才报错退出
			return 0, fmt.Errorf("timeout waiting for container info (IP: %s): %w", ip, waitCtx.Err())
		case <-ticker.C:
			// 继续下一次重试
		}
	}
}

// ActiveConnections returns the number of active FPM connections.
func (s *Server) ActiveConnections() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.workers)
}

// WorkerStateSnapshot returns a stable snapshot of active worker stats.
func (s *Server) WorkerStateSnapshot() WorkerStateSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()

	snap := WorkerStateSnapshot{
		ActiveConnections: len(s.workers),
		Workers:           make([]WorkerSnapshot, 0, len(s.workers)),
	}
	for remote, worker := range s.workers {
		snap.Workers = append(snap.Workers, WorkerSnapshot{
			Remote: remote,
			Cookie: worker.Cookie(),
			CPU:    worker.CPU(),
			Stats:  worker.Stats(),
		})
	}
	sort.Slice(snap.Workers, func(i, j int) bool {
		return snap.Workers[i].Remote < snap.Workers[j].Remote
	})
	return snap
}

// ResetWorkerStats clears counters for all currently active workers.
func (s *Server) ResetWorkerStats() WorkerStateSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()

	snap := WorkerStateSnapshot{
		ActiveConnections: len(s.workers),
		Workers:           make([]WorkerSnapshot, 0, len(s.workers)),
	}
	for remote, worker := range s.workers {
		worker.ResetStats()
		snap.Workers = append(snap.Workers, WorkerSnapshot{
			Remote: remote,
			Cookie: worker.Cookie(),
			CPU:    worker.CPU(),
			Stats:  worker.Stats(),
		})
	}
	sort.Slice(snap.Workers, func(i, j int) bool {
		return snap.Workers[i].Remote < snap.Workers[j].Remote
	})
	return snap
}

func (s *Server) connCloseReason(ctx context.Context, err error) string {
	switch {
	case err == nil:
		if ctx.Err() != nil {
			return "server context done"
		}
		return "finished without error"
	case errors.Is(err, context.Canceled):
		return "context canceled"
	case errors.Is(err, context.DeadlineExceeded):
		return "context deadline exceeded"
	case errors.Is(err, io.EOF):
		return "remote closed (EOF)"
	case errors.Is(err, io.ErrUnexpectedEOF):
		return "remote closed (unexpected EOF)"
	case errors.Is(err, net.ErrClosed):
		return "connection closed (net.ErrClosed)"
	case errors.Is(err, syscall.ECONNRESET):
		return "connection reset by peer"
	case errors.Is(err, syscall.EPIPE):
		return "broken pipe"
	default:
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return "network timeout"
		}
		return "worker returned error"
	}
}

// Close closes the server and all active connections.
func (s *Server) Close() error {
	if s.listener != nil {
		return s.listener.Close()
	}
	return nil
}
