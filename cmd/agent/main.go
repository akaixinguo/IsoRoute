package main

import (
	"context"
	"encoding/binary"
	"encoding/csv"
	"encoding/json"
	"flag"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/http/pprof"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"github.com/cilium/ebpf"
	"golang.org/x/sys/unix"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/bpf"
	"github.com/akaixinguo/fpm-ebpf-agent/internal/discovery"
	"github.com/akaixinguo/fpm-ebpf-agent/internal/fpm"
	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

// Config holds the agent configuration.
type Config struct {
	FPMListenAddr   string
	DockerNetwork   string
	DockerLabel     string
	MgmtNetwork     string
	BPFPinPath      string
	FibPrealloc     bool
	InnerFibEntries int
	Executors       int
	MailboxBatch    int
	MailboxIdleMS   int
	IngressCap      int
	IngressDrain    int
	LogLevel        slog.Level
	TestMode        bool
	AllowLinkScope  bool
	AllowLocalDummy bool
}

// DefaultConfig returns the default configuration.
func DefaultConfig() Config {
	return Config{
		FPMListenAddr:   ":2620",
		DockerNetwork:   "frr-mgmt",
		DockerLabel:     "fpm=enabled",
		MgmtNetwork:     "10.255.0.0/16",
		BPFPinPath:      "/sys/fs/bpf/fpm_agent",
		FibPrealloc:     false,
		InnerFibEntries: bpf.DefaultInnerFibMaxEntries,
		Executors:       0,
		MailboxBatch:    64,
		MailboxIdleMS:   3000,
		IngressCap:      512,
		IngressDrain:    256,
		LogLevel:        slog.LevelInfo,
		TestMode:        false,
		AllowLinkScope:  false,
		AllowLocalDummy: false,
	}
}

const canonicalRouterTableID = uint32(254)

func addIPv4(ip net.IP, delta uint32) net.IP {
	ipv4 := ip.To4()
	if ipv4 == nil {
		return nil
	}
	value := binary.BigEndian.Uint32(ipv4)
	out := make(net.IP, net.IPv4len)
	binary.BigEndian.PutUint32(out, value+delta)
	return out
}

func main() {
	config := DefaultConfig()
	if v := os.Getenv("FPM_AGENT_TEST_MODE"); v == "1" || strings.EqualFold(v, "true") {
		config.TestMode = true
	}
	if v := os.Getenv("FPM_AGENT_ALLOW_LINK_SCOPE"); v == "1" || strings.EqualFold(v, "true") {
		config.AllowLinkScope = true
	}
	if v := os.Getenv("FPM_AGENT_ALLOW_LOCAL_DUMMY"); v == "1" || strings.EqualFold(v, "true") {
		config.AllowLocalDummy = true
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_LISTEN_ADDR")); raw != "" {
		config.FPMListenAddr = raw
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_DOCKER_NETWORK")); raw != "" {
		config.DockerNetwork = raw
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_DOCKER_LABEL")); raw != "" {
		config.DockerLabel = raw
	}
	if v := os.Getenv("FPM_AGENT_FIB_PREALLOC"); v == "1" || strings.EqualFold(v, "true") {
		config.FibPrealloc = true
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_INNER_FIB_MAX_ENTRIES")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			config.InnerFibEntries = n
		}
	}
	rawFibFastPath := false
	if v := strings.TrimSpace(os.Getenv("FPM_AGENT_RAW_FIB_FASTPATH")); v == "1" || strings.EqualFold(v, "true") {
		rawFibFastPath = true
	}
	disableCookie2RID := false
	if v := strings.TrimSpace(os.Getenv("FPM_AGENT_DISABLE_COOKIE2RID")); v == "1" || strings.EqualFold(v, "true") {
		disableCookie2RID = true
	} else if v := strings.TrimSpace(os.Getenv("FPM_AGENT_DISABLE_IF2RID")); v == "1" || strings.EqualFold(v, "true") {
		disableCookie2RID = true
	}
	inlineHandle := false
	if v := strings.TrimSpace(os.Getenv("FPM_AGENT_INLINE_HANDLE")); v == "1" || strings.EqualFold(v, "true") {
		inlineHandle = true
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_EXECUTORS")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n >= 0 {
			config.Executors = n
		}
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_MAILBOX_BATCH")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			config.MailboxBatch = n
		}
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_MAILBOX_IDLE_TIMEOUT_MS")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			config.MailboxIdleMS = n
		}
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_EXECUTOR_INGRESS_CAPACITY")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			config.IngressCap = n
		}
	}
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_EXECUTOR_INGRESS_DRAIN_BUDGET")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			config.IngressDrain = n
		}
	}
	flag.BoolVar(&config.FibPrealloc, "fib-prealloc", config.FibPrealloc, "preallocate LPM trie nodes (disable BPF_F_NO_PREALLOC)")
	flag.IntVar(&config.InnerFibEntries, "inner-fib-max-entries", config.InnerFibEntries, "max entries per inner FIB LPM trie")
	flag.IntVar(&config.Executors, "executors", config.Executors, "number of fixed route executors (0 uses NumCPU)")
	flag.IntVar(&config.MailboxBatch, "mailbox-batch", config.MailboxBatch, "max route updates processed per mailbox round")
	flag.IntVar(&config.MailboxIdleMS, "mailbox-idle-timeout-ms", config.MailboxIdleMS, "idle mailbox lifetime before reclamation")
	flag.IntVar(&config.IngressCap, "executor-ingress-capacity", config.IngressCap, "per-executor ingress queue capacity")
	flag.IntVar(&config.IngressDrain, "executor-ingress-drain-budget", config.IngressDrain, "max ingress events drained before running mailbox work")
	flag.Parse()
	if config.Executors <= 0 {
		config.Executors = runtime.NumCPU()
		if config.Executors <= 0 {
			config.Executors = 1
		}
	}

	// 设置日志
	logHandler := slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{
		Level: config.LogLevel,
	})
	logger := slog.New(logHandler)
	slog.SetDefault(logger)

	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_GOMAXPROCS")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 {
			slog.Error("invalid FPM_AGENT_GOMAXPROCS", "value", raw)
			os.Exit(1)
		}
		runtime.GOMAXPROCS(n)
	}
	blockProfileRate := 0
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_BLOCK_PROFILE_RATE")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 0 {
			slog.Error("invalid FPM_AGENT_BLOCK_PROFILE_RATE", "value", raw)
			os.Exit(1)
		}
		blockProfileRate = n
		runtime.SetBlockProfileRate(blockProfileRate)
	}
	mutexProfileFraction := 0
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_MUTEX_PROFILE_FRACTION")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 0 {
			slog.Error("invalid FPM_AGENT_MUTEX_PROFILE_FRACTION", "value", raw)
			os.Exit(1)
		}
		mutexProfileFraction = n
		runtime.SetMutexProfileFraction(mutexProfileFraction)
	}
	benchMode := false
	if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_BENCH_MODE")); raw != "" {
		b, err := strconv.ParseBool(raw)
		if err != nil {
			slog.Error("invalid FPM_AGENT_BENCH_MODE", "value", raw)
			os.Exit(1)
		}
		benchMode = b
	}

	// 检查权限
	if !hasRootPrivileges() {
		slog.Error("this program requires root privileges")
		slog.Error("please run with: sudo " + os.Args[0])
		os.Exit(1)
	}

	// 打印启动信息
	currentCookie, err := netns.GetCurrentCookie()
	if err != nil {
		slog.Error("failed to get current netns cookie", "error", err)
		os.Exit(1)
	}
	slog.Info("agent starting",
		"netns_cookie", currentCookie,
		"fpm_addr", config.FPMListenAddr,
		"docker_network", config.DockerNetwork,
		"bpf_pin_path", config.BPFPinPath,
		"fib_prealloc", config.FibPrealloc,
		"raw_fib_fastpath", rawFibFastPath,
		"disable_cookie2rid", disableCookie2RID,
		"inline_handle", inlineHandle,
		"test_mode", config.TestMode,
		"allow_link_scope", config.AllowLinkScope,
		"allow_local_dummy", config.AllowLocalDummy,
		"gomaxprocs", runtime.GOMAXPROCS(0),
		"executors", config.Executors,
		"mailbox_batch", config.MailboxBatch,
		"mailbox_idle_timeout_ms", config.MailboxIdleMS,
		"executor_ingress_capacity", config.IngressCap,
		"executor_ingress_drain_budget", config.IngressDrain,
		"block_profile_rate", blockProfileRate,
		"mutex_profile_fraction", mutexProfileFraction,
		"worker_affinity", strings.TrimSpace(os.Getenv("FPM_AGENT_WORKER_AFFINITY")),
		"executor_affinity", strings.TrimSpace(os.Getenv("FPM_AGENT_EXECUTOR_AFFINITY")),
	)

	// 创建 context
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// 确保 BPF pin 目录存在
	if err := bpf.EnsurePinPath(config.BPFPinPath); err != nil {
		slog.Error("failed to create BPF pin path", "error", err)
		os.Exit(1)
	}

	// 创建 Registry
	registry := discovery.NewRegistry()

	// Test mode: 注册一个假的容器信息，以便 fpm_sender 可以直接连接
	if config.TestMode {
		testInfo := &discovery.ContainerInfo{
			ContainerID: "test-container",
			Name:        "test",
			IP:          net.ParseIP("127.0.0.1"),
			PID:         1, // 使用 PID 1 作为占位符
			Cookie:      currentCookie,
		}
		if err := registry.Upsert(testInfo); err != nil {
			slog.Error("failed to register test container", "error", err)
			os.Exit(1)
		}
		slog.Info("test mode: registered test container", "ip", "127.0.0.1", "cookie", currentCookie)
	}

	// 创建路由过滤器
	mgmtNet := route.MustParseCIDR(config.MgmtNetwork)
	routeFilter := route.DefaultFilter(mgmtNet)
	canaryMon := fpm.NewCanaryMonitor()
	if prefixCIDR := strings.TrimSpace(os.Getenv("FPM_AGENT_CANARY_PREFIX")); prefixCIDR != "" {
		_, prefixNet, err := net.ParseCIDR(prefixCIDR)
		if err != nil {
			slog.Error("invalid canary prefix", "prefix", prefixCIDR, "error", err)
			os.Exit(1)
		}
		protocols := []int{}
		if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_CANARY_PROTOCOLS")); raw != "" {
			for _, token := range strings.Split(raw, ",") {
				token = strings.TrimSpace(token)
				if token == "" {
					continue
				}
				proto, err := strconv.Atoi(token)
				if err != nil {
					slog.Error("invalid canary protocol", "value", token, "error", err)
					os.Exit(1)
				}
				protocols = append(protocols, proto)
			}
		}
		requireTable := false
		canaryTableID := uint32(0)
		if raw := strings.TrimSpace(os.Getenv("FPM_AGENT_CANARY_TABLE")); raw != "" {
			tableID, err := strconv.ParseUint(raw, 10, 32)
			if err != nil {
				slog.Error("invalid canary table", "value", raw, "error", err)
				os.Exit(1)
			}
			canaryTableID = uint32(tableID)
			requireTable = true
		}
		canaryFamily := 0
		if prefixNet.IP.To4() != nil {
			canaryFamily = route.AF_INET
		} else {
			canaryFamily = route.AF_INET6
		}
		canaryMon.Configure(prefixNet, canaryFamily, canaryTableID, requireTable, protocols, 0, false)
		slog.Info("canary monitor enabled",
			"prefix", prefixNet.String(),
			"table_id", canaryTableID,
			"require_table", requireTable,
			"protocols", protocols,
		)
	}

	var installMon *bpf.InstallWindowMonitor
	if os.Getenv("FPM_AGENT_INSTALL_WINDOW") == "1" {
		idleMs, _ := strconv.Atoi(os.Getenv("FPM_AGENT_INSTALL_WINDOW_IDLE_MS"))
		if idleMs <= 0 {
			idleMs = 5000
		}
		autoResetMs, _ := strconv.Atoi(os.Getenv("FPM_AGENT_INSTALL_WINDOW_AUTO_RESET_MS"))
		if autoResetMs < 0 {
			autoResetMs = 0
		}
		installMon = bpf.NewInstallWindowMonitor(bpf.InstallWindowMonitorConfig{
			IdleThreshold:  time.Duration(idleMs) * time.Millisecond,
			PrintEvery:     time.Second,
			AutoResetAfter: time.Duration(autoResetMs) * time.Millisecond,
		})
		go installMon.Run(ctx)
	}

	// 创建 BPF Manager
	var bpfMgr *bpf.Manager
	bpfMgr, err = bpf.NewManager(bpf.ManagerConfig{
		PinPath:           config.BPFPinPath,
		Logger:            logger,
		Classifier:        makeIfClassifier(registry),
		InstallMon:        installMon,
		FibPrealloc:       config.FibPrealloc,
		InnerFibEntries:   config.InnerFibEntries,
		RawFibFastPath:    rawFibFastPath,
		DisableCookie2RID: disableCookie2RID,
		BenchMode:         benchMode,
		AllowLinkScope:    config.TestMode || config.AllowLinkScope,
		AllowLocalDummy:   config.TestMode || config.AllowLocalDummy,
	})
	if err != nil {
		slog.Warn("BPF manager not available, running in log-only mode", "error", err)
		bpfMgr = nil
	} else {
		defer bpfMgr.Close()
		slog.Info("BPF manager initialized")
	}

	_ = registry

	// 创建路由处理器
	var routeHandler fpm.RouteHandler
	if bpfMgr != nil {
		routeHandler = bpfMgr
	} else {
		// Log-only mode
		routeHandler = fpm.RouteHandlerFunc(func(cookie netns.Cookie, update route.Update) error {
			slog.Debug("route update (log-only)",
				"cookie", cookie,
				"op", update.Op.String(),
				"prefix", update.PrefixString(),
			)
			return nil
		})
	}
	routeHandler = fpm.WrapRouteHandlerWithCanary(routeHandler, canaryMon)

	shardedHandler := fpm.NewShardedRouteHandler(routeHandler, config.IngressCap, logger)
	executorAffinity := strings.TrimSpace(os.Getenv("FPM_AGENT_EXECUTOR_AFFINITY"))
	if executorAffinity == "" {
		executorAffinity = strings.TrimSpace(os.Getenv("FPM_AGENT_SHARD_EXECUTOR_AFFINITY"))
	}
	var executorCPUs []int
	if executorAffinity == "auto" {
		n := runtime.NumCPU()
		executorCPUs = make([]int, 0, n)
		for i := 0; i < n; i++ {
			executorCPUs = append(executorCPUs, i)
		}
	} else if executorAffinity == "auto-socket" {
		m, err := socketCPUs()
		if err == nil {
			executorCPUs = interleaveCPUsBySocket(m)
		}
	} else if strings.HasPrefix(executorAffinity, "socket") {
		socketIDStr := strings.TrimPrefix(executorAffinity, "socket")
		if socketID, err := strconv.Atoi(socketIDStr); err == nil {
			if m, err := socketCPUs(); err == nil {
				executorCPUs = m[socketID]
			}
		}
	} else if executorAffinity != "" {
		if list, err := parseCPUList(executorAffinity); err == nil {
			executorCPUs = list
		}
	}
	shardedHandler.ConfigureExecutors(fpm.ExecutorConfig{
		Count:              config.Executors,
		IngressCapacity:    config.IngressCap,
		MailboxBatch:       config.MailboxBatch,
		MailboxIdleTimeout: time.Duration(config.MailboxIdleMS) * time.Millisecond,
		IngressDrainBudget: config.IngressDrain,
		CPUs:               executorCPUs,
	})
	if inlineHandle {
		shardedHandler.SetInlineCleanup(true)
	}

	go func() {
		if err := shardedHandler.Run(ctx); err != nil && ctx.Err() == nil {
			slog.Error("sharded handler error", "error", err)
		}
	}()

	// 创建容器事件处理器
	containerHandler := &containerEventHandler{bpfMgr: bpfMgr}

	// 创建 Docker Watcher
	watcher, err := discovery.NewDockerWatcher(registry, discovery.DockerWatcherConfig{
		NetworkName: config.DockerNetwork,
		Label:       config.DockerLabel,
		Handler:     containerHandler,
		Logger:      logger,
	})
	if err != nil {
		slog.Error("failed to create docker watcher", "error", err)
		os.Exit(1)
	}
	defer watcher.Close()

	// 创建 FPM Server
	fpmServer := fpm.NewServer(fpm.ServerConfig{
		Addr:         config.FPMListenAddr,
		Registry:     registry,
		Handler:      shardedHandler,
		Filter:       routeFilter,
		Logger:       logger,
		Canary:       canaryMon,
		InlineHandle: inlineHandle,
	})

	// 启动 Docker Watcher
	go func() {
		if err := watcher.Run(ctx); err != nil && ctx.Err() == nil {
			slog.Error("docker watcher error", "error", err)
		}
	}()

	// 启动 FPM Server
	go func() {
		if err := fpmServer.Run(ctx); err != nil && ctx.Err() == nil {
			slog.Error("fpm server error", "error", err)
		}
	}()

	// 管理接口
	go func() {
		mux := http.NewServeMux()
		mux.HandleFunc("/debug/pprof/", pprof.Index)
		mux.HandleFunc("/debug/pprof/cmdline", pprof.Cmdline)
		mux.HandleFunc("/debug/pprof/profile", pprof.Profile)
		mux.HandleFunc("/debug/pprof/symbol", pprof.Symbol)
		mux.HandleFunc("/debug/pprof/trace", pprof.Trace)
		mux.HandleFunc("/admin/fib", func(w http.ResponseWriter, r *http.Request) {
			format := r.URL.Query().Get("format")
			if format == "" {
				format = "json"
			}
			by := r.URL.Query().Get("by")
			topN := 0
			if v := r.URL.Query().Get("top"); v != "" {
				if n, err := strconv.Atoi(v); err == nil && n > 0 {
					topN = n
				}
			}

			if bpfMgr == nil {
				if format == "text" {
					w.Header().Set("Content-Type", "text/plain; charset=utf-8")
					fmt.Fprintln(w, "mode: log-only")
				} else {
					w.Header().Set("Content-Type", "application/json")
					enc := json.NewEncoder(w)
					enc.SetIndent("", "  ")
					_ = enc.Encode(map[string]any{"mode": "log-only"})
				}
				return
			}
			stats := bpfMgr.FibRouterStats()
			sort.Slice(stats, func(i, j int) bool { return stats[i].Count > stats[j].Count })
			if topN > 0 && topN < len(stats) {
				stats = stats[:topN]
			}
			total := 0
			for _, s := range stats {
				total += s.Count
			}
			usage := bpfMgr.MapUsage()
			if format == "text" {
				w.Header().Set("Content-Type", "text/plain; charset=utf-8")
				fmt.Fprintf(w, "Summary:\n")
				fmt.Fprintf(w, "- total_routers: %d\n", len(stats))
				fmt.Fprintf(w, "- total_routes: %d\n", total)
				if usage.Cookie2RIDMax > 0 {
					p := float64(usage.Cookie2RIDCurrent) / float64(usage.Cookie2RIDMax) * 100
					fmt.Fprintf(w, "- cookie2rid: %d / %d (%.2f%%)\n", usage.Cookie2RIDCurrent, usage.Cookie2RIDMax, p)
				}
				if usage.FibDirMax > 0 {
					p := float64(usage.FibDirCurrent) / float64(usage.FibDirMax) * 100
					fmt.Fprintf(w, "- fib_dir: %d / %d (%.2f%%)\n", usage.FibDirCurrent, usage.FibDirMax, p)
				}
				switch by {
				case "cookie":
					type cookieAgg struct {
						Cookie      netns.Cookie
						RouterCount int
						RouteCount  int
					}
					aggm := make(map[netns.Cookie]*cookieAgg)
					for _, s := range bpfMgr.FibRouterStats() {
						a, ok := aggm[s.Cookie]
						if !ok {
							a = &cookieAgg{Cookie: s.Cookie}
							aggm[s.Cookie] = a
						}
						a.RouterCount++
						a.RouteCount += s.Count
					}
					aggs := make([]cookieAgg, 0, len(aggm))
					for _, a := range aggm {
						aggs = append(aggs, *a)
					}
					sort.Slice(aggs, func(i, j int) bool { return aggs[i].RouteCount > aggs[j].RouteCount })
					if topN > 0 && topN < len(aggs) {
						aggs = aggs[:topN]
					}
					fmt.Fprintf(w, "\nBy Cookie:\n")
					for _, a := range aggs {
						fmt.Fprintf(w, "cookie=%d routers=%d routes=%d\n", a.Cookie, a.RouterCount, a.RouteCount)
					}
				default:
					fmt.Fprintf(w, "\nRouters:\n")
					for _, s := range stats {
						fmt.Fprintf(w, "cookie=%d rid=%d routes=%d\n", s.Cookie, s.RID, s.Count)
					}
				}
			} else {
				resp := map[string]any{
					"summary": map[string]any{
						"total_routers": len(stats),
						"total_routes":  total,
						"cookie2rid": map[string]any{
							"current": usage.Cookie2RIDCurrent,
							"max":     usage.Cookie2RIDMax,
							"usage":   fmt.Sprintf("%.2f%%", float64(usage.Cookie2RIDCurrent)/float64(usage.Cookie2RIDMax)*100),
						},
						"fib_dir": map[string]any{
							"current": usage.FibDirCurrent,
							"max":     usage.FibDirMax,
							"usage":   fmt.Sprintf("%.2f%%", float64(usage.FibDirCurrent)/float64(usage.FibDirMax)*100),
						},
					},
				}
				switch by {
				case "cookie":
					type cookieAgg struct {
						Cookie      netns.Cookie `json:"cookie"`
						RouterCount int          `json:"routers"`
						RouteCount  int          `json:"routes"`
					}
					aggm := make(map[netns.Cookie]*cookieAgg)
					for _, s := range bpfMgr.FibRouterStats() {
						a, ok := aggm[s.Cookie]
						if !ok {
							a = &cookieAgg{Cookie: s.Cookie}
							aggm[s.Cookie] = a
						}
						a.RouterCount++
						a.RouteCount += s.Count
					}
					aggs := make([]cookieAgg, 0, len(aggm))
					for _, a := range aggm {
						aggs = append(aggs, *a)
					}
					sort.Slice(aggs, func(i, j int) bool { return aggs[i].RouteCount > aggs[j].RouteCount })
					if topN > 0 && topN < len(aggs) {
						aggs = aggs[:topN]
					}
					resp["cookies"] = aggs
				default:
					resp["routers"] = stats
				}
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(resp)
			}
		})
		mux.HandleFunc("/admin/canary", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(canaryMon.Snapshot())
		})
		mux.HandleFunc("/admin/test/containers", func(w http.ResponseWriter, r *http.Request) {
			if !config.TestMode {
				http.Error(w, "test mode disabled", http.StatusForbidden)
				return
			}

			writeJSON := func(status int, payload any) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(status)
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(payload)
			}

			switch r.Method {
			case http.MethodGet:
				infos := registry.List()
				sort.Slice(infos, func(i, j int) bool {
					return infos[i].IP.String() < infos[j].IP.String()
				})
				writeJSON(http.StatusOK, map[string]any{
					"count":      len(infos),
					"containers": infos,
				})
			case http.MethodDelete:
				registry.Clear()
				testInfo := &discovery.ContainerInfo{
					ContainerID: "test-container",
					Name:        "test",
					IP:          net.ParseIP("127.0.0.1"),
					PID:         1,
					Cookie:      currentCookie,
				}
				if err := registry.Upsert(testInfo); err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
				writeJSON(http.StatusOK, map[string]any{
					"cleared": true,
					"default": testInfo,
				})
			case http.MethodPost:
				q := r.URL.Query()
				count := 1
				if raw := strings.TrimSpace(q.Get("count")); raw != "" {
					n, err := strconv.Atoi(raw)
					if err != nil || n <= 0 {
						http.Error(w, "invalid count", http.StatusBadRequest)
						return
					}
					count = n
				}

				baseCookieRaw := strings.TrimSpace(q.Get("base_cookie"))
				if baseCookieRaw == "" {
					baseCookieRaw = strings.TrimSpace(q.Get("cookie"))
				}
				if baseCookieRaw == "" {
					http.Error(w, "missing cookie/base_cookie", http.StatusBadRequest)
					return
				}
				baseCookieU64, err := strconv.ParseUint(baseCookieRaw, 10, 64)
				if err != nil || baseCookieU64 == 0 {
					http.Error(w, "invalid cookie/base_cookie", http.StatusBadRequest)
					return
				}

				baseIPRaw := strings.TrimSpace(q.Get("base_ip"))
				if baseIPRaw == "" {
					baseIPRaw = strings.TrimSpace(q.Get("ip"))
				}
				if baseIPRaw == "" {
					http.Error(w, "missing ip/base_ip", http.StatusBadRequest)
					return
				}
				baseIP := net.ParseIP(baseIPRaw).To4()
				if baseIP == nil {
					http.Error(w, "invalid ip/base_ip", http.StatusBadRequest)
					return
				}

				namePrefix := strings.TrimSpace(q.Get("name_prefix"))
				if namePrefix == "" {
					namePrefix = "test"
				}
				idPrefix := strings.TrimSpace(q.Get("id_prefix"))
				if idPrefix == "" {
					idPrefix = "test-container"
				}
				pid := 1
				if raw := strings.TrimSpace(q.Get("pid")); raw != "" {
					n, err := strconv.Atoi(raw)
					if err != nil || n <= 0 {
						http.Error(w, "invalid pid", http.StatusBadRequest)
						return
					}
					pid = n
				}

				registered := make([]*discovery.ContainerInfo, 0, count)
				for i := 0; i < count; i++ {
					ip := addIPv4(baseIP, uint32(i))
					if ip == nil {
						http.Error(w, "invalid generated ip", http.StatusBadRequest)
						return
					}
					info := &discovery.ContainerInfo{
						ContainerID: fmt.Sprintf("%s-%d", idPrefix, i),
						Name:        fmt.Sprintf("%s-%d", namePrefix, i),
						IP:          ip,
						PID:         pid,
						Cookie:      netns.Cookie(baseCookieU64 + uint64(i)),
					}
					if err := registry.Upsert(info); err != nil {
						http.Error(w, err.Error(), http.StatusInternalServerError)
						return
					}
					registered = append(registered, info)
				}
				writeJSON(http.StatusOK, map[string]any{
					"registered": registered,
					"count":      len(registered),
				})
			default:
				http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			}
		})
		mux.HandleFunc("/admin/canary/configure", func(w http.ResponseWriter, r *http.Request) {
			prefixCIDR := strings.TrimSpace(r.URL.Query().Get("prefix"))
			if prefixCIDR == "" {
				http.Error(w, "missing prefix", http.StatusBadRequest)
				return
			}
			_, prefixNet, err := net.ParseCIDR(prefixCIDR)
			if err != nil {
				http.Error(w, "invalid prefix: "+err.Error(), http.StatusBadRequest)
				return
			}
			protocols := []int{}
			if raw := strings.TrimSpace(r.URL.Query().Get("protocols")); raw != "" {
				for _, token := range strings.Split(raw, ",") {
					token = strings.TrimSpace(token)
					if token == "" {
						continue
					}
					proto, err := strconv.Atoi(token)
					if err != nil {
						http.Error(w, "invalid protocol: "+token, http.StatusBadRequest)
						return
					}
					protocols = append(protocols, proto)
				}
			}
			requireTable := false
			tableID := uint32(0)
			scopeCookie := netns.Cookie(0)
			requireCookie := false
			if raw := strings.TrimSpace(r.URL.Query().Get("table")); raw != "" {
				parsed, err := strconv.ParseUint(raw, 10, 32)
				if err != nil {
					http.Error(w, "invalid table: "+err.Error(), http.StatusBadRequest)
					return
				}
				tableID = uint32(parsed)
				requireTable = true
			}
			if raw := strings.TrimSpace(r.URL.Query().Get("pid")); raw != "" {
				pid, err := strconv.Atoi(raw)
				if err != nil || pid <= 0 {
					http.Error(w, "invalid pid", http.StatusBadRequest)
					return
				}
				cookie, err := netns.GetCookie(pid)
				if err != nil {
					http.Error(w, "get cookie: "+err.Error(), http.StatusInternalServerError)
					return
				}
				scopeCookie = cookie
				requireCookie = true
			}
			family := route.AF_INET
			if prefixNet.IP.To4() == nil {
				family = route.AF_INET6
			}
			canaryMon.Configure(prefixNet, family, tableID, requireTable, protocols, scopeCookie, requireCookie)
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(canaryMon.Snapshot())
		})
		mux.HandleFunc("/admin/canary/reset", func(w http.ResponseWriter, r *http.Request) {
			canaryMon.Reset()
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			fmt.Fprintln(w, "ok")
		})
		mux.HandleFunc("/admin/canary/trigger", func(w http.ResponseWriter, r *http.Request) {
			startNS, err := strconv.ParseInt(strings.TrimSpace(r.URL.Query().Get("start_ns")), 10, 64)
			if err != nil || startNS <= 0 {
				http.Error(w, "invalid start_ns", http.StatusBadRequest)
				return
			}
			canaryMon.SetTriggerStartNS(startNS)
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(canaryMon.Snapshot())
		})
		mux.HandleFunc("/admin/canary/disable", func(w http.ResponseWriter, r *http.Request) {
			canaryMon.Disable()
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(canaryMon.Snapshot())
		})
		mux.HandleFunc("/admin/profile/enable", func(w http.ResponseWriter, r *http.Request) {
			pid, err := strconv.Atoi(strings.TrimSpace(r.URL.Query().Get("pid")))
			if err != nil || pid <= 0 {
				http.Error(w, "invalid pid", http.StatusBadRequest)
				return
			}
			cookie, err := netns.GetCookie(pid)
			if err != nil {
				http.Error(w, "get cookie: "+err.Error(), http.StatusInternalServerError)
				return
			}
			tableID := canonicalRouterTableID
			shardedHandler.EnableShardProfile(cookie, tableID)
			if bpfMgr != nil {
				bpfMgr.EnableShardedProfile(cookie, tableID)
			}
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"ok":     true,
				"pid":    pid,
				"cookie": uint64(cookie),
			})
		})
		mux.HandleFunc("/admin/profile/disable", func(w http.ResponseWriter, r *http.Request) {
			pid, err := strconv.Atoi(strings.TrimSpace(r.URL.Query().Get("pid")))
			if err != nil || pid <= 0 {
				http.Error(w, "invalid pid", http.StatusBadRequest)
				return
			}
			cookie, err := netns.GetCookie(pid)
			if err != nil {
				http.Error(w, "get cookie: "+err.Error(), http.StatusInternalServerError)
				return
			}
			tableID := canonicalRouterTableID
			handlerProfile, handlerOK := shardedHandler.DisableShardProfile(cookie, tableID)
			managerProfile := bpf.ShardedRouteProfile{}
			managerOK := false
			if bpfMgr != nil {
				managerProfile, managerOK = bpfMgr.DisableShardedProfile(cookie, tableID)
			}
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"ok":                 handlerOK || managerOK,
				"pid":                pid,
				"cookie":             uint64(cookie),
				"handler_profile":    handlerProfile,
				"handler_profile_ok": handlerOK,
				"queue_profile":      handlerProfile,
				"queue_profile_ok":   handlerOK,
				"manager_profile":    managerProfile,
				"manager_profile_ok": managerOK,
			})
		})
		mux.HandleFunc("/admin/fpm/workers", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(fpmServer.WorkerStateSnapshot())
		})
		mux.HandleFunc("/admin/fpm/workers/reset", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(fpmServer.ResetWorkerStats())
		})
		mux.HandleFunc("/admin/fpm/executors", func(w http.ResponseWriter, r *http.Request) {
			format := strings.TrimSpace(r.URL.Query().Get("format"))
			if format == "" {
				format = "json"
			}
			topMailboxes := 8
			if raw := strings.TrimSpace(r.URL.Query().Get("top_mailboxes")); raw != "" {
				if n, err := strconv.Atoi(raw); err == nil && n >= 0 {
					topMailboxes = n
				}
			}
			snap, err := shardedHandler.ExecutorStateSnapshot(r.Context(), topMailboxes)
			if err != nil {
				http.Error(w, err.Error(), http.StatusGatewayTimeout)
				return
			}
			if format == "text" {
				w.Header().Set("Content-Type", "text/plain; charset=utf-8")
				fmt.Fprintf(w, "Summary:\n")
				fmt.Fprintf(w, "- executors: %d\n", snap.Summary.Count)
				fmt.Fprintf(w, "- ingress_depth: %d\n", snap.Summary.IngressDepth)
				fmt.Fprintf(w, "- active_mailboxes: %d\n", snap.Summary.ActiveMailboxes)
				fmt.Fprintf(w, "- total_mailboxes: %d\n", snap.Summary.TotalMailboxes)
				fmt.Fprintf(w, "- pending_routes: %d\n", snap.Summary.PendingRoutes)
				fmt.Fprintf(w, "- max_pending_routes: %d\n", snap.Summary.MaxPendingRoutes)
				fmt.Fprintf(w, "- route_events: %d\n", snap.Summary.RouteEvents)
				fmt.Fprintf(w, "- reset_events: %d\n", snap.Summary.ResetEvents)
				fmt.Fprintf(w, "- dropped_routes: %d\n", snap.Summary.DroppedRoutes)
				fmt.Fprintf(w, "- batch_runs: %d\n", snap.Summary.BatchRuns)
				fmt.Fprintf(w, "- batch_routes: %d\n", snap.Summary.BatchRoutes)
				fmt.Fprintf(w, "- batch_max_routes: %d\n", snap.Summary.BatchMaxRoutes)
				fmt.Fprintf(w, "- batch_exec_ns: %d\n", snap.Summary.BatchExecNS)
				fmt.Fprintf(w, "- batch_exec_max_ns: %d\n", snap.Summary.BatchExecMaxNS)
				fmt.Fprintf(w, "- batch_requeues: %d\n", snap.Summary.BatchRequeues)
				fmt.Fprintf(w, "- batch_completes: %d\n", snap.Summary.BatchCompletes)
				fmt.Fprintf(w, "- batch_empty_polls: %d\n", snap.Summary.BatchEmptyPolls)
				fmt.Fprintf(w, "- ingress_drain_calls: %d\n", snap.Summary.IngressDrainCalls)
				fmt.Fprintf(w, "- ingress_drains: %d\n", snap.Summary.IngressDrains)
				fmt.Fprintf(w, "- ingress_drain_empty: %d\n", snap.Summary.IngressDrainEmpty)
				fmt.Fprintf(w, "- ingress_drain_max_events: %d\n", snap.Summary.IngressDrainMaxEvents)
				fmt.Fprintf(w, "- ingress_drain_ns: %d\n", snap.Summary.IngressDrainNS)
				fmt.Fprintf(w, "- ingress_drain_max_ns: %d\n", snap.Summary.IngressDrainMaxNS)
				fmt.Fprintf(w, "- ingress_events_drained: %d\n", snap.Summary.IngressEventsDrained)
				fmt.Fprintf(w, "- loop_turns: %d\n", snap.Summary.LoopTurns)
				fmt.Fprintf(w, "- work_turns: %d\n", snap.Summary.WorkTurns)
				fmt.Fprintf(w, "- idle_turns: %d\n", snap.Summary.IdleTurns)
				fmt.Fprintf(w, "- drain_then_batch_turns: %d\n", snap.Summary.DrainThenBatchTurns)
				fmt.Fprintf(w, "- drain_only_turns: %d\n", snap.Summary.DrainOnlyTurns)
				fmt.Fprintf(w, "- batch_only_turns: %d\n", snap.Summary.BatchOnlyTurns)
				fmt.Fprintf(w, "- select_wakeups: %d\n", snap.Summary.SelectWakeups)
				fmt.Fprintf(w, "- select_wake_ingress: %d\n", snap.Summary.SelectWakeIngress)
				fmt.Fprintf(w, "- select_wake_snapshot: %d\n", snap.Summary.SelectWakeSnapshot)
				fmt.Fprintf(w, "- select_wake_reclaim: %d\n", snap.Summary.SelectWakeReclaim)
				fmt.Fprintf(w, "- select_wake_context: %d\n", snap.Summary.SelectWakeContext)
				fmt.Fprintf(w, "- select_wake_follow_work: %d\n", snap.Summary.SelectWakeFollowWork)
				fmt.Fprintf(w, "- select_wake_follow_idle: %d\n", snap.Summary.SelectWakeFollowIdle)
				fmt.Fprintf(w, "- select_wait_ns: %d\n", snap.Summary.SelectWaitNS)
				fmt.Fprintf(w, "- select_wait_max_ns: %d\n", snap.Summary.SelectWaitMaxNS)
				fmt.Fprintf(w, "\nExecutors:\n")
				for _, exec := range snap.Executors {
					fmt.Fprintf(w, "id=%d cpu=%d ingress=%d/%d active_mailboxes=%d total_mailboxes=%d pending_routes=%d max_pending_routes=%d route_events=%d reset_events=%d dropped_routes=%d batch_runs=%d batch_routes=%d batch_max_routes=%d batch_exec_ns=%d batch_exec_max_ns=%d batch_requeues=%d batch_completes=%d batch_empty_polls=%d ingress_drain_calls=%d ingress_drains=%d ingress_drain_empty=%d ingress_drain_max_events=%d ingress_drain_ns=%d ingress_drain_max_ns=%d ingress_events_drained=%d loop_turns=%d work_turns=%d idle_turns=%d drain_then_batch_turns=%d drain_only_turns=%d batch_only_turns=%d select_wakeups=%d select_wake_ingress=%d select_wake_snapshot=%d select_wake_reclaim=%d select_wake_context=%d select_wake_follow_work=%d select_wake_follow_idle=%d select_wait_ns=%d select_wait_max_ns=%d\n",
						exec.ID,
						exec.CPU,
						exec.IngressDepth,
						exec.IngressCapacity,
						exec.ActiveMailboxes,
						exec.TotalMailboxes,
						exec.PendingRoutes,
						exec.MaxPendingRoutes,
						exec.RouteEvents,
						exec.ResetEvents,
						exec.DroppedRoutes,
						exec.BatchRuns,
						exec.BatchRoutes,
						exec.BatchMaxRoutes,
						exec.BatchExecNS,
						exec.BatchExecMaxNS,
						exec.BatchRequeues,
						exec.BatchCompletes,
						exec.BatchEmptyPolls,
						exec.IngressDrainCalls,
						exec.IngressDrains,
						exec.IngressDrainEmpty,
						exec.IngressDrainMaxEvents,
						exec.IngressDrainNS,
						exec.IngressDrainMaxNS,
						exec.IngressEventsDrained,
						exec.LoopTurns,
						exec.WorkTurns,
						exec.IdleTurns,
						exec.DrainThenBatchTurns,
						exec.DrainOnlyTurns,
						exec.BatchOnlyTurns,
						exec.SelectWakeups,
						exec.SelectWakeIngress,
						exec.SelectWakeSnapshot,
						exec.SelectWakeReclaim,
						exec.SelectWakeContext,
						exec.SelectWakeFollowWork,
						exec.SelectWakeFollowIdle,
						exec.SelectWaitNS,
						exec.SelectWaitMaxNS,
					)
					if len(exec.TopMailboxes) == 0 {
						continue
					}
					fmt.Fprintf(w, "  top_mailboxes:")
					for i, mb := range exec.TopMailboxes {
						if i == 0 {
							fmt.Fprintf(w, " ")
						} else {
							fmt.Fprintf(w, ", ")
						}
						fmt.Fprintf(w, "cookie=%d pending=%d active=%t", mb.Cookie, mb.Pending, mb.Active)
					}
					fmt.Fprintln(w)
				}
				return
			}
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(snap)
		})
		mux.HandleFunc("/admin/router/inplace_update", func(w http.ResponseWriter, r *http.Request) {
			if bpfMgr == nil {
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}
			q := r.URL.Query()
			cookieU64 := uint64(0)
			if v := q.Get("cookie"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 64); err == nil {
					cookieU64 = x
				}
			} else {
				if c, err := netns.GetCurrentCookie(); err == nil {
					cookieU64 = uint64(c)
				}
			}
			tableID := canonicalRouterTableID
			count := 10000
			if v := q.Get("count"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					count = x
				}
			}
			startIPStr := q.Get("start")
			if startIPStr == "" {
				startIPStr = "20.0.0.0"
			}
			startIP := net.ParseIP(startIPStr).To4()
			if startIP == nil {
				http.Error(w, "invalid start ip", http.StatusBadRequest)
				return
			}
			plen := uint8(32)
			if v := q.Get("plen"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 8); err == nil {
					plen = uint8(x)
				}
			}
			ifindex := uint32(1)
			if v := q.Get("ifindex"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 32); err == nil {
					ifindex = uint32(x)
				}
			}
			gwStr := q.Get("gw")
			if gwStr == "" {
				gwStr = "10.255.0.2"
			}
			gwIP := net.ParseIP(gwStr).To4()
			if gwIP == nil {
				http.Error(w, "invalid gw ip", http.StatusBadRequest)
				return
			}
			sleepUs := 0
			if v := q.Get("sleep_us"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x >= 0 {
					sleepUs = x
				}
			}
			mode := q.Get("mode")
			if mode == "" {
				mode = "raw"
			}

			startU := binary.BigEndian.Uint32(startIP)
			var prep *bpf.PreparedRouteUpdate
			if mode == "prepared" {
				prep, err = bpfMgr.PrepareRouteReplace(netns.Cookie(cookieU64), tableID, ifindex, gwIP)
				if err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
				if err := bpfMgr.EnsurePreparedCookie2RID(prep); err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
			}
			t0 := time.Now()
			ipb := make([]byte, 4)
			upd := route.Update{
				Op:        route.OpReplace,
				Family:    route.AF_INET,
				TableID:   tableID,
				Prefix:    net.IP(ipb),
				PrefixLen: plen,
				NextHops: []route.NextHop{{
					IP:      gwIP,
					IfIndex: ifindex,
					Weight:  1,
				}},
			}
			for i := 0; i < count; i++ {
				u := startU + uint32(i)
				binary.BigEndian.PutUint32(ipb, u)
				var err error
				if mode == "prepared" {
					err = bpfMgr.UpdatePreparedRouteReplace(prep, upd)
				} else {
					err = bpfMgr.UpdateRoute(netns.Cookie(cookieU64), upd)
				}
				if err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
				if sleepUs > 0 {
					time.Sleep(time.Duration(sleepUs) * time.Microsecond)
				}
			}
			t1 := time.Now()

			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"cookie":   cookieU64,
				"count":    count,
				"start":    startIP.String(),
				"plen":     plen,
				"gw":       gwIP.String(),
				"ifindex":  ifindex,
				"ms":       float64(t1.Sub(t0)) / float64(time.Millisecond),
				"mode":     mode,
				"sleep_us": sleepUs,
			})
		})
		mux.HandleFunc("/admin/bench/sharded_inplace_update", func(w http.ResponseWriter, r *http.Request) {
			if bpfMgr == nil {
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}
			q := r.URL.Query()
			cookieU64 := uint64(0)
			if v := q.Get("cookie"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 64); err == nil {
					cookieU64 = x
				}
			} else {
				if c, err := netns.GetCurrentCookie(); err == nil {
					cookieU64 = uint64(c)
				}
			}
			tableID := canonicalRouterTableID
			count := 10000
			if v := q.Get("count"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					count = x
				}
			}
			repeat := 1
			if v := q.Get("repeat"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					repeat = x
				}
			}
			warmupRepeat := 1
			if v := q.Get("warmup_repeat"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x >= 0 {
					warmupRepeat = x
				}
			}
			shards := 1
			if v := q.Get("shards"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					shards = x
				}
			}
			startIPStr := q.Get("start")
			if startIPStr == "" {
				startIPStr = "20.0.0.0"
			}
			startIP := net.ParseIP(startIPStr).To4()
			if startIP == nil {
				http.Error(w, "invalid start ip", http.StatusBadRequest)
				return
			}
			plen := uint8(32)
			if v := q.Get("plen"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 8); err == nil {
					plen = uint8(x)
				}
			}
			ifindex := uint32(1)
			if v := q.Get("ifindex"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 32); err == nil {
					ifindex = uint32(x)
				}
			}
			gwStr := q.Get("gw")
			if gwStr == "" {
				gwStr = "10.255.0.2"
			}
			gwIP := net.ParseIP(gwStr).To4()
			if gwIP == nil {
				http.Error(w, "invalid gw ip", http.StatusBadRequest)
				return
			}
			sleepUs := 0
			if v := q.Get("sleep_us"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x >= 0 {
					sleepUs = x
				}
			}
			mode := q.Get("mode")
			if mode == "" {
				mode = "handler"
			}
			switch mode {
			case "handler", "handler_reuse", "handler_ptr", "handler_direct", "prepared", "raw", "rawsyscall":
			default:
				http.Error(w, "invalid mode", http.StatusBadRequest)
				return
			}
			affinityStr := q.Get("affinity")
			var cpus []int
			if affinityStr == "auto" {
				cpus = make([]int, 0, shards)
				for i := 0; i < shards; i++ {
					cpus = append(cpus, i)
				}
			} else if affinityStr == "auto-socket" {
				m, err := socketCPUs()
				if err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
				cpus = interleaveCPUsBySocket(m)
			} else if strings.HasPrefix(affinityStr, "socket") {
				socketIDStr := strings.TrimPrefix(affinityStr, "socket")
				socketID, err := strconv.Atoi(socketIDStr)
				if err != nil {
					http.Error(w, "invalid socket id", http.StatusBadRequest)
					return
				}
				m, err := socketCPUs()
				if err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
				cpus = m[socketID]
			} else if affinityStr != "" {
				var err error
				cpus, err = parseCPUList(affinityStr)
				if err != nil {
					http.Error(w, err.Error(), http.StatusBadRequest)
					return
				}
			}
			enableProfile := false
			if v := q.Get("profile"); v != "" {
				x, err := strconv.ParseBool(v)
				if err != nil {
					http.Error(w, "invalid profile flag", http.StatusBadRequest)
					return
				}
				enableProfile = x
			}
			startU := binary.BigEndian.Uint32(startIP)
			handlerBenchUpdates := make([][]route.Update, 0, shards)
			handlerBenchPrefixes := make([][]uint32, 0, shards)
			if mode == "handler_reuse" || mode == "handler_ptr" || mode == "handler_direct" {
				handlerBenchPrefixes = make([][]uint32, shards)
				for s := 0; s < shards; s++ {
					shardStartU := startU + uint32(s*count)
					prefixes := make([]uint32, count)
					for i := 0; i < count; i++ {
						prefixes[i] = shardStartU + uint32(i)
					}
					handlerBenchPrefixes[s] = prefixes
				}
			} else if mode != "prepared" && mode != "raw" && mode != "rawsyscall" {
				handlerBenchUpdates = make([][]route.Update, shards)
				for s := 0; s < shards; s++ {
					shardStartU := startU + uint32(s*count)
					nextHops := []route.NextHop{{
						IP:      gwIP,
						IfIndex: ifindex,
						Weight:  1,
					}}
					updates := make([]route.Update, count)
					for i := 0; i < count; i++ {
						u := shardStartU + uint32(i)
						updates[i] = route.Update{
							Op:      route.OpReplace,
							Family:  route.AF_INET,
							TableID: tableID,
							Prefix: net.IPv4(
								byte(u>>24),
								byte(u>>16),
								byte(u>>8),
								byte(u),
							),
							PrefixLen: plen,
							NextHops:  nextHops,
						}
					}
					handlerBenchUpdates[s] = updates
				}
			}

			mapFDs := make([]int, 0, shards)
			discoverMapFDs := false
			if v := q.Get("discover_map_fds"); v != "" {
				x, err := strconv.ParseBool(v)
				if err != nil {
					http.Error(w, "invalid discover_map_fds flag", http.StatusBadRequest)
					return
				}
				discoverMapFDs = x
			}
			runBenchPass := func(runRepeat int, collectProfile bool) (fpm.ShardProfile, bpf.ShardedRouteProfile, error) {
				if runRepeat <= 0 {
					return fpm.ShardProfile{}, bpf.ShardedRouteProfile{}, nil
				}
				if collectProfile {
					for s := 0; s < shards; s++ {
						cookie := netns.Cookie(cookieU64 + uint64(s))
						shardedHandler.EnableShardProfile(cookie, tableID)
						bpfMgr.EnableShardedProfile(cookie, tableID)
					}
				}

				var firstErr atomic.Value
				var wg sync.WaitGroup
				if mode == "prepared" || mode == "raw" || mode == "rawsyscall" {
					for s := 0; s < shards; s++ {
						wg.Add(1)
						go func(shardIdx int) {
							defer wg.Done()
							if len(cpus) > 0 {
								runtime.LockOSThread()
								defer runtime.UnlockOSThread()
								var set unix.CPUSet
								set.Set(cpus[shardIdx%len(cpus)])
								if err := unix.SchedSetaffinity(0, &set); err != nil {
									firstErr.CompareAndSwap(nil, err)
									return
								}
							}
							cookie := netns.Cookie(cookieU64 + uint64(shardIdx))
							prep, err := bpfMgr.PrepareRouteReplace(cookie, tableID, ifindex, gwIP)
							if err != nil {
								firstErr.CompareAndSwap(nil, err)
								return
							}
							if err := bpfMgr.EnsurePreparedCookie2RID(prep); err != nil {
								firstErr.CompareAndSwap(nil, err)
								return
							}

							shardStartU := startU + uint32(shardIdx*count)
							ipb := make([]byte, 4)
							var key bpf.FibKey
							key.PrefixLen = uint32(plen)
							mapFD := prep.InnerMap.FD()
							upd := route.Update{
								Op:        route.OpReplace,
								Family:    route.AF_INET,
								TableID:   tableID,
								Prefix:    net.IP(ipb),
								PrefixLen: plen,
								NextHops: []route.NextHop{{
									IP:      gwIP,
									IfIndex: ifindex,
									Weight:  1,
								}},
							}

							for r := 0; r < runRepeat; r++ {
								for i := 0; i < count; i++ {
									u := shardStartU + uint32(i)
									binary.BigEndian.PutUint32(ipb, u)
									if mode == "raw" || mode == "rawsyscall" {
										key.Addr = binary.LittleEndian.Uint32(ipb)
										if mode == "rawsyscall" {
											if err := bpfMapUpdate(mapFD, unsafe.Pointer(&key), unsafe.Pointer(&prep.Info), 0); err != nil {
												firstErr.CompareAndSwap(nil, err)
												return
											}
										} else {
											if err := prep.InnerMap.Update(&key, &prep.Info, ebpf.UpdateAny); err != nil {
												firstErr.CompareAndSwap(nil, err)
												return
											}
										}
									} else {
										if err := bpfMgr.UpdatePreparedRouteReplace(prep, upd); err != nil {
											firstErr.CompareAndSwap(nil, err)
											return
										}
									}
									if sleepUs > 0 {
										time.Sleep(time.Duration(sleepUs) * time.Microsecond)
									}
								}
							}
						}(s)
					}
				} else if mode == "handler_direct" {
					directHandlers := make([]*bpf.BenchConcreteShardHandler, 0, shards)
					for s := 0; s < shards; s++ {
						cookie := netns.Cookie(cookieU64 + uint64(s))
						directHandlers = append(directHandlers, bpfMgr.NewBenchConcreteShardHandler(cookie, tableID))
					}
					if len(mapFDs) == 0 {
						for _, handler := range directHandlers {
							mapFD, err := handler.InnerMapFD()
							if err != nil {
								return fpm.ShardProfile{}, bpf.ShardedRouteProfile{}, err
							}
							mapFDs = append(mapFDs, mapFD)
						}
					}
					for s := 0; s < shards; s++ {
						wg.Add(1)
						go func(shardIdx int) {
							defer wg.Done()
							if len(cpus) > 0 {
								runtime.LockOSThread()
								defer runtime.UnlockOSThread()
								var set unix.CPUSet
								set.Set(cpus[shardIdx%len(cpus)])
								if err := unix.SchedSetaffinity(0, &set); err != nil {
									firstErr.CompareAndSwap(nil, err)
									return
								}
							}
							handler := directHandlers[shardIdx]
							prefixes := handlerBenchPrefixes[shardIdx]
							ipb := make([]byte, 4)
							upd := route.Update{
								Op:        route.OpReplace,
								Family:    route.AF_INET,
								TableID:   tableID,
								Prefix:    net.IP(ipb),
								PrefixLen: plen,
								NextHops: []route.NextHop{{
									IP:      gwIP,
									IfIndex: ifindex,
									Weight:  1,
								}},
							}
							for r := 0; r < runRepeat; r++ {
								for i := 0; i < len(prefixes); i++ {
									binary.BigEndian.PutUint32(ipb, prefixes[i])
									if err := handler.HandleRoute(upd); err != nil {
										firstErr.CompareAndSwap(nil, err)
										return
									}
									if sleepUs > 0 {
										time.Sleep(time.Duration(sleepUs) * time.Microsecond)
									}
								}
							}
						}(s)
					}
				} else {
					benchShards := make([]*fpm.BenchShard, 0, shards)
					for s := 0; s < shards; s++ {
						cookie := netns.Cookie(cookieU64 + uint64(s))
						benchShards = append(benchShards, shardedHandler.NewBenchShard(cookie, tableID))
					}
					for s := 0; s < shards; s++ {
						wg.Add(1)
						go func(shardIdx int) {
							defer wg.Done()
							if len(cpus) > 0 {
								runtime.LockOSThread()
								defer runtime.UnlockOSThread()
								var set unix.CPUSet
								set.Set(cpus[shardIdx%len(cpus)])
								if err := unix.SchedSetaffinity(0, &set); err != nil {
									firstErr.CompareAndSwap(nil, err)
									return
								}
							}
							benchShard := benchShards[shardIdx]
							if mode == "handler_reuse" || mode == "handler_ptr" {
								prefixes := handlerBenchPrefixes[shardIdx]
								ipb := make([]byte, 4)
								upd := route.Update{
									Op:        route.OpReplace,
									Family:    route.AF_INET,
									TableID:   tableID,
									Prefix:    net.IP(ipb),
									PrefixLen: plen,
									NextHops: []route.NextHop{{
										IP:      gwIP,
										IfIndex: ifindex,
										Weight:  1,
									}},
								}
								for r := 0; r < runRepeat; r++ {
									for i := 0; i < len(prefixes); i++ {
										binary.BigEndian.PutUint32(ipb, prefixes[i])
										var err error
										if mode == "handler_ptr" {
											err = benchShard.HandlePtr(&upd)
										} else {
											err = benchShard.Handle(upd)
										}
										if err != nil {
											firstErr.CompareAndSwap(nil, err)
											return
										}
										if sleepUs > 0 {
											time.Sleep(time.Duration(sleepUs) * time.Microsecond)
										}
									}
								}
							} else {
								updates := handlerBenchUpdates[shardIdx]
								for r := 0; r < runRepeat; r++ {
									for i := 0; i < len(updates); i++ {
										upd := updates[i]
										if err := benchShard.Handle(upd); err != nil {
											firstErr.CompareAndSwap(nil, err)
											return
										}
										if sleepUs > 0 {
											time.Sleep(time.Duration(sleepUs) * time.Microsecond)
										}
									}
								}
							}
						}(s)
					}
				}
				wg.Wait()
				if v := firstErr.Load(); v != nil {
					return fpm.ShardProfile{}, bpf.ShardedRouteProfile{}, v.(error)
				}

				if mode != "prepared" {
					for s := 0; s < shards; s++ {
						cookie := netns.Cookie(cookieU64 + uint64(s))
						if !shardedHandler.SyncShard(cookie, tableID, 5*time.Minute) {
							return fpm.ShardProfile{}, bpf.ShardedRouteProfile{}, fmt.Errorf("timeout waiting sharded handler")
						}
					}
				}

				handlerProfile := fpm.ShardProfile{}
				managerProfile := bpf.ShardedRouteProfile{}
				if collectProfile {
					for s := 0; s < shards; s++ {
						cookie := netns.Cookie(cookieU64 + uint64(s))
						qp, _ := shardedHandler.DisableShardProfile(cookie, tableID)
						mp, _ := bpfMgr.DisableShardedProfile(cookie, tableID)
						if s == 0 {
							handlerProfile = qp
							managerProfile = mp
						}
					}
				}

				// Print path statistics for handler_direct mode
				if mode == "handler_direct" {
					fastHits := bpfMgr.BenchFastPathHits()
					slowHits := bpfMgr.BenchSlowPathHits()
					total := fastHits + slowHits
					var ratio float64
					if total > 0 {
						ratio = float64(fastHits) * 100 / float64(total)
					}
					slog.Info("bench path stats", "fast", fastHits, "slow", slowHits, "total", total, "fast_ratio_pct", ratio)
				}
				return handlerProfile, managerProfile, nil
			}

			if discoverMapFDs {
				if mode != "handler_direct" {
					http.Error(w, "discover_map_fds is only supported for handler_direct", http.StatusBadRequest)
					return
				}
				directHandlers := make([]*bpf.BenchConcreteShardHandler, 0, shards)
				for s := 0; s < shards; s++ {
					cookie := netns.Cookie(cookieU64 + uint64(s))
					directHandlers = append(directHandlers, bpfMgr.NewBenchConcreteShardHandler(cookie, tableID))
				}
				for _, handler := range directHandlers {
					mapFD, err := handler.InnerMapFD()
					if err != nil {
						http.Error(w, err.Error(), http.StatusInternalServerError)
						return
					}
					mapFDs = append(mapFDs, mapFD)
				}
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{
					"cookie":  cookieU64,
					"mode":    mode,
					"shards":  shards,
					"map_fds": mapFDs,
				})
				return
			}

			if _, _, err := runBenchPass(warmupRepeat, false); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}

			var totalProcessedBefore uint64
			var totalProcessedAfter uint64
			for s := 0; s < shards; s++ {
				cookie := netns.Cookie(cookieU64 + uint64(s))
				totalProcessedBefore += shardedHandler.ProcessedCountForShard(cookie, tableID)
			}

			t0 := time.Now()
			handlerProfile, managerProfile, err := runBenchPass(repeat, enableProfile)
			if err != nil {
				if err.Error() == "timeout waiting sharded handler" {
					http.Error(w, err.Error(), http.StatusGatewayTimeout)
				} else {
					http.Error(w, err.Error(), http.StatusInternalServerError)
				}
				return
			}
			for s := 0; s < shards; s++ {
				cookie := netns.Cookie(cookieU64 + uint64(s))
				totalProcessedAfter += shardedHandler.ProcessedCountForShard(cookie, tableID)
			}
			t1 := time.Now()
			enqueueBlockAvgNS := uint64(0)
			queueAvgNS := uint64(0)
			queueResidenceAvgNS := uint64(0)
			handleAvgNS := uint64(0)
			innerHandleAvgNS := uint64(0)
			postHandleAvgNS := uint64(0)
			if handlerProfile.Samples > 0 {
				enqueueBlockAvgNS = handlerProfile.EnqueueBlockNS / handlerProfile.Samples
				queueAvgNS = handlerProfile.QueueWaitNS / handlerProfile.Samples
				if queueAvgNS >= enqueueBlockAvgNS {
					queueResidenceAvgNS = queueAvgNS - enqueueBlockAvgNS
				}
				handleAvgNS = handlerProfile.HandleNS / handlerProfile.Samples
				innerHandleAvgNS = handlerProfile.InnerHandleNS / handlerProfile.Samples
				postHandleAvgNS = handlerProfile.PostHandleNS / handlerProfile.Samples
			}
			managerAvgTotalNS := uint64(0)
			managerAvgBaseNS := uint64(0)
			managerAvgBaseRIDNS := uint64(0)
			managerAvgBaseActiveNS := uint64(0)
			managerAvgBaseInnerNS := uint64(0)
			managerAvgLocalIfNS := uint64(0)
			managerAvgPrepareAddNS := uint64(0)
			managerAvgDeleteNS := uint64(0)
			managerAvgFibUpdateNS := uint64(0)
			if managerProfile.Samples > 0 {
				managerAvgTotalNS = managerProfile.TotalNS / managerProfile.Samples
				managerAvgBaseNS = managerProfile.BaseNS / managerProfile.Samples
				managerAvgBaseRIDNS = managerProfile.BaseRIDNS / managerProfile.Samples
				managerAvgBaseActiveNS = managerProfile.BaseActiveNS / managerProfile.Samples
				managerAvgBaseInnerNS = managerProfile.BaseInnerNS / managerProfile.Samples
				managerAvgLocalIfNS = managerProfile.LocalIfNS / managerProfile.Samples
				managerAvgPrepareAddNS = managerProfile.PrepareAddNS / managerProfile.Samples
				managerAvgDeleteNS = managerProfile.DeleteNS / managerProfile.Samples
				managerAvgFibUpdateNS = managerProfile.FibUpdateNS / managerProfile.Samples
			}

			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"cookie":           cookieU64,
				"mode":             mode,
				"shards":           shards,
				"map_fds":          mapFDs,
				"count_per_shard":  count,
				"warmup_repeat":    warmupRepeat,
				"repeat":           repeat,
				"total_count":      count * shards,
				"warmup_total_ops": count * shards * warmupRepeat,
				"total_ops":        count * shards * repeat,
				"start":            startIP.String(),
				"plen":             plen,
				"gw":               gwIP.String(),
				"ifindex":          ifindex,
				"ms":               float64(t1.Sub(t0)) / float64(time.Millisecond),
				"sleep_us":         sleepUs,
				"profile_enabled":  enableProfile,
				"processed_before": totalProcessedBefore,
				"processed_after":  totalProcessedAfter,
				"processed_delta":  totalProcessedAfter - totalProcessedBefore,
				"handler_profile": map[string]any{
					"samples":                handlerProfile.Samples,
					"enqueue_block_avg_ns":   enqueueBlockAvgNS,
					"enqueue_block_max_ns":   handlerProfile.EnqueueBlockMax,
					"queue_wait_avg_ns":      queueAvgNS,
					"queue_wait_max_ns":      handlerProfile.QueueWaitMax,
					"queue_residence_avg_ns": queueResidenceAvgNS,
					"handle_avg_ns":          handleAvgNS,
					"handle_max_ns":          handlerProfile.HandleMaxNS,
					"inner_handle_avg_ns":    innerHandleAvgNS,
					"inner_handle_max_ns":    handlerProfile.InnerHandleMax,
					"post_handle_avg_ns":     postHandleAvgNS,
					"post_handle_max_ns":     handlerProfile.PostHandleMax,
					"direct_hits":            handlerProfile.DirectHits,
					"fallback_hits":          handlerProfile.FallbackHits,
					"direct_ptr_hits":        handlerProfile.DirectPtrHits,
					"fallback_ptr_hits":      handlerProfile.FallbackPtrHits,
				},
				"queue_profile_compat": map[string]any{
					"samples":                handlerProfile.Samples,
					"enqueue_block_avg_ns":   enqueueBlockAvgNS,
					"enqueue_block_max_ns":   handlerProfile.EnqueueBlockMax,
					"queue_wait_avg_ns":      queueAvgNS,
					"queue_wait_max_ns":      handlerProfile.QueueWaitMax,
					"queue_residence_avg_ns": queueResidenceAvgNS,
					"handle_avg_ns":          handleAvgNS,
					"handle_max_ns":          handlerProfile.HandleMaxNS,
					"inner_handle_avg_ns":    innerHandleAvgNS,
					"inner_handle_max_ns":    handlerProfile.InnerHandleMax,
					"post_handle_avg_ns":     postHandleAvgNS,
					"post_handle_max_ns":     handlerProfile.PostHandleMax,
					"direct_hits":            handlerProfile.DirectHits,
					"fallback_hits":          handlerProfile.FallbackHits,
					"direct_ptr_hits":        handlerProfile.DirectPtrHits,
					"fallback_ptr_hits":      handlerProfile.FallbackPtrHits,
				},
				"manager_profile": map[string]any{
					"samples":             managerProfile.Samples,
					"total_avg_ns":        managerAvgTotalNS,
					"base_avg_ns":         managerAvgBaseNS,
					"base_rid_avg_ns":     managerAvgBaseRIDNS,
					"base_active_avg_ns":  managerAvgBaseActiveNS,
					"base_inner_avg_ns":   managerAvgBaseInnerNS,
					"base_cache_hits":     managerProfile.BaseCacheHits,
					"base_cache_misses":   managerProfile.BaseCacheMisses,
					"local_if_avg_ns":     managerAvgLocalIfNS,
					"prepare_add_avg_ns":  managerAvgPrepareAddNS,
					"delete_avg_ns":       managerAvgDeleteNS,
					"fib_update_avg_ns":   managerAvgFibUpdateNS,
					"skipped_local_count": managerProfile.SkippedLocal,
				},
			})
		})
		mux.HandleFunc("/admin/bench/inner_update", func(w http.ResponseWriter, r *http.Request) {
			if bpfMgr == nil {
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}
			q := r.URL.Query()
			count := 10000
			if v := q.Get("count"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					count = x
				}
			}
			startIPStr := q.Get("start")
			if startIPStr == "" {
				startIPStr = "20.0.0.0"
			}
			startIP := net.ParseIP(startIPStr).To4()
			if startIP == nil {
				http.Error(w, "invalid start ip", http.StatusBadRequest)
				return
			}
			plen := uint8(32)
			if v := q.Get("plen"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 8); err == nil {
					plen = uint8(x)
				}
			}
			ifindex := uint32(1)
			if v := q.Get("ifindex"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 32); err == nil {
					ifindex = uint32(x)
				}
			}
			gwStr := q.Get("gw")
			if gwStr == "" {
				gwStr = "10.255.0.2"
			}
			gwIP := net.ParseIP(gwStr).To4()
			if gwIP == nil {
				http.Error(w, "invalid gw ip", http.StatusBadRequest)
				return
			}
			var start4 [4]byte
			var gw4 [4]byte
			copy(start4[:], startIP)
			copy(gw4[:], gwIP)
			dur, err := bpfMgr.BenchmarkInnerMapUpdate(count, start4, plen, ifindex, gw4)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}

			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"count":   count,
				"start":   startIP.String(),
				"plen":    plen,
				"gw":      gwIP.String(),
				"ifindex": ifindex,
				"ms":      float64(dur) / float64(time.Millisecond),
			})
		})
		mux.HandleFunc("/admin/bench/manage_only", func(w http.ResponseWriter, r *http.Request) {
			if bpfMgr == nil {
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}
			q := r.URL.Query()
			cookieU64 := uint64(0)
			if v := q.Get("cookie"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 64); err == nil {
					cookieU64 = x
				}
			} else {
				if c, err := netns.GetCurrentCookie(); err == nil {
					cookieU64 = uint64(c)
				}
			}
			tableID := canonicalRouterTableID
			count := 10000
			if v := q.Get("count"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					count = x
				}
			}
			startIPStr := q.Get("start")
			if startIPStr == "" {
				startIPStr = "20.0.0.0"
			}
			startIP := net.ParseIP(startIPStr).To4()
			if startIP == nil {
				http.Error(w, "invalid start ip", http.StatusBadRequest)
				return
			}
			plen := uint8(32)
			if v := q.Get("plen"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 8); err == nil {
					plen = uint8(x)
				}
			}
			ifindex := uint32(1)
			if v := q.Get("ifindex"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 32); err == nil {
					ifindex = uint32(x)
				}
			}
			gwStr := q.Get("gw")
			if gwStr == "" {
				gwStr = "10.255.0.2"
			}
			gwIP := net.ParseIP(gwStr).To4()
			if gwIP == nil {
				http.Error(w, "invalid gw ip", http.StatusBadRequest)
				return
			}
			var start4 [4]byte
			var gw4 [4]byte
			copy(start4[:], startIP)
			copy(gw4[:], gwIP)
			dur, err := bpfMgr.BenchmarkRouteManagementOnly(netns.Cookie(cookieU64), tableID, count, start4, plen, ifindex, gw4)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}

			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"cookie":  cookieU64,
				"count":   count,
				"start":   startIP.String(),
				"plen":    plen,
				"gw":      gwIP.String(),
				"ifindex": ifindex,
				"ms":      float64(dur) / float64(time.Millisecond),
			})
		})
		mux.HandleFunc("/admin/bench/update_route_profile", func(w http.ResponseWriter, r *http.Request) {
			if bpfMgr == nil {
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}
			q := r.URL.Query()
			cookieU64 := uint64(0)
			if v := q.Get("cookie"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 64); err == nil {
					cookieU64 = x
				}
			} else {
				if c, err := netns.GetCurrentCookie(); err == nil {
					cookieU64 = uint64(c)
				}
			}
			tableID := canonicalRouterTableID
			count := 10000
			if v := q.Get("count"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					count = x
				}
			}
			startIPStr := q.Get("start")
			if startIPStr == "" {
				startIPStr = "20.0.0.0"
			}
			startIP := net.ParseIP(startIPStr).To4()
			if startIP == nil {
				http.Error(w, "invalid start ip", http.StatusBadRequest)
				return
			}
			plen := uint8(32)
			if v := q.Get("plen"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 8); err == nil {
					plen = uint8(x)
				}
			}
			ifindex := uint32(1)
			if v := q.Get("ifindex"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 32); err == nil {
					ifindex = uint32(x)
				}
			}
			gwStr := q.Get("gw")
			if gwStr == "" {
				gwStr = "10.255.0.2"
			}
			gwIP := net.ParseIP(gwStr).To4()
			if gwIP == nil {
				http.Error(w, "invalid gw ip", http.StatusBadRequest)
				return
			}

			startU := binary.BigEndian.Uint32(startIP)
			totalStart := time.Now()
			var buildNS uint64
			var managerNS uint64
			var ridActiveNS uint64
			var innerMapNS uint64
			var cookie2ridNS uint64
			var fibUpdateNS uint64

			for i := 0; i < count; i++ {
				buildStart := time.Now()
				u := startU + uint32(i)
				ipb := make([]byte, 4)
				binary.BigEndian.PutUint32(ipb, u)
				upd := route.Update{
					Op:        route.OpReplace,
					Family:    route.AF_INET,
					TableID:   tableID,
					Prefix:    net.IP(ipb),
					PrefixLen: plen,
					NextHops: []route.NextHop{{
						IP:      gwIP,
						IfIndex: ifindex,
						Weight:  1,
					}},
				}
				buildNS += uint64(time.Since(buildStart))

				st, err := bpfMgr.BenchmarkUpdateRoutePhases(netns.Cookie(cookieU64), upd)
				if err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
				managerNS += st.TotalNS
				ridActiveNS += st.RIDActiveNS
				innerMapNS += st.InnerMapNS
				cookie2ridNS += st.Cookie2RIDNS
				fibUpdateNS += st.FibUpdateNS
			}

			totalDur := time.Since(totalStart)
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"cookie":        cookieU64,
				"count":         count,
				"start":         startIP.String(),
				"plen":          plen,
				"gw":            gwIP.String(),
				"ifindex":       ifindex,
				"ms":            float64(totalDur) / float64(time.Millisecond),
				"build_ms":      float64(buildNS) / float64(time.Millisecond),
				"manager_ms":    float64(managerNS) / float64(time.Millisecond),
				"rid_active_ms": float64(ridActiveNS) / float64(time.Millisecond),
				"inner_map_ms":  float64(innerMapNS) / float64(time.Millisecond),
				"cookie2rid_ms": float64(cookie2ridNS) / float64(time.Millisecond),
				"fib_update_ms": float64(fibUpdateNS) / float64(time.Millisecond),
			})
		})
		mux.HandleFunc("/admin/router/stats", func(w http.ResponseWriter, r *http.Request) {
			if bpfMgr == nil {
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}
			q := r.URL.Query()
			cookieU64 := uint64(0)
			if v := q.Get("cookie"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 64); err == nil {
					cookieU64 = x
				}
			} else {
				if c, err := netns.GetCurrentCookie(); err == nil {
					cookieU64 = uint64(c)
				}
			}
			tableID := canonicalRouterTableID
			limit := 20
			if v := q.Get("limit"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					limit = x
				}
			}
			rid := bpfMgr.RIDFor(netns.Cookie(cookieU64), tableID)
			gws, err := bpfMgr.GatewayPacketCounts(limit)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			outGw := make([]map[string]any, 0, len(gws))
			for _, g := range gws {
				outGw = append(outGw, map[string]any{
					"gw":      bpf.IPFromUint32(g.GwIP).String(),
					"packets": g.Packets,
				})
			}

			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			routes := 0
			for _, stat := range bpfMgr.FibRouterStats() {
				if stat.Cookie == netns.Cookie(cookieU64) && stat.RID == rid {
					routes = stat.Count
					break
				}
			}
			_ = enc.Encode(map[string]any{
                               "cookie":  cookieU64,
                               "rid":     uint32(rid),
                               "routes":  routes,
                               "gw_pkts": outGw,
			})
		})
		mux.HandleFunc("/admin/bench/fill_router", func(w http.ResponseWriter, r *http.Request) {
			if bpfMgr == nil {
				w.Header().Set("Content-Type", "application/json")
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}

			q := r.URL.Query()
			tableID := canonicalRouterTableID
			count := 10000
			if v := q.Get("count"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					count = x
				}
			}
			concurrency := 32
			if v := q.Get("concurrency"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					concurrency = x
				}
			}
			maxRouters := 0
			if v := q.Get("routers"); v != "" {
				if x, err := strconv.Atoi(v); err == nil && x > 0 {
					maxRouters = x
				}
			}
			startIPStr := q.Get("start")
			if startIPStr == "" {
				startIPStr = "20.0.0.0"
			}
			startIP := net.ParseIP(startIPStr).To4()
			if startIP == nil {
				http.Error(w, "invalid start ip", http.StatusBadRequest)
				return
			}
			plen := uint8(32)
			if v := q.Get("plen"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 8); err == nil {
					plen = uint8(x)
				}
			}
			ifindex := uint32(2)
			if v := q.Get("ifindex"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 32); err == nil {
					ifindex = uint32(x)
				}
			}
			gwStr := q.Get("gw")
			if gwStr == "" {
				gwStr = "10.255.0.1"
			}
			gwIP := net.ParseIP(gwStr).To4()
			if gwIP == nil {
				http.Error(w, "invalid gw ip", http.StatusBadRequest)
				return
			}

			var cookies []netns.Cookie
			if q.Has("cookie") {
				for _, v := range q["cookie"] {
					if x, err := strconv.ParseUint(v, 10, 64); err == nil {
						cookies = append(cookies, netns.Cookie(x))
					}
				}
			} else {
				infos := registry.List()
				cookies = make([]netns.Cookie, 0, len(infos))
				for _, info := range infos {
					if info != nil {
						cookies = append(cookies, info.Cookie)
					}
				}
				if len(cookies) == 0 {
					if c, err := netns.GetCurrentCookie(); err == nil {
						cookies = append(cookies, c)
					}
				}
			}
			sort.Slice(cookies, func(i, j int) bool { return cookies[i] < cookies[j] })
			if maxRouters > 0 && maxRouters < len(cookies) {
				cookies = cookies[:maxRouters]
			}

			type rec struct {
				Cookie uint64  `json:"cookie"`
				OK     bool    `json:"ok"`
				PrepMs float64 `json:"prep_ms"`
				FillMs float64 `json:"fill_ms"`
				Error  string  `json:"error,omitempty"`
			}

			startU := binary.BigEndian.Uint32(startIP)
			info := bpf.NewFibInfo(ifindex, gwIP)

			jobs := make(chan netns.Cookie)
			results := make(chan rec, len(cookies))
			var wg sync.WaitGroup

			worker := func() {
				defer wg.Done()
				for cookie := range jobs {
					_ = bpfMgr.CreateContainerMaps(cookie, []uint32{tableID})
					tPrep0 := time.Now()
					prep, err := bpfMgr.PrepareRouteReplace(cookie, tableID, ifindex, gwIP)
					tPrep1 := time.Now()
					if err != nil {
						results <- rec{Cookie: uint64(cookie), OK: false, Error: err.Error()}
						continue
					}
					if err := bpfMgr.EnsurePreparedCookie2RID(prep); err != nil {
						results <- rec{Cookie: uint64(cookie), OK: false, PrepMs: float64(tPrep1.Sub(tPrep0)) / float64(time.Millisecond), Error: err.Error()}
						continue
					}
					inner := prep.InnerMap
					tFill0 := time.Now()
					fillErr := error(nil)
					for i := 0; i < count; i++ {
						u := startU + uint32(i)
						ipb := make([]byte, 4)
						binary.BigEndian.PutUint32(ipb, u)
						k := bpf.NewFibKey(net.IP(ipb), plen)
						if err := inner.Update(k, info, ebpf.UpdateAny); err != nil {
							fillErr = err
							break
						}
					}
					if fillErr != nil {
						results <- rec{Cookie: uint64(cookie), OK: false, PrepMs: float64(tPrep1.Sub(tPrep0)) / float64(time.Millisecond), Error: fillErr.Error()}
						continue
					}
					tFill1 := time.Now()
					results <- rec{
						Cookie: uint64(cookie),
						OK:     true,
						PrepMs: float64(tPrep1.Sub(tPrep0)) / float64(time.Millisecond),
						FillMs: float64(tFill1.Sub(tFill0)) / float64(time.Millisecond),
					}
				}
			}

			tAll0 := time.Now()
			for i := 0; i < concurrency; i++ {
				wg.Add(1)
				go worker()
			}
			for _, c := range cookies {
				jobs <- c
			}
			close(jobs)
			wg.Wait()
			close(results)
			tAll1 := time.Now()

			all := make([]rec, 0, len(cookies))
			var ok int
			prepMs := make([]float64, 0, len(cookies))
			fillMs := make([]float64, 0, len(cookies))
			errs := make([]rec, 0, 16)
			for r := range results {
				all = append(all, r)
				if r.OK {
					ok++
					if r.PrepMs > 0 {
						prepMs = append(prepMs, r.PrepMs)
					}
					if r.FillMs > 0 {
						fillMs = append(fillMs, r.FillMs)
					}
				} else if len(errs) < 16 {
					errs = append(errs, r)
				}
			}

			if q.Get("format") == "csv" {
				w.Header().Set("Content-Type", "text/csv; charset=utf-8")
				cw := csv.NewWriter(w)
				_ = cw.Write([]string{"cookie", "ok", "prep_ms", "fill_ms", "error"})
				for _, r := range all {
					okStr := "0"
					if r.OK {
						okStr = "1"
					}
					_ = cw.Write([]string{
						strconv.FormatUint(r.Cookie, 10),
						okStr,
						strconv.FormatFloat(r.PrepMs, 'f', 6, 64),
						strconv.FormatFloat(r.FillMs, 'f', 6, 64),
						r.Error,
					})
				}
				cw.Flush()
				return
			}

			percentile := func(xs []float64, p float64) float64 {
				if len(xs) == 0 {
					return 0
				}
				sort.Float64s(xs)
				if p <= 0 {
					return xs[0]
				}
				if p >= 1 {
					return xs[len(xs)-1]
				}
				pos := int(float64(len(xs)-1) * p)
				if pos < 0 {
					pos = 0
				}
				if pos >= len(xs) {
					pos = len(xs) - 1
				}
				return xs[pos]
			}

			totalOps := len(cookies)
			totalRoutes := uint64(len(cookies) * count)
			sec := tAll1.Sub(tAll0).Seconds()
			rps := 0.0
			if sec > 0 {
				rps = float64(totalRoutes) / sec
			}

			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"mode":        "fill_router",
				"routers":     len(cookies),
				"ops":         totalOps,
				"ok_ops":      ok,
				"routes":      totalRoutes,
				"rps":         rps,
				"duration_ms": float64(tAll1.Sub(tAll0)) / float64(time.Millisecond),
				"prep_ms": map[string]any{
					"p50": percentile(prepMs, 0.50),
					"p90": percentile(prepMs, 0.90),
					"p99": percentile(prepMs, 0.99),
				},
				"fill_ms": map[string]any{
					"p50": percentile(fillMs, 0.50),
					"p90": percentile(fillMs, 0.90),
					"p99": percentile(fillMs, 0.99),
				},
				"errors": errs,
			})
		})
		mux.HandleFunc("/admin/bench/reset_router", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			if bpfMgr == nil {
				_ = enc.Encode(map[string]any{"mode": "log-only"})
				return
			}

			q := r.URL.Query()
			cookieU64 := uint64(0)
			if v := q.Get("cookie"); v != "" {
				if x, err := strconv.ParseUint(v, 10, 64); err == nil {
					cookieU64 = x
				}
			} else {
				if c, err := netns.GetCurrentCookie(); err == nil {
					cookieU64 = uint64(c)
				}
			}
			cookie := netns.Cookie(cookieU64)
			tableID := canonicalRouterTableID
			recreate := true
			if v := q.Get("recreate"); v != "" {
				x, err := strconv.ParseBool(v)
				if err != nil {
					http.Error(w, "invalid recreate flag", http.StatusBadRequest)
					return
				}
				recreate = x
			}

			if err := bpfMgr.DeleteContainerMaps(cookie); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			if recreate {
				if err := bpfMgr.CreateContainerMaps(cookie, []uint32{tableID}); err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
			}

			stats := bpfMgr.FibRouterStats()
			totalRoutes := 0
			totalRouters := 0
			for _, s := range stats {
				if s.Cookie != cookie {
					continue
				}
				totalRouters++
				totalRoutes += s.Count
			}
			_ = enc.Encode(map[string]any{
				"ok":            true,
				"cookie":        cookieU64,
				"recreate":      recreate,
				"routers_after": totalRouters,
				"routes_after":  totalRoutes,
			})
		})
		mux.HandleFunc("/admin/install_window", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			if installMon == nil {
				enc := json.NewEncoder(w)
				enc.SetIndent("", "  ")
				_ = enc.Encode(map[string]any{"enabled": false})
				return
			}
			s := installMon.Snapshot()
			enc := json.NewEncoder(w)
			enc.SetIndent("", "  ")
			_ = enc.Encode(map[string]any{
				"enabled":   true,
				"count":     s.Count,
				"first_ns":  s.FirstNs,
				"last_ns":   s.LastNs,
				"window_ms": s.WindowMs,
				"idle_ms":   s.IdleMs,
				"done":      s.Done,
			})
		})
		mux.HandleFunc("/admin/install_window/reset", func(w http.ResponseWriter, r *http.Request) {
			if installMon != nil {
				installMon.Reset()
			}
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			fmt.Fprintln(w, "ok")
		})
		addr := "127.0.0.1:2621"
		slog.Info("admin server started", "addr", addr)
		_ = http.ListenAndServe(addr, mux)
	}()

	mode := "full"
	if bpfMgr == nil {
		mode = "log-only"
	}

	slog.Info("agent started",
		"mode", mode,
		"docker_watcher", "running",
		"fpm_server", config.FPMListenAddr,
	)

	// 等待退出信号
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	sig := <-sigCh
	slog.Info("received signal, shutting down", "signal", sig)

	cancel()

	// 打印最终统计
	var stats string
	if bpfMgr != nil {
		stats = bpfMgr.GetStats().String()
	} else {
		stats = "N/A (log-only mode)"
	}

	slog.Info("shutdown complete",
		"registered_containers", registry.Count(),
		"active_fpm_connections", fpmServer.ActiveConnections(),
		"bpf_stats", stats,
	)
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

const (
	bpfMapUpdateElem = 2
)

type bpfAttrMapElem struct {
	MapFd uint32
	Pad0  uint32
	Key   uint64
	Value uint64
	Flags uint64
}

func bpfMapUpdate(fd int, key unsafe.Pointer, value unsafe.Pointer, flags uint64) error {
	attr := bpfAttrMapElem{
		MapFd: uint32(fd),
		Key:   uint64(uintptr(key)),
		Value: uint64(uintptr(value)),
		Flags: flags,
	}
	_, _, errno := syscall.RawSyscall(uintptr(unix.SYS_BPF), uintptr(bpfMapUpdateElem), uintptr(unsafe.Pointer(&attr)), unsafe.Sizeof(attr))
	if errno != 0 {
		return errno
	}
	return nil
}

func hasRootPrivileges() bool {
	return syscall.Geteuid() == 0
}

// containerEventHandler handles container events.
type containerEventHandler struct {
	bpfMgr *bpf.Manager
}

func makeIfClassifier(reg *discovery.Registry) bpf.IfClassifierFunc {
	cache := make(map[netns.Cookie]map[uint32]bpf.IfClass)
	var cacheMu sync.RWMutex
	return func(cookie netns.Cookie, ifindex uint32) (bpf.IfClass, bool) {
		cacheMu.RLock()
		if m, ok := cache[cookie]; ok {
			if v, ok2 := m[ifindex]; ok2 {
				cacheMu.RUnlock()
				return v, true
			}
		}
		cacheMu.RUnlock()
		info, ok := reg.LookupByCookie(cookie)
		if !ok || info == nil || info.PID <= 0 {
			return bpf.IfClass{}, false
		}
		root := fmt.Sprintf("/proc/%d/root/sys/class/net", info.PID)
		ents, err := os.ReadDir(root)
		if err != nil {
			return bpf.IfClass{}, false
		}
		for _, e := range ents {
			name := e.Name()
			b, err := os.ReadFile(filepath.Join(root, name, "ifindex"))
			if err != nil {
				continue
			}
			idx, err := strconv.Atoi(strings.TrimSpace(string(b)))
			if err != nil {
				continue
			}
			if uint32(idx) == ifindex {
				c := bpf.IfClass{Name: name}
				if name == "lo" || strings.HasPrefix(name, "loS") {
					c.Loopback = true
				}
				if name == "dummy0" || strings.HasPrefix(name, "dummy") || strings.HasPrefix(name, "dS") {
					c.Dummy = true
				}
				cacheMu.Lock()
				m2, ok2 := cache[cookie]
				if !ok2 {
					m2 = make(map[uint32]bpf.IfClass)
					cache[cookie] = m2
				}
				m2[ifindex] = c
				cacheMu.Unlock()
				return c, true
			}
		}
		return bpf.IfClass{}, false
	}
}

func (h *containerEventHandler) OnContainerStart(info *discovery.ContainerInfo) {
	slog.Debug("container start handler",
		"name", info.Name,
		"cookie", info.Cookie,
	)

	if h.bpfMgr != nil {
		// Create the single router map eagerly when the container starts.
		if err := h.bpfMgr.CreateContainerMaps(info.Cookie, []uint32{254}); err != nil {
			slog.Error("failed to create container maps",
				"name", info.Name,
				"error", err,
			)
		} else {
			slog.Info("created BPF maps for container",
				"name", info.Name,
				"cookie", info.Cookie,
			)
		}
	}
}

func (h *containerEventHandler) OnContainerStop(info *discovery.ContainerInfo) {
	slog.Debug("container stop handler",
		"name", info.Name,
		"cookie", info.Cookie,
	)

	if h.bpfMgr != nil {
		if err := h.bpfMgr.DeleteContainerMaps(info.Cookie); err != nil {
			slog.Error("failed to delete container maps",
				"name", info.Name,
				"error", err,
			)
		} else {
			slog.Info("deleted BPF maps for container",
				"name", info.Name,
				"cookie", info.Cookie,
			)
		}
	}
}
