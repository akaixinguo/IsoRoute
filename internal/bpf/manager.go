package bpf

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math/bits"
	"net"
	"net/http"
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
	"unsafe"

	"github.com/cilium/ebpf"
	"golang.org/x/sys/unix"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/fpm"
	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

const (
	DefaultPinPath            = "/sys/fs/bpf/fpm_agent"
	MapNameCookie2RID         = "cookie2rid"
	MapNameFibDir             = "fib_dir"
	MapNameGwPkts             = "gw_pkts"
	DefaultInnerFibMaxEntries = 200000
	steadyStateDebugEvery     = 65536
	remainingTailSampleEvery  = 1024
)

const repeatLossDebugPrefix = "10.17.16.1/32"

var repeatLossDebugIPv4 = net.IPv4(10, 17, 16, 1).To4()

var repeatLossDebugConfig struct {
	once      sync.Once
	url       string
	sessionID string
	enabled   bool
}

var scalingSharedPathDebugConfig struct {
	once      sync.Once
	url       string
	sessionID string
	enabled   bool
}

var remainingScalingTailDebugConfig struct {
	once        sync.Once
	url         string
	sessionID   string
	enabled     bool
	lightweight bool
	sampleEvery uint64
}

var rawSyscallTailDebugConfig struct {
	once      sync.Once
	url       string
	sessionID string
	enabled   bool
}

func loadRepeatLossDebugConfig() {
	repeatLossDebugConfig.once.Do(func() {
		b, err := os.ReadFile(".dbg/fibypass-32x32-repeat-loss.env")
		if err != nil {
			return
		}
		repeatLossDebugConfig.url = "http://127.0.0.1:7777/event"
		repeatLossDebugConfig.sessionID = "fibypass-32x32-repeat-loss"
		for _, line := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(line, "DEBUG_SERVER_URL=") {
				repeatLossDebugConfig.url = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SERVER_URL="))
			} else if strings.HasPrefix(line, "DEBUG_SESSION_ID=") {
				repeatLossDebugConfig.sessionID = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SESSION_ID="))
			}
		}
		repeatLossDebugConfig.enabled = repeatLossDebugConfig.url != "" && repeatLossDebugConfig.sessionID != ""
	})
}

func shouldReportRepeatLoss(update route.Update) bool {
	loadRepeatLossDebugConfig()
	if !repeatLossDebugConfig.enabled || update.Family != route.AF_INET || update.PrefixLen != 32 {
		return false
	}
	ip4 := update.Prefix.To4()
	return ip4 != nil && bytes.Equal(ip4, repeatLossDebugIPv4)
}

func reportRepeatLossDebug(hypothesisID, location, msg string, data map[string]any) {
	loadRepeatLossDebugConfig()
	if !repeatLossDebugConfig.enabled {
		return
	}
	payload, err := json.Marshal(map[string]any{
		"sessionId":    repeatLossDebugConfig.sessionID,
		"runId":        "pre-fix",
		"hypothesisId": hypothesisID,
		"location":     location,
		"msg":          "[DEBUG] " + msg,
		"data":         data,
		"ts":           time.Now().UnixMilli(),
	})
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, repeatLossDebugConfig.url, bytes.NewReader(payload))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err == nil && resp != nil {
		resp.Body.Close()
	}
}

func reportFPMThroughputDebug(hypothesisID, location, msg string, data map[string]any) {
	loadRepeatLossDebugConfig()
	b, err := os.ReadFile(".dbg/fpm-throughput-low.env")
	if err != nil {
		return
	}
	url := "http://127.0.0.1:7777/event"
	sessionID := "fpm-throughput-low"
	for _, line := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(line, "DEBUG_SERVER_URL=") {
			url = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SERVER_URL="))
		} else if strings.HasPrefix(line, "DEBUG_SESSION_ID=") {
			sessionID = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SESSION_ID="))
		}
	}
	payload, err := json.Marshal(map[string]any{
		"sessionId":    sessionID,
		"runId":        "pre-fix",
		"hypothesisId": hypothesisID,
		"location":     location,
		"msg":          msg,
		"data":         data,
		"ts":           time.Now().UnixMilli(),
	})
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err == nil && resp != nil {
		resp.Body.Close()
	}
}

func loadScalingSharedPathDebugConfig() {
	scalingSharedPathDebugConfig.once.Do(func() {
		b, err := os.ReadFile(".dbg/scaling-shared-paths.env")
		if err != nil {
			return
		}
		scalingSharedPathDebugConfig.url = "http://127.0.0.1:7777/event"
		scalingSharedPathDebugConfig.sessionID = "scaling-shared-paths"
		for _, line := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(line, "DEBUG_SERVER_URL=") {
				scalingSharedPathDebugConfig.url = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SERVER_URL="))
			} else if strings.HasPrefix(line, "DEBUG_SESSION_ID=") {
				scalingSharedPathDebugConfig.sessionID = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SESSION_ID="))
			}
		}
		scalingSharedPathDebugConfig.enabled = scalingSharedPathDebugConfig.url != "" && scalingSharedPathDebugConfig.sessionID != ""
	})
}

func reportScalingSharedPathDebug(hypothesisID, location, msg string, data map[string]any) {
	loadScalingSharedPathDebugConfig()
	if !scalingSharedPathDebugConfig.enabled {
		return
	}
	payload, err := json.Marshal(map[string]any{
		"sessionId":    scalingSharedPathDebugConfig.sessionID,
		"runId":        "pre-fix",
		"hypothesisId": hypothesisID,
		"location":     location,
		"msg":          "[DEBUG] " + msg,
		"data":         data,
		"ts":           time.Now().UnixMilli(),
	})
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, scalingSharedPathDebugConfig.url, bytes.NewReader(payload))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err == nil && resp != nil {
		resp.Body.Close()
	}
}

func scalingSharedPathDebugEnabled() bool {
	loadScalingSharedPathDebugConfig()
	return scalingSharedPathDebugConfig.enabled
}

func loadRemainingScalingTailDebugConfig() {
	remainingScalingTailDebugConfig.once.Do(func() {
		b, err := os.ReadFile(".dbg/remaining-scaling-tail.env")
		if err != nil {
			return
		}
		remainingScalingTailDebugConfig.url = "http://127.0.0.1:7777/event"
		remainingScalingTailDebugConfig.sessionID = "remaining-scaling-tail"
		remainingScalingTailDebugConfig.sampleEvery = remainingTailSampleEvery
		for _, line := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(line, "DEBUG_SERVER_URL=") {
				remainingScalingTailDebugConfig.url = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SERVER_URL="))
			} else if strings.HasPrefix(line, "DEBUG_SESSION_ID=") {
				remainingScalingTailDebugConfig.sessionID = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SESSION_ID="))
			} else if strings.HasPrefix(line, "LIGHTWEIGHT_TIMING=") {
				value := strings.TrimSpace(strings.TrimPrefix(line, "LIGHTWEIGHT_TIMING="))
				remainingScalingTailDebugConfig.lightweight = shouldParseBoolEnv(value)
			} else if strings.HasPrefix(line, "TIMING_SAMPLE_EVERY=") {
				value := strings.TrimSpace(strings.TrimPrefix(line, "TIMING_SAMPLE_EVERY="))
				if n, parseErr := strconv.ParseUint(value, 10, 64); parseErr == nil && n > 0 {
					remainingScalingTailDebugConfig.sampleEvery = n
				}
			}
		}
		remainingScalingTailDebugConfig.enabled = remainingScalingTailDebugConfig.url != "" && remainingScalingTailDebugConfig.sessionID != ""
	})
}

func loadRawSyscallTailDebugConfig() {
	rawSyscallTailDebugConfig.once.Do(func() {
		b, err := os.ReadFile(".dbg/raw-syscall-tail.env")
		if err != nil {
			return
		}
		rawSyscallTailDebugConfig.url = "http://127.0.0.1:7777/event"
		rawSyscallTailDebugConfig.sessionID = "raw-syscall-tail"
		for _, line := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(line, "DEBUG_SERVER_URL=") {
				rawSyscallTailDebugConfig.url = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SERVER_URL="))
			} else if strings.HasPrefix(line, "DEBUG_SESSION_ID=") {
				rawSyscallTailDebugConfig.sessionID = strings.TrimSpace(strings.TrimPrefix(line, "DEBUG_SESSION_ID="))
			}
		}
		rawSyscallTailDebugConfig.enabled = rawSyscallTailDebugConfig.url != "" && rawSyscallTailDebugConfig.sessionID != ""
	})
}

func reportRawSyscallTailDebug(hypothesisID, location, msg string, data map[string]any) {
	loadRawSyscallTailDebugConfig()
	if !rawSyscallTailDebugConfig.enabled {
		return
	}
	payload, err := json.Marshal(map[string]any{
		"sessionId":    rawSyscallTailDebugConfig.sessionID,
		"runId":        "pre-fix",
		"hypothesisId": hypothesisID,
		"location":     location,
		"msg":          msg,
		"data":         data,
		"ts":           time.Now().UnixMilli(),
	})
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, rawSyscallTailDebugConfig.url, bytes.NewReader(payload))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err == nil && resp != nil {
		resp.Body.Close()
	}
}

func reportRemainingScalingTailDebug(hypothesisID, location, msg string, data map[string]any) {
	loadRemainingScalingTailDebugConfig()
	if !remainingScalingTailDebugConfig.enabled {
		return
	}
	payload, err := json.Marshal(map[string]any{
		"sessionId":    remainingScalingTailDebugConfig.sessionID,
		"runId":        "pre-fix",
		"hypothesisId": hypothesisID,
		"location":     location,
		"msg":          msg,
		"data":         data,
		"ts":           time.Now().UnixMilli(),
	})
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, remainingScalingTailDebugConfig.url, bytes.NewReader(payload))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err == nil && resp != nil {
		resp.Body.Close()
	}
}

func remainingScalingTailDebugEnabled() bool {
	loadRemainingScalingTailDebugConfig()
	return remainingScalingTailDebugConfig.enabled
}

func remainingScalingTailLightweightEnabled() bool {
	loadRemainingScalingTailDebugConfig()
	return remainingScalingTailDebugConfig.enabled && remainingScalingTailDebugConfig.lightweight
}

func remainingScalingTailTimingSampleEvery() uint64 {
	loadRemainingScalingTailDebugConfig()
	if !remainingScalingTailDebugConfig.enabled {
		return 0
	}
	if !remainingScalingTailDebugConfig.lightweight {
		return 1
	}
	if remainingScalingTailDebugConfig.sampleEvery == 0 {
		return remainingTailSampleEvery
	}
	return remainingScalingTailDebugConfig.sampleEvery
}

func rawSyscallTailDebugEnabled() bool {
	loadRawSyscallTailDebugConfig()
	return rawSyscallTailDebugConfig.enabled
}

func shouldParseBoolEnv(value string) bool {
	return value == "1" || strings.EqualFold(value, "true") || strings.EqualFold(value, "yes")
}

func subUint64OrZero(total, part uint64) uint64 {
	if total > part {
		return total - part
	}
	return 0
}

type IfClass struct {
	Name     string
	Loopback bool
	Dummy    bool
}

type IfClassifierFunc func(cookie netns.Cookie, ifindex uint32) (IfClass, bool)

type preparedBaseState struct {
	mu         sync.RWMutex
	generation atomic.Uint64
}

const (
	shardPrepPathLast uint8 = iota + 1
	shardPrepPathMap
	shardPrepPathMiss
)

// Manager manages eBPF maps for FIB routing.
type Manager struct {
	mu          sync.RWMutex
	ckMu        sync.RWMutex
	prepMu      sync.RWMutex
	pinPath     string
	logger      *slog.Logger
	fibPrealloc bool
	rawFibFast  bool
	benchMode   bool // Skip all timing overhead for benchmark

	ridAlloc *RIDAllocator

	cookie2rid *ebpf.Map
	fibDir     *ebpf.Map
	gwPkts     *ebpf.Map

	innerMaps            map[RID]*ebpf.Map
	innerMapSpec         *ebpf.MapSpec
	preparedBase         map[preparedBaseKey]preparedRouteBase
	preparedAdd          map[preparedRouteKey]*PreparedRouteUpdate
	preparedState        map[preparedBaseKey]*preparedBaseState
	profiles             sync.Map
	firstRouteBreakdowns sync.Map
	activeProf           atomic.Uint64

	benchFastPathHits uint64
	benchSlowPathHits uint64
	debugENOSPC       uint64
	debugLastENOSPC   atomic.Int64

	// Track interface-local cache entries per cookie for cleanup.
	cookieIfKeys      map[netns.Cookie]map[IfKey]struct{}
	cookie2ridCache   map[netns.Cookie]uint32
	localIfCache      map[IfKey]bool
	allowLinkScope    bool
	allowLocalDummy   bool
	disableCookie2RID bool
	classifier        IfClassifierFunc
	installMon        *InstallWindowMonitor
}

// ManagerConfig holds configuration for the BPF Manager.
type ManagerConfig struct {
	PinPath           string
	Logger            *slog.Logger
	Classifier        IfClassifierFunc
	InstallMon        *InstallWindowMonitor
	FibPrealloc       bool
	InnerFibEntries   int
	RawFibFastPath    bool
	AllowLinkScope    bool
	AllowLocalDummy   bool
	DisableCookie2RID bool
	BenchMode         bool // Skip all timing overhead for benchmark
}

type preparedBaseKey struct {
	Cookie netns.Cookie
}

type preparedRouteBase struct {
	RID        RID
	InnerMap   *ebpf.Map
	Generation uint64
}

type preparedRouteKey struct {
	Base          preparedBaseKey
	EgressIfIndex uint32
	GwIP          uint32
}

type firstRouteBreakdownKey struct {
	Cookie  netns.Cookie
	TableID uint32
}

func (m *Manager) FirstRouteBreakdown(cookie netns.Cookie, tableID uint32) (fpm.FirstRouteBreakdown, bool) {
	value, ok := m.firstRouteBreakdowns.Load(firstRouteBreakdownKey{Cookie: cookie, TableID: tableID})
	if !ok {
		return fpm.FirstRouteBreakdown{}, false
	}
	breakdown, ok := value.(fpm.FirstRouteBreakdown)
	if !ok {
		return fpm.FirstRouteBreakdown{}, false
	}
	return breakdown, true
}

const canonicalRouterTableID = uint32(254)

const (
	bpfMapUpdateElem = 2
	bpfMapDeleteElem = 3
)

type bpfAttrMapElem struct {
	MapFd uint32
	Pad0  uint32
	Key   uint64
	Value uint64
	Flags uint64
}

func canonicalTableID(_ uint32) uint32 {
	return canonicalRouterTableID
}

func makePreparedBaseKey(cookie netns.Cookie) preparedBaseKey {
	return preparedBaseKey{Cookie: cookie}
}

type ShardedRouteProfile struct {
	Samples         uint64
	TotalNS         uint64
	BaseNS          uint64
	BaseRIDNS       uint64
	BaseActiveNS    uint64
	BaseInnerNS     uint64
	BaseCacheHits   uint64
	BaseCacheMisses uint64
	LocalIfNS       uint64
	PrepareAddNS    uint64
	DeleteNS        uint64
	FibUpdateNS     uint64
	SkippedLocal    uint64
}

type shardedRouteProfileCounter struct {
	Samples         atomic.Uint64
	TotalNS         atomic.Uint64
	BaseNS          atomic.Uint64
	BaseRIDNS       atomic.Uint64
	BaseActiveNS    atomic.Uint64
	BaseInnerNS     atomic.Uint64
	BaseCacheHits   atomic.Uint64
	BaseCacheMisses atomic.Uint64
	LocalIfNS       atomic.Uint64
	PrepareAddNS    atomic.Uint64
	DeleteNS        atomic.Uint64
	FibUpdateNS     atomic.Uint64
	SkippedLocal    atomic.Uint64
}

func (p *shardedRouteProfileCounter) record(totalNS, baseNS, baseRIDNS, baseActiveNS, baseInnerNS, localIfNS, prepareAddNS, deleteNS, fibUpdateNS uint64, baseCacheHit bool, skippedLocal bool) {
	p.Samples.Add(1)
	p.TotalNS.Add(totalNS)
	p.BaseNS.Add(baseNS)
	p.BaseRIDNS.Add(baseRIDNS)
	p.BaseActiveNS.Add(baseActiveNS)
	p.BaseInnerNS.Add(baseInnerNS)
	if baseCacheHit {
		p.BaseCacheHits.Add(1)
	} else {
		p.BaseCacheMisses.Add(1)
	}
	p.LocalIfNS.Add(localIfNS)
	p.PrepareAddNS.Add(prepareAddNS)
	p.DeleteNS.Add(deleteNS)
	p.FibUpdateNS.Add(fibUpdateNS)
	if skippedLocal {
		p.SkippedLocal.Add(1)
	}
}

func (p *shardedRouteProfileCounter) snapshot() ShardedRouteProfile {
	return ShardedRouteProfile{
		Samples:         p.Samples.Load(),
		TotalNS:         p.TotalNS.Load(),
		BaseNS:          p.BaseNS.Load(),
		BaseRIDNS:       p.BaseRIDNS.Load(),
		BaseActiveNS:    p.BaseActiveNS.Load(),
		BaseInnerNS:     p.BaseInnerNS.Load(),
		BaseCacheHits:   p.BaseCacheHits.Load(),
		BaseCacheMisses: p.BaseCacheMisses.Load(),
		LocalIfNS:       p.LocalIfNS.Load(),
		PrepareAddNS:    p.PrepareAddNS.Load(),
		DeleteNS:        p.DeleteNS.Load(),
		FibUpdateNS:     p.FibUpdateNS.Load(),
		SkippedLocal:    p.SkippedLocal.Load(),
	}
}

// NewManager creates a new BPF Manager.
func NewManager(config ManagerConfig) (*Manager, error) {
	pinPath := config.PinPath
	if pinPath == "" {
		pinPath = DefaultPinPath
	}

	logger := config.Logger
	if logger == nil {
		logger = slog.Default()
	}

	m := &Manager{
		pinPath:           pinPath,
		logger:            logger,
		fibPrealloc:       config.FibPrealloc,
		rawFibFast:        config.RawFibFastPath,
		benchMode:         config.BenchMode,
		ridAlloc:          NewRIDAllocator(),
		innerMaps:         make(map[RID]*ebpf.Map),
		preparedBase:      make(map[preparedBaseKey]preparedRouteBase),
		preparedAdd:       make(map[preparedRouteKey]*PreparedRouteUpdate),
		preparedState:     make(map[preparedBaseKey]*preparedBaseState),
		cookieIfKeys:      make(map[netns.Cookie]map[IfKey]struct{}),
		cookie2ridCache:   make(map[netns.Cookie]uint32),
		localIfCache:      make(map[IfKey]bool),
		allowLinkScope:    config.AllowLinkScope,
		allowLocalDummy:   config.AllowLocalDummy,
		disableCookie2RID: config.DisableCookie2RID,
		classifier:        config.Classifier,
		installMon:        config.InstallMon,
	}

	if err := m.loadMaps(); err != nil {
		return nil, err
	}

	// 验证已固定（pinned）map 的 Key/Value 尺寸与期望一致
	if err := m.validatePinnedMaps(); err != nil {
		return nil, err
	}

	// Inner map spec (must match inner_fib_map in eBPF)
	flags := uint32(1)
	if config.FibPrealloc {
		flags = 0
	}
	innerFibEntries := config.InnerFibEntries
	if innerFibEntries <= 0 {
		innerFibEntries = DefaultInnerFibMaxEntries
	}
	m.innerMapSpec = &ebpf.MapSpec{
		Type:       ebpf.LPMTrie,
		KeySize:    FibKeySize,
		ValueSize:  FibInfoSize,
		MaxEntries: uint32(innerFibEntries),
		Flags:      flags,
	}

	logger.Info("BPF manager initialized", "pin_path", pinPath, "fib_prealloc", config.FibPrealloc, "raw_fib_fastpath", config.RawFibFastPath, "disable_cookie2rid", config.DisableCookie2RID, "inner_fib_max_entries", innerFibEntries)
	return m, nil
}

func rawBPFMapElem(cmd uintptr, fd int, key unsafe.Pointer, value unsafe.Pointer, flags uint64) error {
	attr := bpfAttrMapElem{
		MapFd: uint32(fd),
		Key:   uint64(uintptr(key)),
		Value: uint64(uintptr(value)),
		Flags: flags,
	}
	_, _, errno := syscall.RawSyscall(uintptr(unix.SYS_BPF), cmd, uintptr(unsafe.Pointer(&attr)), unsafe.Sizeof(attr))
	runtime.KeepAlive(key)
	runtime.KeepAlive(value)
	if errno != 0 {
		return errno
	}
	return nil
}

func rawBPFMapUpdate(fd int, key *FibKey, value *FibInfo, flags uint64) error {
	return rawBPFMapElem(bpfMapUpdateElem, fd, unsafe.Pointer(key), unsafe.Pointer(value), flags)
}

type rawBPFMapElemTrace struct {
	beforeNS uint64
	insideNS uint64
	afterNS  uint64
}

func rawBPFMapElemProfiled(cmd uintptr, fd int, key unsafe.Pointer, value unsafe.Pointer, flags uint64) (rawBPFMapElemTrace, error) {
	trace := rawBPFMapElemTrace{}
	start := time.Now()
	attr := bpfAttrMapElem{
		MapFd: uint32(fd),
		Key:   uint64(uintptr(key)),
		Value: uint64(uintptr(value)),
		Flags: flags,
	}
	sysStart := time.Now()
	trace.beforeNS = uint64(sysStart.Sub(start))
	_, _, errno := syscall.RawSyscall(uintptr(unix.SYS_BPF), cmd, uintptr(unsafe.Pointer(&attr)), unsafe.Sizeof(attr))
	trace.insideNS = uint64(time.Since(sysStart))
	afterStart := time.Now()
	runtime.KeepAlive(key)
	runtime.KeepAlive(value)
	trace.afterNS = uint64(time.Since(afterStart))
	if errno != 0 {
		return trace, errno
	}
	return trace, nil
}

func rawBPFMapUpdateProfiled(fd int, key *FibKey, value *FibInfo, flags uint64) (rawBPFMapElemTrace, error) {
	return rawBPFMapElemProfiled(bpfMapUpdateElem, fd, unsafe.Pointer(key), unsafe.Pointer(value), flags)
}

func rawBPFMapDelete(fd int, key *FibKey) error {
	return rawBPFMapElem(bpfMapDeleteElem, fd, unsafe.Pointer(key), nil, 0)
}

type innerFibUpdateTrace struct {
	totalNS      uint64
	rawNS        uint64
	rawBeforeNS  uint64
	rawInsideNS  uint64
	rawAfterNS   uint64
	fallbackNS   uint64
	rawAttempted bool
	rawSucceeded bool
	fallbackUsed bool
}

type steadyAddDebugTrace struct {
	timed             bool
	baseCacheHit      bool
	baseNS            uint64
	baseResidualNS    uint64
	localIfNS         uint64
	prepareAddNS      uint64
	prepareResidualNS uint64
	fibUpdateNS       uint64
	fibResidualNS     uint64
	installMonNS      uint64
	routeAddNS        uint64
	routeResidualNS   uint64
	innerTrace        innerFibUpdateTrace
}

func (m *Manager) updateInnerFib(innerMap *ebpf.Map, key *FibKey, info *FibInfo) error {
	if m.rawFibFast {
		if err := rawBPFMapUpdate(innerMap.FD(), key, info, uint64(ebpf.UpdateAny)); err == nil {
			return nil
		} else if !m.benchMode && m.logger != nil && m.logger.Enabled(context.Background(), slog.LevelDebug) {
			m.logger.Debug("raw fib update fallback", "error", err)
		}
	}
	err := innerMap.Update(key, info, ebpf.UpdateAny)
	m.reportInnerFibUpdateError(err, innerMap, key, info)
	return err
}

func (m *Manager) reportInnerFibUpdateError(err error, innerMap *ebpf.Map, key *FibKey, info *FibInfo) {
	if err == nil || !strings.Contains(err.Error(), "no space left on device") {
		return
	}
	count := atomic.AddUint64(&m.debugENOSPC, 1)
	now := time.Now().UnixMilli()
	last := m.debugLastENOSPC.Load()
	if count == 1 || now-last >= 1000 {
		m.debugLastENOSPC.Store(now)
		// #region debug-point C:manager-enospc
		reportFPMThroughputDebug("C", "internal/bpf/manager.go:updateInnerFib", "[DEBUG] inner fib update hit ENOSPC", map[string]any{
			"count":      count,
			"map_fd":     innerMap.FD(),
			"prefix_len": key.PrefixLen,
			"ifindex":    info.IfIndex,
		})
		// #endregion
	}
}

func (m *Manager) updateInnerFibProfiled(innerMap *ebpf.Map, key *FibKey, info *FibInfo) (innerFibUpdateTrace, error) {
	totalStart := time.Now()
	trace := innerFibUpdateTrace{}
	if m.rawFibFast {
		trace.rawAttempted = true
		rawStart := time.Now()
		rawTrace, err := rawBPFMapUpdateProfiled(innerMap.FD(), key, info, uint64(ebpf.UpdateAny))
		trace.rawBeforeNS = rawTrace.beforeNS
		trace.rawInsideNS = rawTrace.insideNS
		trace.rawAfterNS = rawTrace.afterNS
		if err == nil {
			trace.rawSucceeded = true
			trace.rawNS = uint64(time.Since(rawStart))
			trace.totalNS = uint64(time.Since(totalStart))
			return trace, nil
		} else {
			trace.rawNS = uint64(time.Since(rawStart))
			if !m.benchMode && m.logger != nil && m.logger.Enabled(context.Background(), slog.LevelDebug) {
				m.logger.Debug("raw fib update fallback", "error", err)
			}
		}
	}
	trace.fallbackUsed = true
	fallbackStart := time.Now()
	err := innerMap.Update(key, info, ebpf.UpdateAny)
	trace.fallbackNS = uint64(time.Since(fallbackStart))
	trace.totalNS = uint64(time.Since(totalStart))
	m.reportInnerFibUpdateError(err, innerMap, key, info)
	return trace, err
}

func (m *Manager) deleteInnerFib(innerMap *ebpf.Map, key *FibKey) error {
	if m.rawFibFast {
		if err := rawBPFMapDelete(innerMap.FD(), key); err == nil {
			return nil
		} else if !m.benchMode && m.logger != nil && m.logger.Enabled(context.Background(), slog.LevelDebug) {
			m.logger.Debug("raw fib delete fallback", "error", err)
		}
	}
	return innerMap.Delete(key)
}

func (m *Manager) loadMaps() error {
	var err error

	m.cookie2rid, err = ebpf.LoadPinnedMap(filepath.Join(m.pinPath, MapNameCookie2RID), nil)
	if err != nil {
		return fmt.Errorf("load cookie2rid: %w", err)
	}

	m.fibDir, err = ebpf.LoadPinnedMap(filepath.Join(m.pinPath, MapNameFibDir), nil)
	if err != nil {
		m.cookie2rid.Close()
		return fmt.Errorf("load fib_dir: %w", err)
	}

	m.gwPkts, err = ebpf.LoadPinnedMap(filepath.Join(m.pinPath, MapNameGwPkts), nil)
	if err != nil {
		m.cookie2rid.Close()
		m.fibDir.Close()
		return fmt.Errorf("load gw_pkts: %w", err)
	}

	m.logger.Debug("pinned maps loaded",
		"cookie2rid", filepath.Join(m.pinPath, MapNameCookie2RID),
		"fib_dir", filepath.Join(m.pinPath, MapNameFibDir),
		"gw_pkts", filepath.Join(m.pinPath, MapNameGwPkts),
	)

	return nil
}

// validatePinnedMaps checks that pinned maps match expected key/value sizes.
func (m *Manager) validatePinnedMaps() error {
	cookie2ridInfo, err := m.cookie2rid.Info()
	if err != nil {
		return fmt.Errorf("get cookie2rid info: %w", err)
	}
	if cookie2ridInfo.KeySize != CookieKeySize || cookie2ridInfo.ValueSize != 4 {
		return fmt.Errorf("cookie2rid map spec mismatch: got key=%d val=%d, expect key=%d val=%d. Please re-run scripts/setup-bpf.sh to rebuild and pin maps",
			cookie2ridInfo.KeySize, cookie2ridInfo.ValueSize, CookieKeySize, 4)
	}

	fibDirInfo, err := m.fibDir.Info()
	if err != nil {
		return fmt.Errorf("get fib_dir info: %w", err)
	}
	if fibDirInfo.KeySize != FibDirKeySize || fibDirInfo.ValueSize != 4 {
		return fmt.Errorf("fib_dir map spec mismatch: got key=%d val=%d, expect key=%d val=%d. Please re-run scripts/setup-bpf.sh to rebuild and pin maps",
			fibDirInfo.KeySize, fibDirInfo.ValueSize, FibDirKeySize, 4)
	}

	gwPktsInfo, err := m.gwPkts.Info()
	if err != nil {
		return fmt.Errorf("get gw_pkts info: %w", err)
	}
	if gwPktsInfo.KeySize != 4 || gwPktsInfo.ValueSize != 8 {
		return fmt.Errorf("gw_pkts map spec mismatch: got key=%d val=%d, expect key=%d val=%d. Please re-run scripts/setup-bpf.sh to rebuild and pin maps",
			gwPktsInfo.KeySize, gwPktsInfo.ValueSize, 4, 8)
	}

	innerTmpl, err := ebpf.LoadPinnedMap(filepath.Join(m.pinPath, "inner_fib_map"), nil)
	if err != nil {
		return fmt.Errorf("load inner_fib_map: %w", err)
	}
	innerInfo, err := innerTmpl.Info()
	innerTmpl.Close()
	if err != nil {
		return fmt.Errorf("get inner_fib_map info: %w", err)
	}
	wantNoPrealloc := !m.fibPrealloc
	gotNoPrealloc := (innerInfo.Flags & 1) != 0
	if gotNoPrealloc != wantNoPrealloc {
		return fmt.Errorf("inner_fib_map map_flags mismatch: got_no_prealloc=%t want_no_prealloc=%t. Please re-run scripts/setup-bpf.sh to rebuild and pin maps for the selected fib_prealloc mode",
			gotNoPrealloc, wantNoPrealloc)
	}

	m.logger.Debug("pinned map specs validated",
		"cookie2rid_key", cookie2ridInfo.KeySize, "cookie2rid_val", cookie2ridInfo.ValueSize,
		"fib_dir_key", fibDirInfo.KeySize, "fib_dir_val", fibDirInfo.ValueSize,
		"gw_pkts_key", gwPktsInfo.KeySize, "gw_pkts_val", gwPktsInfo.ValueSize,
	)
	return nil
}

// Close releases all resources.
func (m *Manager) Close() error {
	m.mu.Lock()
	defer m.mu.Unlock()

	for _, innerMap := range m.innerMaps {
		if innerMap != nil {
			innerMap.Close()
		}
	}
	m.innerMaps = nil

	if m.cookie2rid != nil {
		m.cookie2rid.Close()
	}
	if m.fibDir != nil {
		m.fibDir.Close()
	}
	if m.gwPkts != nil {
		m.gwPkts.Close()
	}

	return nil
}

func (m *Manager) invalidatePreparedBase(cookie netns.Cookie, tableID uint32) {
	m.prepMu.Lock()
	baseKey := makePreparedBaseKey(cookie)
	state := m.preparedState[baseKey]
	if state == nil {
		state = &preparedBaseState{}
		m.preparedState[baseKey] = state
	}
	state.generation.Add(1)
	delete(m.preparedBase, baseKey)
	for key := range m.preparedAdd {
		if key.Base == baseKey {
			delete(m.preparedAdd, key)
		}
	}
	m.prepMu.Unlock()
}

func (m *Manager) invalidatePreparedBaseByCookie(cookie netns.Cookie) {
	m.prepMu.Lock()
	for key, state := range m.preparedState {
		if key.Cookie == cookie && state != nil {
			state.generation.Add(1)
		}
	}
	for key := range m.preparedBase {
		if key.Cookie == cookie {
			delete(m.preparedBase, key)
		}
	}
	for key := range m.preparedAdd {
		if key.Base.Cookie == cookie {
			delete(m.preparedAdd, key)
		}
	}
	m.prepMu.Unlock()
}

func (m *Manager) classifyLocalInterface(cookie netns.Cookie, ifindex uint32) bool {
	isLocal := false
	if m.classifier != nil {
		ifc, found := m.classifier(cookie, ifindex)
		if found && (ifc.Loopback || ifc.Dummy) {
			isLocal = true
		}
	} else if ifindex == 1 {
		isLocal = true
	}
	return isLocal
}

func (m *Manager) isLocalInterface(cookie netns.Cookie, ifindex uint32) bool {
	ifkey := NewIfKey(uint64(cookie), ifindex)
	m.ckMu.RLock()
	isLocal, ok := m.localIfCache[ifkey]
	m.ckMu.RUnlock()
	if ok {
		return isLocal
	}

	isLocal = m.classifyLocalInterface(cookie, ifindex)

	m.ckMu.Lock()
	m.localIfCache[ifkey] = isLocal
	m.ckMu.Unlock()
	return isLocal
}

func (m *Manager) getPreparedRouteBase(cookie netns.Cookie, tableID uint32) (preparedRouteBase, error) {
	base, _, _, _, err := m.getPreparedRouteBaseProfiled(cookie, tableID)
	return base, err
}

func (m *Manager) getPreparedRouteBaseProfiled(cookie netns.Cookie, tableID uint32) (preparedRouteBase, uint64, uint64, uint64, error) {
	key := makePreparedBaseKey(cookie)
	ridStart := time.Now()

	m.prepMu.RLock()
	if base, ok := m.preparedBase[key]; ok && base.InnerMap != nil {
		m.prepMu.RUnlock()
		if err := m.ensureCookie2RIDTarget(cookie, uint32(base.RID)); err != nil {
			return preparedRouteBase{}, 0, 0, 0, err
		}
		return base, 0, 0, 0, nil
	}
	m.prepMu.RUnlock()

	rid := m.ridAlloc.GetOrAllocate(cookie, canonicalTableID(tableID))
	ridNS := uint64(time.Since(ridStart))

	activeNS := uint64(0)

	innerStart := time.Now()
	m.mu.RLock()
	innerMap := m.innerMaps[rid]
	spec := m.innerMapSpec
	m.mu.RUnlock()

	if innerMap == nil {
		newMap, err := ebpf.NewMap(spec)
		if err != nil {
			return preparedRouteBase{}, ridNS, activeNS, uint64(time.Since(innerStart)), fmt.Errorf("create inner map: %w", err)
		}

		m.mu.Lock()
		innerMap = m.innerMaps[rid]
		if innerMap == nil {
			fk := FibDirKey{RID: uint32(rid)}
			if err := m.fibDir.Update(fk, uint32(newMap.FD()), ebpf.UpdateAny); err != nil {
				m.mu.Unlock()
				newMap.Close()
				return preparedRouteBase{}, ridNS, activeNS, uint64(time.Since(innerStart)), fmt.Errorf("update fib_dir: %w", err)
			}
			m.innerMaps[rid] = newMap
			innerMap = newMap
			m.mu.Unlock()

			m.logger.Debug("created inner map on demand",
				"cookie", cookie,
				"table_id", tableID,
				"rid", rid,
			)
		} else {
			m.mu.Unlock()
			newMap.Close()
		}
	}
	innerNS := uint64(time.Since(innerStart))

	base := preparedRouteBase{
		RID:      rid,
		InnerMap: innerMap,
	}
	if err := m.ensureCookie2RIDTarget(cookie, uint32(rid)); err != nil {
		return preparedRouteBase{}, ridNS, activeNS, innerNS, err
	}

	m.prepMu.Lock()
	state := m.preparedState[key]
	if state == nil {
		state = &preparedBaseState{}
		m.preparedState[key] = state
	}
	base.Generation = state.generation.Load()
	if existing, ok := m.preparedBase[key]; ok && existing.InnerMap != nil {
		m.prepMu.Unlock()
		return existing, ridNS, activeNS, innerNS, nil
	}
	m.preparedBase[key] = base
	m.prepMu.Unlock()
	return base, ridNS, activeNS, innerNS, nil
}

func (m *Manager) getPreparedAddRoute(cookie netns.Cookie, tableID uint32, ifindex uint32, gwIP net.IP) (*PreparedRouteUpdate, error) {
	base, err := m.getPreparedRouteBase(cookie, tableID)
	if err != nil {
		return nil, err
	}

	gwU32 := uint32(0)
	if ipv4 := gwIP.To4(); ipv4 != nil {
		gwU32 = binary.BigEndian.Uint32(ipv4)
	}
	key := preparedRouteKey{
		Base:          makePreparedBaseKey(cookie),
		EgressIfIndex: ifindex,
		GwIP:          gwU32,
	}

	m.prepMu.RLock()
	if prep, ok := m.preparedAdd[key]; ok && prep != nil && prep.InnerMap == base.InnerMap && prep.TargetRID == uint32(base.RID) {
		m.prepMu.RUnlock()
		return prep, nil
	}
	m.prepMu.RUnlock()

	prep := &PreparedRouteUpdate{
		Cookie:          cookie,
		TableID:         tableID,
		RID:             base.RID,
		InnerMap:        base.InnerMap,
		TargetRID:       uint32(base.RID),
		Info:            NewFibInfo(ifindex, gwIP),
		Cookie2RIDReady: true,
	}

	m.prepMu.Lock()
	if existing, ok := m.preparedAdd[key]; ok && existing != nil && existing.InnerMap == base.InnerMap && existing.TargetRID == uint32(base.RID) {
		m.prepMu.Unlock()
		return existing, nil
	}
	m.preparedAdd[key] = prep
	m.prepMu.Unlock()
	return prep, nil
}

// CreateContainerMaps creates inner FIB maps for a container.
func (m *Manager) CreateContainerMaps(cookie netns.Cookie, tableIDs []uint32) error {
	tableID := canonicalRouterTableID
	if len(tableIDs) > 0 {
		tableID = canonicalTableID(tableIDs[0])
	}

	key := makePreparedBaseKey(cookie)
	state := m.getPreparedBaseState(key)
	state.mu.Lock()
	defer state.mu.Unlock()

	rid := m.ridAlloc.GetOrAllocate(cookie, canonicalTableID(tableID))
	if err := m.ensureCookie2RIDTarget(cookie, uint32(rid)); err != nil {
		return err
	}
	m.mu.RLock()
	existing := m.innerMaps[rid]
	spec := m.innerMapSpec
	m.mu.RUnlock()

	var created *ebpf.Map
	if existing == nil {
		innerMap, err := ebpf.NewMap(spec)
		if err != nil {
			return fmt.Errorf("create inner map for rid %d: %w", rid, err)
		}
		created = innerMap
	}

	m.mu.Lock()
	if m.innerMaps[rid] == nil && created != nil {
		fk := FibDirKey{RID: uint32(rid)}
		if err := m.fibDir.Update(fk, uint32(created.FD()), ebpf.UpdateAny); err != nil {
			m.mu.Unlock()
			created.Close()
			return fmt.Errorf("update fib_dir for rid %d: %w", rid, err)
		}
		m.innerMaps[rid] = created
		created = nil
	}
	m.mu.Unlock()
	if created != nil {
		created.Close()
	}

	m.logger.Debug("created inner map",
		"cookie", cookie,
		"table_id", tableID,
		"rid", rid,
	)
	m.invalidatePreparedBase(cookie, tableID)

	return nil
}

// DeleteContainerMaps deletes all FIB maps for a container.
func (m *Manager) DeleteContainerMaps(cookie netns.Cookie) error {
	m.ckMu.Lock()
	ifkeys, ok := m.cookieIfKeys[cookie]
	if ok {
		delete(m.cookieIfKeys, cookie)
	}
	delete(m.cookie2ridCache, cookie)
	for ifkey := range ifkeys {
		delete(m.localIfCache, ifkey)
	}
	m.ckMu.Unlock()

	ridKeys := make(map[preparedBaseKey]struct{})
	for _, rid := range m.ridAlloc.GetRIDsByCookie(cookie) {
		if rk, ok := m.ridAlloc.GetKey(rid); ok {
			ridKeys[preparedBaseKey(rk)] = struct{}{}
		}
	}
	keys := make([]preparedBaseKey, 0, len(ridKeys))
	for key := range ridKeys {
		keys = append(keys, key)
	}
	sort.Slice(keys, func(i, j int) bool {
		return keys[i].Cookie < keys[j].Cookie
	})
	states := make([]*preparedBaseState, 0, len(keys))
	for _, key := range keys {
		state := m.getPreparedBaseState(key)
		state.mu.Lock()
		states = append(states, state)
	}
	defer func() {
		for i := len(states) - 1; i >= 0; i-- {
			states[i].mu.Unlock()
		}
	}()

	if !m.disableCookie2RID {
		if err := m.cookie2rid.Delete(NewCookieKey(uint64(cookie))); err != nil && !isNotFoundError(err) {
			m.logger.Debug("failed to delete cookie2rid entry", "cookie", cookie, "error", err)
		}
	}

	// Release RIDs and delete inner maps
	var oldMaps []*ebpf.Map
	m.mu.Lock()
	rids := m.ridAlloc.ReleaseByCookie(cookie)
	oldMaps = make([]*ebpf.Map, 0, len(rids))
	for _, rid := range rids {
		fk := FibDirKey{RID: uint32(rid)}
		if err := m.fibDir.Delete(fk); err != nil {
			m.logger.Debug("failed to delete from fib_dir", "rid", rid, "error", err)
		}

		if innerMap, ok := m.innerMaps[rid]; ok {
			if innerMap != nil {
				oldMaps = append(oldMaps, innerMap)
			}
			delete(m.innerMaps, rid)
		}

		m.logger.Debug("deleted inner maps", "cookie", cookie, "rid", rid)
	}
	m.mu.Unlock()
	for _, oldMap := range oldMaps {
		oldMap.Close()
	}
	m.invalidatePreparedBaseByCookie(cookie)

	return nil
}

// ResetCookieState clears per-cookie forwarding state for an FPM resync while
// preserving the RID allocation and an empty inner map placeholder.
func (m *Manager) ResetCookieState(cookie netns.Cookie) error {
	totalStart := time.Now()
	cacheClearStart := totalStart
	m.ckMu.Lock()
	ifkeys, ok := m.cookieIfKeys[cookie]
	if ok {
		delete(m.cookieIfKeys, cookie)
	}
	delete(m.cookie2ridCache, cookie)
	for ifkey := range ifkeys {
		delete(m.localIfCache, ifkey)
	}
	m.ckMu.Unlock()
	cacheClearNS := uint64(time.Since(cacheClearStart))

	ridLookupStart := time.Now()
	rids := m.ridAlloc.GetRIDsByCookie(cookie)
	ridLookupNS := uint64(time.Since(ridLookupStart))
	if len(rids) == 0 {
		// #region debug-point B:reset-cookie-empty
		reportScalingSharedPathDebug("B", "internal/bpf/manager.go:ResetCookieState", "reset cookie state with no existing rid", map[string]any{
			"cookie":         cookie,
			"ifkey_count":    len(ifkeys),
			"cache_clear_ns": cacheClearNS,
			"rid_lookup_ns":  ridLookupNS,
			"total_ns":       uint64(time.Since(totalStart)),
		})
		// #endregion
		return m.CreateContainerMaps(cookie, nil)
	}

	statePrepStart := time.Now()
	ridKeys := make(map[preparedBaseKey]struct{})
	for _, rid := range rids {
		if rk, ok := m.ridAlloc.GetKey(rid); ok {
			ridKeys[preparedBaseKey(rk)] = struct{}{}
		}
	}
	keys := make([]preparedBaseKey, 0, len(ridKeys))
	for key := range ridKeys {
		keys = append(keys, key)
	}
	sort.Slice(keys, func(i, j int) bool {
		return keys[i].Cookie < keys[j].Cookie
	})
	states := make([]*preparedBaseState, 0, len(keys))
	for _, key := range keys {
		state := m.getPreparedBaseState(key)
		state.mu.Lock()
		states = append(states, state)
	}
	statePrepNS := uint64(time.Since(statePrepStart))
	defer func() {
		for i := len(states) - 1; i >= 0; i-- {
			states[i].mu.Unlock()
		}
	}()

	cookie2ridDeleteStart := time.Now()
	if !m.disableCookie2RID {
		if err := m.cookie2rid.Delete(NewCookieKey(uint64(cookie))); err != nil && !isNotFoundError(err) {
			m.logger.Debug("failed to delete cookie2rid entry during resync reset", "cookie", cookie, "error", err)
		}
	}
	cookie2ridDeleteNS := uint64(time.Since(cookie2ridDeleteStart))

	replacementCreateStart := time.Now()
	replacements := make(map[RID]*ebpf.Map, len(rids))
	for _, rid := range rids {
		replacement, err := ebpf.NewMap(m.innerMapSpec)
		if err != nil {
			for _, m := range replacements {
				if m != nil {
					m.Close()
				}
			}
			return fmt.Errorf("create replacement inner map for rid %d: %w", rid, err)
		}
		replacements[rid] = replacement
	}
	replacementCreateNS := uint64(time.Since(replacementCreateStart))

	swapWaitStart := time.Now()
	var oldMaps []*ebpf.Map
	m.mu.Lock()
	swapWaitNS := uint64(time.Since(swapWaitStart))
	swapHoldStart := time.Now()
	oldMaps = make([]*ebpf.Map, 0, len(rids))
	var fibDirUpdateNS uint64
	for _, rid := range rids {
		replacement := replacements[rid]
		fk := FibDirKey{RID: uint32(rid)}
		fibDirStart := time.Now()
		if err := m.fibDir.Update(fk, uint32(replacement.FD()), ebpf.UpdateAny); err != nil {
			m.mu.Unlock()
			replacement.Close()
			delete(replacements, rid)
			for _, oldMap := range oldMaps {
				if oldMap != nil {
					oldMap.Close()
				}
			}
			for _, leftover := range replacements {
				if leftover != nil {
					leftover.Close()
				}
			}
			return fmt.Errorf("reset fib_dir for rid %d: %w", rid, err)
		}
		fibDirUpdateNS += uint64(time.Since(fibDirStart))

		if oldMap, ok := m.innerMaps[rid]; ok && oldMap != nil {
			oldMaps = append(oldMaps, oldMap)
		}
		m.innerMaps[rid] = replacement
	}
	m.mu.Unlock()
	swapHoldNS := uint64(time.Since(swapHoldStart))
	swapNS := swapWaitNS + swapHoldNS

	closeStart := time.Now()
	for _, oldMap := range oldMaps {
		oldMap.Close()
	}
	closeOldNS := uint64(time.Since(closeStart))

	invalidateStart := time.Now()
	m.invalidatePreparedBaseByCookie(cookie)
	invalidateNS := uint64(time.Since(invalidateStart))
	// #region debug-point A:reset-cookie-phases
	reportScalingSharedPathDebug("A", "internal/bpf/manager.go:ResetCookieState", "reset cookie state phase timings", map[string]any{
		"cookie":                 cookie,
		"ifkey_count":            len(ifkeys),
		"rid_count":              len(rids),
		"prepared_state_count":   len(states),
		"cache_clear_ns":         cacheClearNS,
		"rid_lookup_ns":          ridLookupNS,
		"prepared_state_lock_ns": statePrepNS,
		"cookie2rid_delete_ns":   cookie2ridDeleteNS,
		"replacement_create_ns":  replacementCreateNS,
		"swap_wait_ns":           swapWaitNS,
		"swap_hold_ns":           swapHoldNS,
		"fib_dir_update_ns":      fibDirUpdateNS,
		"inner_map_swap_ns":      swapHoldNS - fibDirUpdateNS,
		"swap_ns":                swapNS,
		"close_old_ns":           closeOldNS,
		"invalidate_ns":          invalidateNS,
		"total_ns":               uint64(time.Since(totalStart)),
	})
	// #endregion
	return nil
}

// UpdateRoute updates a route in the FIB.
func (m *Manager) UpdateRoute(cookie netns.Cookie, update route.Update) error {
	return m.updateRouteWithShardState(cookie, update, nil)
}

func (m *Manager) EnableShardedProfile(cookie netns.Cookie, tableID uint32) {
	key := makePreparedBaseKey(cookie)
	if _, loaded := m.profiles.LoadOrStore(key, &shardedRouteProfileCounter{}); !loaded {
		m.activeProf.Add(1)
	}
}

func (m *Manager) DisableShardedProfile(cookie netns.Cookie, tableID uint32) (ShardedRouteProfile, bool) {
	key := makePreparedBaseKey(cookie)
	profAny, ok := m.profiles.LoadAndDelete(key)
	if !ok || profAny == nil {
		return ShardedRouteProfile{}, false
	}
	m.activeProf.Add(^uint64(0))
	return profAny.(*shardedRouteProfileCounter).snapshot(), true
}

func (m *Manager) recordShardedProfile(cookie netns.Cookie, tableID uint32, totalNS, baseNS, baseRIDNS, baseActiveNS, baseInnerNS, localIfNS, prepareAddNS, deleteNS, fibUpdateNS uint64, baseCacheHit bool, skippedLocal bool) {
	if m.activeProf.Load() == 0 {
		return
	}
	key := makePreparedBaseKey(cookie)
	profAny, ok := m.profiles.Load(key)
	if !ok || profAny == nil {
		return
	}
	profAny.(*shardedRouteProfileCounter).record(totalNS, baseNS, baseRIDNS, baseActiveNS, baseInnerNS, localIfNS, prepareAddNS, deleteNS, fibUpdateNS, baseCacheHit, skippedLocal)
}

func (m *Manager) updateRouteWithShardState(cookie netns.Cookie, update route.Update, shard *shardPreparedHandler) error {
	debugEnabled := !m.benchMode && m.logger != nil && m.logger.Enabled(context.Background(), slog.LevelDebug)
	var profileActive bool
	firstRouteDebugActive := shard != nil && cookie == shard.cookie && !shard.firstRouteDebugReady
	var firstRouteTotalStart time.Time
	var baseNS uint64
	var baseRIDNS uint64
	var baseActiveNS uint64
	var baseInnerNS uint64
	var localIfNS uint64
	var prepareAddNS uint64
	var deleteNS uint64
	var fibUpdateNS uint64
	var baseCacheHit bool
	var skippedLocal bool
	scalingDebugActive := shard != nil && cookie == shard.cookie && !m.benchMode && scalingSharedPathDebugEnabled()
	remainingTailDebugActive := shard != nil && cookie == shard.cookie && !m.benchMode && remainingScalingTailDebugEnabled()
	steadyDebugActive := scalingDebugActive || remainingTailDebugActive
	steadyDebugTimed := false
	if steadyDebugActive {
		if scalingDebugActive {
			steadyDebugTimed = true
		} else {
			steadyDebugTimed = shard.shouldTimeSteadyStateRoute(remainingScalingTailTimingSampleEvery())
		}
	}
	if !m.benchMode {
		profileActive = m.activeProf.Load() != 0
	}
	if firstRouteDebugActive {
		firstRouteTotalStart = time.Now()
		defer func() {
			breakdown := fpm.FirstRouteBreakdown{}
			if existing, ok := m.firstRouteBreakdowns.Load(firstRouteBreakdownKey{Cookie: cookie, TableID: update.TableID}); ok {
				if typed, ok := existing.(fpm.FirstRouteBreakdown); ok {
					breakdown = typed
				}
			}
			breakdown.TotalNS = uint64(time.Since(firstRouteTotalStart))
			if breakdown.BaseNS == 0 {
				breakdown.BaseNS = baseNS
			}
			if breakdown.LocalIfNS == 0 {
				breakdown.LocalIfNS = localIfNS
			}
			if breakdown.PrepareNS == 0 {
				breakdown.PrepareNS = prepareAddNS
			}
			if breakdown.FibUpdateNS == 0 {
				breakdown.FibUpdateNS = fibUpdateNS
			}
			m.firstRouteBreakdowns.Store(firstRouteBreakdownKey{Cookie: cookie, TableID: update.TableID}, fpm.FirstRouteBreakdown{
				TotalNS:      breakdown.TotalNS,
				RouteNS:      breakdown.RouteNS,
				BaseNS:       breakdown.BaseNS,
				LocalIfNS:    breakdown.LocalIfNS,
				PrepareNS:    breakdown.PrepareNS,
				FibUpdateNS:  breakdown.FibUpdateNS,
				InstallMonNS: breakdown.InstallMonNS,
			})
			if shard != nil {
				shard.firstRouteDebugReady = true
			}
		}()
	}
	if profileActive && !m.benchMode {
		totalStart := time.Now()
		defer func() {
			m.recordShardedProfile(cookie, update.TableID, uint64(time.Since(totalStart)), baseNS, baseRIDNS, baseActiveNS, baseInnerNS, localIfNS, prepareAddNS, deleteNS, fibUpdateNS, baseCacheHit, skippedLocal)
		}()
	}

	if update.Family != route.AF_INET {
		return nil
	}
	if update.PrefixLen > 32 {
		return nil
	}
	if update.Prefix.To4() == nil {
		return nil
	}
	if nh, ok := update.FirstNextHop(); ok && nh.IP != nil && nh.IP.To4() == nil {
		return nil
	}
	if update.Scope == route.RT_SCOPE_HOST {
		return nil
	}
	if update.Scope == route.RT_SCOPE_LINK && !m.allowLinkScope {
		return nil
	}

	var base preparedRouteBase
	var err error
	if (profileActive || steadyDebugTimed || firstRouteDebugActive) && !m.benchMode {
		baseStart := time.Now()
		if shard != nil && cookie == shard.cookie {
			base, baseCacheHit, err = shard.getPreparedBase()
			baseRIDNS = shard.lastBaseRIDNS
			baseActiveNS = shard.lastBaseActiveNS
			baseInnerNS = shard.lastBaseInnerNS
		} else {
			baseKey := makePreparedBaseKey(cookie)
			baseState := m.getPreparedBaseState(baseKey)
			baseState.mu.RLock()
			baseCacheHit = false
			base, baseRIDNS, baseActiveNS, baseInnerNS, err = m.getPreparedRouteBaseProfiled(cookie, update.TableID)
			baseState.mu.RUnlock()
		}
		baseNS = uint64(time.Since(baseStart))
	} else if shard != nil && cookie == shard.cookie {
		base, baseCacheHit, err = shard.getPreparedBase()
	} else {
		baseKey := makePreparedBaseKey(cookie)
		baseState := m.getPreparedBaseState(baseKey)
		baseState.mu.RLock()
		baseCacheHit = false
		base, _, _, _, err = m.getPreparedRouteBaseProfiled(cookie, update.TableID)
		baseState.mu.RUnlock()
	}
	if err != nil {
		return err
	}
	rid := base.RID
	innerMap := base.InnerMap

	// 准备 Inner Map 的 Key
	key := NewFibKey(update.Prefix, update.PrefixLen)

	switch update.Op {
	case route.OpAdd, route.OpReplace:
		var routeAddNS uint64
		var baseResidualNS uint64
		var prepareResidualNS uint64
		var fibResidualNS uint64
		var installMonNS uint64
		var routeResidualNS uint64
		if steadyDebugTimed {
			baseResidualNS = subUint64OrZero(baseNS, shard.lastBaseRIDNS+shard.lastBaseActiveNS+shard.lastBaseInnerNS)
		}
		var routeAddStart time.Time
		if steadyDebugTimed || firstRouteDebugActive {
			routeAddStart = time.Now()
		}
		nh, ok := update.FirstNextHop()
		if !ok {
			if debugEnabled {
				m.logger.Debug("Skipping route update with no nexthop",
					"cookie", cookie,
					"table_id", update.TableID,
					"prefix", update.PrefixString(),
					"protocol", route.ProtocolName(update.Protocol),
					"scope", route.ScopeName(update.Scope),
				)
			}
			return nil
		}
		isLocalRoute := false
		if (profileActive || steadyDebugTimed || firstRouteDebugActive) && !m.benchMode {
			localIfStart := time.Now()
			if shard != nil && cookie == shard.cookie {
				isLocalRoute = shard.isLocalInterface(nh.IfIndex)
			} else {
				isLocalRoute = m.isLocalInterface(cookie, nh.IfIndex)
			}
			localIfNS = uint64(time.Since(localIfStart))
		} else if shard != nil && cookie == shard.cookie {
			isLocalRoute = shard.isLocalInterface(nh.IfIndex)
		} else {
			isLocalRoute = m.isLocalInterface(cookie, nh.IfIndex)
		}
		if isLocalRoute {
			skippedLocal = true
			if debugEnabled {
				m.logger.Debug("Skipping inner map update for local/dummy route",
					"prefix", update.PrefixString(),
					"ifindex", nh.IfIndex,
				)
			}
			if !m.allowLocalDummy {
				// Keep ingress RID binding for locally originated traffic, even if
				// we intentionally skip installing this route into the inner FIB.
				if shard != nil && cookie == shard.cookie {
					if err := shard.ensureCookie2RIDTarget(uint32(rid)); err != nil {
						return fmt.Errorf("ensure local cookie2rid: %w", err)
					}
				} else {
					if err := m.ensureCookie2RIDTarget(cookie, uint32(rid)); err != nil {
						return fmt.Errorf("ensure local cookie2rid: %w", err)
					}
				}
				return nil
			}
		}
		var prep *PreparedRouteUpdate
		var innerTrace innerFibUpdateTrace
		if (profileActive || steadyDebugTimed || firstRouteDebugActive) && !m.benchMode {
			prepareAddStart := time.Now()
			if shard != nil && cookie == shard.cookie {
				prep, err = shard.getPreparedAddRoute(nh.IfIndex, nh.IP, base)
			} else {
				prep, err = m.getPreparedAddRoute(cookie, update.TableID, nh.IfIndex, nh.IP)
			}
			prepareAddNS = uint64(time.Since(prepareAddStart))
		} else if shard != nil && cookie == shard.cookie {
			prep, err = shard.getPreparedAddRoute(nh.IfIndex, nh.IP, base)
		} else {
			prep, err = m.getPreparedAddRoute(cookie, update.TableID, nh.IfIndex, nh.IP)
		}
		if err != nil {
			return fmt.Errorf("prepare route: %w", err)
		}
		if steadyDebugTimed {
			prepareResidualNS = subUint64OrZero(prepareAddNS, shard.lastCookie2RIDWriteNS)
		}
		if (profileActive || steadyDebugTimed || firstRouteDebugActive) && !m.benchMode {
			fibStart := time.Now()
			innerTrace, err = m.updateInnerFibProfiled(innerMap, &key, &prep.Info)
			if err != nil {
				// #region debug-point B:update-fib-error
				if shouldReportRepeatLoss(update) {
					reportRepeatLossDebug("B", "internal/bpf/manager.go:updateRouteWithShardState:updateInnerFib:error", "canary fib update failed", map[string]any{
						"cookie":          cookie,
						"table_id":        update.TableID,
						"op":              update.Op.String(),
						"prefix":          update.PrefixString(),
						"rid":             uint32(rid),
						"target_rid":      prep.TargetRID,
						"ifindex":         prep.Info.IfIndex,
						"gw_ip":           prep.Info.GwIP,
						"base_cached":     baseCacheHit,
						"prep_cookie2rid": prep.Cookie2RIDReady,
						"skippedLocal":    skippedLocal,
						"error":           err.Error(),
					})
				}
				// #endregion
				return fmt.Errorf("update fib: %w", err)
			}
			fibUpdateNS = uint64(time.Since(fibStart))
			fibResidualNS = subUint64OrZero(fibUpdateNS, innerTrace.totalNS)
		} else {
			if err := m.updateInnerFib(innerMap, &key, &prep.Info); err != nil {
				// #region debug-point B:update-fib-error
				if shouldReportRepeatLoss(update) {
					reportRepeatLossDebug("B", "internal/bpf/manager.go:updateRouteWithShardState:updateInnerFib:error", "canary fib update failed", map[string]any{
						"cookie":          cookie,
						"table_id":        update.TableID,
						"op":              update.Op.String(),
						"prefix":          update.PrefixString(),
						"rid":             uint32(rid),
						"target_rid":      prep.TargetRID,
						"ifindex":         prep.Info.IfIndex,
						"gw_ip":           prep.Info.GwIP,
						"base_cached":     baseCacheHit,
						"prep_cookie2rid": prep.Cookie2RIDReady,
						"skippedLocal":    skippedLocal,
						"error":           err.Error(),
					})
				}
				// #endregion
				return fmt.Errorf("update fib: %w", err)
			}
		}
		if m.installMon != nil {
			if steadyDebugTimed || firstRouteDebugActive {
				installMonStart := time.Now()
				m.installMon.RecordKey(uint64(cookie))
				installMonNS = uint64(time.Since(installMonStart))
			} else {
				m.installMon.RecordKey(uint64(cookie))
			}
		}
		if steadyDebugTimed || firstRouteDebugActive {
			routeAddNS = uint64(time.Since(routeAddStart))
			if steadyDebugTimed {
				routeResidualNS = subUint64OrZero(routeAddNS, baseNS+localIfNS+prepareAddNS+fibUpdateNS+installMonNS)
			}
		}
		if firstRouteDebugActive {
			m.firstRouteBreakdowns.Store(firstRouteBreakdownKey{Cookie: cookie, TableID: update.TableID}, fpm.FirstRouteBreakdown{
				TotalNS:      uint64(time.Since(firstRouteTotalStart)),
				RouteNS:      routeAddNS,
				BaseNS:       baseNS,
				LocalIfNS:    localIfNS,
				PrepareNS:    prepareAddNS,
				FibUpdateNS:  fibUpdateNS,
				InstallMonNS: installMonNS,
			})
			shard.firstRouteDebugReady = true
		}
		if steadyDebugActive {
			if shard != nil && !shard.coldStartReported && (!baseCacheHit || !shard.lastLocalIfCacheHit || shard.lastPrepPath == shardPrepPathMiss || shard.lastCookie2RIDWrite) {
				shard.coldStartReported = true
				reportFPMThroughputDebug("C", "internal/bpf/manager.go:updateRouteWithShardState", "[DEBUG] shard cold-start add path", map[string]any{
					"cookie":              cookie,
					"table_id":            update.TableID,
					"prefix":              update.PrefixString(),
					"rid":                 uint32(rid),
					"base_cache_hit":      baseCacheHit,
					"base_ns":             baseNS,
					"base_rid_ns":         shard.lastBaseRIDNS,
					"base_active_ns":      shard.lastBaseActiveNS,
					"base_inner_ns":       shard.lastBaseInnerNS,
					"base_residual_ns":    baseResidualNS,
					"local_cache_hit":     shard.lastLocalIfCacheHit,
					"local_if_ns":         localIfNS,
					"prep_path":           shard.lastPrepPath,
					"prepare_add_ns":      prepareAddNS,
					"prepare_residual_ns": prepareResidualNS,
					"cookie2rid_write":    shard.lastCookie2RIDWrite,
					"cookie2rid_write_ns": shard.lastCookie2RIDWriteNS,
					"install_mon_ns":      installMonNS,
					"route_add_ns":        routeAddNS,
					"route_residual_ns":   routeResidualNS,
					"fib_update_ns":       fibUpdateNS,
					"fib_residual_ns":     fibResidualNS,
					"skipped_local":       skippedLocal,
				})
				shard.remainingColdStartPending = true
				shard.remainingColdStartData = map[string]any{
					"cookie":                  cookie,
					"table_id":                update.TableID,
					"prefix":                  update.PrefixString(),
					"rid":                     uint32(rid),
					"disable_cookie2rid":      m.disableCookie2RID,
					"base_cache_hit":          baseCacheHit,
					"base_ns":                 baseNS,
					"base_rid_ns":             shard.lastBaseRIDNS,
					"base_active_ns":          shard.lastBaseActiveNS,
					"base_inner_ns":           shard.lastBaseInnerNS,
					"base_residual_ns":        baseResidualNS,
					"local_cache_hit":         shard.lastLocalIfCacheHit,
					"local_if_ns":             localIfNS,
					"prep_path":               shard.lastPrepPath,
					"prepare_add_ns":          prepareAddNS,
					"prepare_residual_ns":     prepareResidualNS,
					"cookie2rid_write":        shard.lastCookie2RIDWrite,
					"cookie2rid_write_ns":     shard.lastCookie2RIDWriteNS,
					"install_mon_ns":          installMonNS,
					"route_add_ns":            routeAddNS,
					"route_residual_ns":       routeResidualNS,
					"fib_update_ns":           fibUpdateNS,
					"fib_residual_ns":         fibResidualNS,
					"inner_fib_total_ns":      innerTrace.totalNS,
					"inner_fib_raw_ns":        innerTrace.rawNS,
					"inner_fib_fallback_ns":   innerTrace.fallbackNS,
					"inner_fib_raw_attempted": innerTrace.rawAttempted,
					"inner_fib_raw_succeeded": innerTrace.rawSucceeded,
					"inner_fib_fallback_used": innerTrace.fallbackUsed,
					"skipped_local":           skippedLocal,
				}
			}
			shard.noteSteadyStateAdd(steadyAddDebugTrace{
				timed:             steadyDebugTimed,
				baseCacheHit:      baseCacheHit,
				baseNS:            baseNS,
				baseResidualNS:    baseResidualNS,
				localIfNS:         localIfNS,
				prepareAddNS:      prepareAddNS,
				prepareResidualNS: prepareResidualNS,
				fibUpdateNS:       fibUpdateNS,
				fibResidualNS:     fibResidualNS,
				installMonNS:      installMonNS,
				routeAddNS:        routeAddNS,
				routeResidualNS:   routeResidualNS,
				innerTrace:        innerTrace,
			})
		}
		if profileActive {
			fibDur := time.Duration(fibUpdateNS)
			if fibDur > 100*time.Millisecond {
				m.logger.Warn("slow fib update",
					"duration", fibDur,
					"cookie", cookie,
					"table_id", update.TableID,
					"rid", rid,
					"prefix", update.PrefixString(),
				)
			}
		}

		if debugEnabled {
			m.logger.Debug("route added",
				"cookie", cookie,
				"rid", rid,
				"prefix", update.PrefixString(),
				"nexthop", nh.IP,
				"ifindex", nh.IfIndex,
			)
		}
		// #region debug-point B:update-fib-ok
		if shouldReportRepeatLoss(update) {
			reportRepeatLossDebug("B", "internal/bpf/manager.go:updateRouteWithShardState:updateInnerFib:ok", "canary fib update applied", map[string]any{
				"cookie":          cookie,
				"table_id":        update.TableID,
				"op":              update.Op.String(),
				"prefix":          update.PrefixString(),
				"rid":             uint32(rid),
				"target_rid":      prep.TargetRID,
				"ifindex":         prep.Info.IfIndex,
				"gw_ip":           prep.Info.GwIP,
				"base_cached":     baseCacheHit,
				"prep_cookie2rid": prep.Cookie2RIDReady,
				"fib_update_ns":   fibUpdateNS,
				"skipped_local":   skippedLocal,
				"prepared_cached": shard != nil && shard.lastPrep == prep,
			})
		}
		// #endregion

	case route.OpDelete:
		if update.Scope == route.RT_SCOPE_LINK && !m.allowLinkScope {
			return nil
		}
		deleteStart := time.Now()
		if err := m.deleteInnerFib(innerMap, &key); err != nil {
			if !isNotFoundError(err) {
				return fmt.Errorf("delete fib: %w", err)
			}
		}
		if profileActive {
			deleteNS = uint64(time.Since(deleteStart))
		}

		if debugEnabled {
			m.logger.Debug("route deleted",
				"cookie", cookie,
				"rid", rid,
				"prefix", update.PrefixString(),
			)
		}
		// #region debug-point B:delete-fib
		if shouldReportRepeatLoss(update) {
			reportRepeatLossDebug("B", "internal/bpf/manager.go:updateRouteWithShardState:delete", "canary fib delete processed", map[string]any{
				"cookie":      cookie,
				"table_id":    update.TableID,
				"op":          update.Op.String(),
				"prefix":      update.PrefixString(),
				"rid":         uint32(rid),
				"delete_ns":   deleteNS,
				"base_cached": baseCacheHit,
			})
		}
		// #endregion
	}

	return nil
}

func (h *shardPreparedHandler) isLocalInterface(ifindex uint32) bool {
	if h.lastLocalIfReady && h.lastLocalIfIndex == ifindex {
		h.lastLocalIfCacheHit = true
		return h.lastLocalIfValue
	}
	ifkey := NewIfKey(uint64(h.cookie), ifindex)
	if isLocal, ok := h.localIfCache[ifkey]; ok {
		h.lastLocalIfIndex = ifindex
		h.lastLocalIfValue = isLocal
		h.lastLocalIfReady = true
		h.lastLocalIfCacheHit = true
		return isLocal
	}
	isLocal := h.manager.classifyLocalInterface(h.cookie, ifindex)
	h.localIfCache[ifkey] = isLocal
	h.lastLocalIfIndex = ifindex
	h.lastLocalIfValue = isLocal
	h.lastLocalIfReady = true
	h.lastLocalIfCacheHit = false
	return isLocal
}

func (h *shardPreparedHandler) ensureCookie2RIDTarget(targetRID uint32) error {
	if h.manager.disableCookie2RID {
		h.cookie2ridReady = true
		h.cookie2ridTargetRID = targetRID
		h.lastCookie2RIDWrite = false
		h.lastCookie2RIDWriteNS = 0
		return nil
	}
	if h.cookie2ridReady && h.cookie2ridTargetRID == targetRID {
		reportRepeatLossDebug("B", "internal/bpf/manager.go:shardPreparedHandler.ensureCookie2RIDTarget:ready-hit", "canary cookie2rid skipped by shard cache", map[string]any{
			"cookie":     h.cookie,
			"target_rid": targetRID,
			"cached_rid": h.cookie2ridTargetRID,
		})
		h.lastCookie2RIDWrite = false
		h.lastCookie2RIDWriteNS = 0
		return nil
	}
	writeStart := time.Now()
	if err := h.manager.writeCookie2RIDTargetTracked(h.cookie, targetRID); err != nil {
		h.lastCookie2RIDWrite = false
		h.lastCookie2RIDWriteNS = uint64(time.Since(writeStart))
		return err
	}
	h.cookie2ridReady = true
	h.cookie2ridTargetRID = targetRID
	h.lastCookie2RIDWrite = true
	h.lastCookie2RIDWriteNS = uint64(time.Since(writeStart))
	return nil
}

func (h *shardPreparedHandler) getPreparedAddRoute(ifindex uint32, gwIP net.IP, base preparedRouteBase) (*PreparedRouteUpdate, error) {
	gwU32 := uint32(0)
	if ipv4 := gwIP.To4(); ipv4 != nil {
		gwU32 = binary.BigEndian.Uint32(ipv4)
	}
	if prep := h.lastPrep; prep != nil &&
		h.lastPrepIfIndex == ifindex &&
		h.lastPrepGwU32 == gwU32 &&
		prep.InnerMap == base.InnerMap &&
		prep.TargetRID == uint32(base.RID) {
		h.lastPrepPath = shardPrepPathLast
		h.lastCookie2RIDWrite = false
		h.lastCookie2RIDWriteNS = 0
		return prep, nil
	}
	key := shardPreparedRouteKey{
		EgressIfIndex: ifindex,
		GwIP:          gwU32,
	}
	if prep, ok := h.preparedAdd[key]; ok && prep != nil && prep.InnerMap == base.InnerMap && prep.TargetRID == uint32(base.RID) {
		h.lastPrepIfIndex = ifindex
		h.lastPrepGwU32 = gwU32
		h.lastPrep = prep
		h.lastPrepPath = shardPrepPathMap
		h.lastCookie2RIDWrite = false
		h.lastCookie2RIDWriteNS = 0
		return prep, nil
	}

	prep := &PreparedRouteUpdate{
		Cookie:    h.cookie,
		TableID:   h.tableID,
		RID:       base.RID,
		InnerMap:  base.InnerMap,
		TargetRID: uint32(base.RID),
		Info:      NewFibInfo(ifindex, gwIP),
	}
	if err := h.ensureCookie2RIDTarget(prep.TargetRID); err != nil {
		return nil, err
	}
	prep.Cookie2RIDReady = true
	h.preparedAdd[key] = prep
	h.lastPrepIfIndex = ifindex
	h.lastPrepGwU32 = gwU32
	h.lastPrep = prep
	h.lastPrepPath = shardPrepPathMiss
	return prep, nil
}

func (h *shardPreparedHandler) shouldTimeSteadyStateRoute(sampleEvery uint64) bool {
	if !h.coldStartReported || sampleEvery <= 1 {
		return true
	}
	return (h.steadyDebugCount+1)%sampleEvery == 0
}

func (h *shardPreparedHandler) noteSteadyStateAdd(trace steadyAddDebugTrace) {
	h.steadyDebugCount++
	if trace.baseCacheHit {
		h.steadyDebugBaseCacheHit++
	} else {
		h.steadyDebugBaseCacheMiss++
	}
	if h.lastLocalIfCacheHit {
		h.steadyDebugLocalCacheHit++
	} else {
		h.steadyDebugLocalCacheMiss++
	}
	switch h.lastPrepPath {
	case shardPrepPathLast:
		h.steadyDebugPrepLastHit++
	case shardPrepPathMap:
		h.steadyDebugPrepMapHit++
	case shardPrepPathMiss:
		h.steadyDebugPrepMiss++
	}
	if h.lastCookie2RIDWrite {
		h.steadyDebugCookie2RIDWrite++
		h.steadyDebugCookie2RIDWriteNS += h.lastCookie2RIDWriteNS
	} else {
		h.steadyDebugCookie2RIDHit++
	}
	if trace.timed {
		h.steadyDebugTimingSamples++
		h.steadyDebugBaseNS += trace.baseNS
		h.steadyDebugBaseRIDNS += h.lastBaseRIDNS
		h.steadyDebugBaseInnerNS += h.lastBaseInnerNS
		h.steadyDebugBaseResidualNS += trace.baseResidualNS
		h.steadyDebugLocalNS += trace.localIfNS
		h.steadyDebugPrepareNS += trace.prepareAddNS
		h.steadyDebugPrepareResidualNS += trace.prepareResidualNS
		h.steadyDebugFibNS += trace.fibUpdateNS
		h.steadyDebugFibResidualNS += trace.fibResidualNS
		h.steadyDebugInstallMonNS += trace.installMonNS
		h.steadyDebugRouteNS += trace.routeAddNS
		h.steadyDebugRouteResidualNS += trace.routeResidualNS
		if trace.routeAddNS > h.steadyDebugRouteMaxNS {
			h.steadyDebugRouteMaxNS = trace.routeAddNS
		}
		if trace.routeAddNS >= 50_000 {
			h.steadyDebugRouteSlow50US++
		}
		if trace.routeAddNS >= 100_000 {
			h.steadyDebugRouteSlow100US++
		}
		if trace.routeAddNS >= 500_000 {
			h.steadyDebugRouteSlow500US++
		}
		h.steadyDebugInnerTotalNS += trace.innerTrace.totalNS
		if trace.innerTrace.totalNS > h.steadyDebugInnerTotalMaxNS {
			h.steadyDebugInnerTotalMaxNS = trace.innerTrace.totalNS
		}
		if trace.innerTrace.totalNS >= 50_000 {
			h.steadyDebugInnerTotalSlow50US++
		}
		if trace.innerTrace.totalNS >= 100_000 {
			h.steadyDebugInnerTotalSlow100US++
		}
		if trace.innerTrace.totalNS >= 500_000 {
			h.steadyDebugInnerTotalSlow500US++
		}
		if trace.innerTrace.rawAttempted {
			h.steadyDebugInnerRawCalls++
			h.steadyDebugInnerRawNS += trace.innerTrace.rawNS
			h.steadyDebugInnerRawBeforeNS += trace.innerTrace.rawBeforeNS
			h.steadyDebugInnerRawInsideNS += trace.innerTrace.rawInsideNS
			h.steadyDebugInnerRawAfterNS += trace.innerTrace.rawAfterNS
			if trace.innerTrace.rawNS > h.steadyDebugInnerRawMaxNS {
				h.steadyDebugInnerRawMaxNS = trace.innerTrace.rawNS
			}
			if trace.innerTrace.rawNS >= 50_000 {
				h.steadyDebugInnerRawSlow50US++
			}
			if trace.innerTrace.rawNS >= 100_000 {
				h.steadyDebugInnerRawSlow100US++
			}
			if trace.innerTrace.rawNS >= 500_000 {
				h.steadyDebugInnerRawSlow500US++
			}
		}
		if trace.innerTrace.fallbackUsed {
			h.steadyDebugInnerFallbackCalls++
			h.steadyDebugInnerFallbackNS += trace.innerTrace.fallbackNS
			if trace.innerTrace.fallbackNS > h.steadyDebugInnerFallbackMaxNS {
				h.steadyDebugInnerFallbackMaxNS = trace.innerTrace.fallbackNS
			}
		}
	}

	if h.steadyDebugCount%steadyStateDebugEvery != 0 {
		return
	}
	h.captureSteadyDebugFirstWindow()

	reportScalingSharedPathDebug("C", "internal/bpf/manager.go:shardPreparedHandler.noteSteadyStateAdd", "steady-state add path summary", map[string]any{
		"cookie":                      h.cookie,
		"table_id":                    h.tableID,
		"processed_routes":            h.steadyDebugCount,
		"base_cache_hits":             h.steadyDebugBaseCacheHit,
		"base_cache_misses":           h.steadyDebugBaseCacheMiss,
		"local_cache_hits":            h.steadyDebugLocalCacheHit,
		"local_cache_misses":          h.steadyDebugLocalCacheMiss,
		"prep_last_hits":              h.steadyDebugPrepLastHit,
		"prep_map_hits":               h.steadyDebugPrepMapHit,
		"prep_misses":                 h.steadyDebugPrepMiss,
		"cookie2rid_ready_hits":       h.steadyDebugCookie2RIDHit,
		"cookie2rid_writes":           h.steadyDebugCookie2RIDWrite,
		"timing_samples":              h.steadyDebugTimingSamples,
		"base_ns":                     h.steadyDebugBaseNS,
		"base_rid_ns":                 h.steadyDebugBaseRIDNS,
		"base_inner_ns":               h.steadyDebugBaseInnerNS,
		"base_residual_ns":            h.steadyDebugBaseResidualNS,
		"local_if_ns":                 h.steadyDebugLocalNS,
		"prepare_add_ns":              h.steadyDebugPrepareNS,
		"prepare_residual_ns":         h.steadyDebugPrepareResidualNS,
		"cookie2rid_write_ns":         h.steadyDebugCookie2RIDWriteNS,
		"fib_update_ns":               h.steadyDebugFibNS,
		"fib_residual_ns":             h.steadyDebugFibResidualNS,
		"install_mon_ns":              h.steadyDebugInstallMonNS,
		"route_add_ns":                h.steadyDebugRouteNS,
		"route_residual_ns":           h.steadyDebugRouteResidualNS,
		"route_add_max_ns":            h.steadyDebugRouteMaxNS,
		"route_add_slow_50us":         h.steadyDebugRouteSlow50US,
		"route_add_slow_100us":        h.steadyDebugRouteSlow100US,
		"route_add_slow_500us":        h.steadyDebugRouteSlow500US,
		"inner_fib_total_ns":          h.steadyDebugInnerTotalNS,
		"inner_fib_total_max_ns":      h.steadyDebugInnerTotalMaxNS,
		"inner_fib_total_slow_50us":   h.steadyDebugInnerTotalSlow50US,
		"inner_fib_total_slow_100us":  h.steadyDebugInnerTotalSlow100US,
		"inner_fib_total_slow_500us":  h.steadyDebugInnerTotalSlow500US,
		"inner_fib_raw_calls":         h.steadyDebugInnerRawCalls,
		"inner_fib_raw_ns":            h.steadyDebugInnerRawNS,
		"inner_fib_raw_before_ns":     h.steadyDebugInnerRawBeforeNS,
		"inner_fib_raw_inside_ns":     h.steadyDebugInnerRawInsideNS,
		"inner_fib_raw_after_ns":      h.steadyDebugInnerRawAfterNS,
		"inner_fib_raw_max_ns":        h.steadyDebugInnerRawMaxNS,
		"inner_fib_raw_slow_50us":     h.steadyDebugInnerRawSlow50US,
		"inner_fib_raw_slow_100us":    h.steadyDebugInnerRawSlow100US,
		"inner_fib_raw_slow_500us":    h.steadyDebugInnerRawSlow500US,
		"inner_fib_fallback_calls":    h.steadyDebugInnerFallbackCalls,
		"inner_fib_fallback_ns":       h.steadyDebugInnerFallbackNS,
		"inner_fib_fallback_max_ns":   h.steadyDebugInnerFallbackMaxNS,
		"avg_base_ns":                 h.steadyDebugBaseNS / max(1, h.steadyDebugTimingSamples),
		"avg_base_residual_ns":        h.steadyDebugBaseResidualNS / max(1, h.steadyDebugTimingSamples),
		"avg_local_if_ns":             h.steadyDebugLocalNS / max(1, h.steadyDebugTimingSamples),
		"avg_prepare_add_ns":          h.steadyDebugPrepareNS / max(1, h.steadyDebugTimingSamples),
		"avg_prepare_residual_ns":     h.steadyDebugPrepareResidualNS / max(1, h.steadyDebugTimingSamples),
		"avg_cookie2rid_write_ns":     h.steadyDebugCookie2RIDWriteNS / max(1, h.steadyDebugCookie2RIDWrite),
		"avg_fib_update_ns":           h.steadyDebugFibNS / max(1, h.steadyDebugTimingSamples),
		"avg_fib_residual_ns":         h.steadyDebugFibResidualNS / max(1, h.steadyDebugTimingSamples),
		"avg_install_mon_ns":          h.steadyDebugInstallMonNS / max(1, h.steadyDebugTimingSamples),
		"avg_route_add_ns":            h.steadyDebugRouteNS / max(1, h.steadyDebugTimingSamples),
		"avg_route_residual_ns":       h.steadyDebugRouteResidualNS / max(1, h.steadyDebugTimingSamples),
		"avg_inner_fib_total_ns":      h.steadyDebugInnerTotalNS / max(1, h.steadyDebugTimingSamples),
		"avg_inner_fib_raw_ns":        h.steadyDebugInnerRawNS / max(1, h.steadyDebugInnerRawCalls),
		"avg_inner_fib_raw_before_ns": h.steadyDebugInnerRawBeforeNS / max(1, h.steadyDebugInnerRawCalls),
		"avg_inner_fib_raw_inside_ns": h.steadyDebugInnerRawInsideNS / max(1, h.steadyDebugInnerRawCalls),
		"avg_inner_fib_raw_after_ns":  h.steadyDebugInnerRawAfterNS / max(1, h.steadyDebugInnerRawCalls),
		"avg_inner_fib_fallback_ns":   h.steadyDebugInnerFallbackNS / max(1, h.steadyDebugInnerFallbackCalls),
	})
	// #region debug-point A:remaining-steady-summary
	reportRemainingScalingTailDebug("A", "internal/bpf/manager.go:shardPreparedHandler.noteSteadyStateAdd", "[DEBUG] remaining scaling steady-state summary", h.remainingScalingTailSummaryData("steady", "steady-window"))
	// #endregion
}

func (h *shardPreparedHandler) captureSteadyDebugFirstWindow() {
	if h.steadyDebugFirstWindowReported {
		return
	}
	h.steadyDebugFirstWindowReported = true
	h.steadyDebugFirstWindowCount = h.steadyDebugCount
	h.steadyDebugFirstTimingSamples = h.steadyDebugTimingSamples
	h.steadyDebugFirstBaseNS = h.steadyDebugBaseNS
	h.steadyDebugFirstBaseResidualNS = h.steadyDebugBaseResidualNS
	h.steadyDebugFirstLocalNS = h.steadyDebugLocalNS
	h.steadyDebugFirstPrepareNS = h.steadyDebugPrepareNS
	h.steadyDebugFirstPrepareResidualNS = h.steadyDebugPrepareResidualNS
	h.steadyDebugFirstFibNS = h.steadyDebugFibNS
	h.steadyDebugFirstFibResidualNS = h.steadyDebugFibResidualNS
	h.steadyDebugFirstInstallMonNS = h.steadyDebugInstallMonNS
	h.steadyDebugFirstRouteNS = h.steadyDebugRouteNS
	h.steadyDebugFirstRouteResidualNS = h.steadyDebugRouteResidualNS
	h.steadyDebugFirstRouteSlow50US = h.steadyDebugRouteSlow50US
	h.steadyDebugFirstRouteSlow100US = h.steadyDebugRouteSlow100US
	h.steadyDebugFirstRouteSlow500US = h.steadyDebugRouteSlow500US
	h.steadyDebugFirstInnerTotalNS = h.steadyDebugInnerTotalNS
	h.steadyDebugFirstInnerTotalSlow50US = h.steadyDebugInnerTotalSlow50US
	h.steadyDebugFirstInnerTotalSlow100US = h.steadyDebugInnerTotalSlow100US
	h.steadyDebugFirstInnerTotalSlow500US = h.steadyDebugInnerTotalSlow500US
	h.steadyDebugFirstInnerRawCalls = h.steadyDebugInnerRawCalls
	h.steadyDebugFirstInnerRawNS = h.steadyDebugInnerRawNS
	h.steadyDebugFirstInnerRawBeforeNS = h.steadyDebugInnerRawBeforeNS
	h.steadyDebugFirstInnerRawInsideNS = h.steadyDebugInnerRawInsideNS
	h.steadyDebugFirstInnerRawAfterNS = h.steadyDebugInnerRawAfterNS
	h.steadyDebugFirstInnerRawSlow50US = h.steadyDebugInnerRawSlow50US
	h.steadyDebugFirstInnerRawSlow100US = h.steadyDebugInnerRawSlow100US
	h.steadyDebugFirstInnerRawSlow500US = h.steadyDebugInnerRawSlow500US
	h.steadyDebugFirstInnerFallbackCalls = h.steadyDebugInnerFallbackCalls
	h.steadyDebugFirstInnerFallbackNS = h.steadyDebugInnerFallbackNS
}

func (h *shardPreparedHandler) remainingScalingTailSummaryData(stage, reason string) map[string]any {
	data := map[string]any{
		"cookie":                     h.cookie,
		"table_id":                   h.tableID,
		"disable_cookie2rid":         h.manager.disableCookie2RID,
		"summary_stage":              stage,
		"summary_reason":             reason,
		"processed_routes":           h.steadyDebugCount,
		"base_cache_hits":            h.steadyDebugBaseCacheHit,
		"base_cache_misses":          h.steadyDebugBaseCacheMiss,
		"local_cache_hits":           h.steadyDebugLocalCacheHit,
		"local_cache_misses":         h.steadyDebugLocalCacheMiss,
		"prep_last_hits":             h.steadyDebugPrepLastHit,
		"prep_map_hits":              h.steadyDebugPrepMapHit,
		"prep_misses":                h.steadyDebugPrepMiss,
		"cookie2rid_ready_hits":      h.steadyDebugCookie2RIDHit,
		"cookie2rid_writes":          h.steadyDebugCookie2RIDWrite,
		"lightweight_timing":         remainingScalingTailLightweightEnabled(),
		"timing_sample_every":        remainingScalingTailTimingSampleEvery(),
		"timing_samples":             h.steadyDebugTimingSamples,
		"base_ns":                    h.steadyDebugBaseNS,
		"base_rid_ns":                h.steadyDebugBaseRIDNS,
		"base_inner_ns":              h.steadyDebugBaseInnerNS,
		"base_residual_ns":           h.steadyDebugBaseResidualNS,
		"local_if_ns":                h.steadyDebugLocalNS,
		"prepare_add_ns":             h.steadyDebugPrepareNS,
		"prepare_residual_ns":        h.steadyDebugPrepareResidualNS,
		"cookie2rid_write_ns":        h.steadyDebugCookie2RIDWriteNS,
		"fib_update_ns":              h.steadyDebugFibNS,
		"fib_residual_ns":            h.steadyDebugFibResidualNS,
		"install_mon_ns":             h.steadyDebugInstallMonNS,
		"route_add_ns":               h.steadyDebugRouteNS,
		"route_residual_ns":          h.steadyDebugRouteResidualNS,
		"route_add_max_ns":           h.steadyDebugRouteMaxNS,
		"route_add_slow_50us":        h.steadyDebugRouteSlow50US,
		"route_add_slow_100us":       h.steadyDebugRouteSlow100US,
		"route_add_slow_500us":       h.steadyDebugRouteSlow500US,
		"inner_fib_total_ns":         h.steadyDebugInnerTotalNS,
		"inner_fib_total_max_ns":     h.steadyDebugInnerTotalMaxNS,
		"inner_fib_total_slow_50us":  h.steadyDebugInnerTotalSlow50US,
		"inner_fib_total_slow_100us": h.steadyDebugInnerTotalSlow100US,
		"inner_fib_total_slow_500us": h.steadyDebugInnerTotalSlow500US,
		"inner_fib_raw_calls":        h.steadyDebugInnerRawCalls,
		"inner_fib_raw_ns":           h.steadyDebugInnerRawNS,
		"inner_fib_raw_before_ns":    h.steadyDebugInnerRawBeforeNS,
		"inner_fib_raw_inside_ns":    h.steadyDebugInnerRawInsideNS,
		"inner_fib_raw_after_ns":     h.steadyDebugInnerRawAfterNS,
		"inner_fib_raw_max_ns":       h.steadyDebugInnerRawMaxNS,
		"inner_fib_raw_slow_50us":    h.steadyDebugInnerRawSlow50US,
		"inner_fib_raw_slow_100us":   h.steadyDebugInnerRawSlow100US,
		"inner_fib_raw_slow_500us":   h.steadyDebugInnerRawSlow500US,
		"inner_fib_fallback_calls":   h.steadyDebugInnerFallbackCalls,
		"inner_fib_fallback_ns":      h.steadyDebugInnerFallbackNS,
		"inner_fib_fallback_max_ns":  h.steadyDebugInnerFallbackMaxNS,
		"first_window_reported":      h.steadyDebugFirstWindowReported,
		"first_window_routes":        h.steadyDebugFirstWindowCount,
	}
	if h.steadyDebugTimingSamples > 0 {
		data["avg_base_ns"] = h.steadyDebugBaseNS / h.steadyDebugTimingSamples
		data["avg_base_residual_ns"] = h.steadyDebugBaseResidualNS / h.steadyDebugTimingSamples
		data["avg_local_if_ns"] = h.steadyDebugLocalNS / h.steadyDebugTimingSamples
		data["avg_prepare_add_ns"] = h.steadyDebugPrepareNS / h.steadyDebugTimingSamples
		data["avg_prepare_residual_ns"] = h.steadyDebugPrepareResidualNS / h.steadyDebugTimingSamples
		data["avg_cookie2rid_write_ns"] = h.steadyDebugCookie2RIDWriteNS / max(1, h.steadyDebugCookie2RIDWrite)
		data["avg_fib_update_ns"] = h.steadyDebugFibNS / h.steadyDebugTimingSamples
		data["avg_fib_residual_ns"] = h.steadyDebugFibResidualNS / h.steadyDebugTimingSamples
		data["avg_install_mon_ns"] = h.steadyDebugInstallMonNS / h.steadyDebugTimingSamples
		data["avg_route_add_ns"] = h.steadyDebugRouteNS / h.steadyDebugTimingSamples
		data["avg_route_residual_ns"] = h.steadyDebugRouteResidualNS / h.steadyDebugTimingSamples
		data["avg_inner_fib_total_ns"] = h.steadyDebugInnerTotalNS / h.steadyDebugTimingSamples
		data["avg_inner_fib_raw_ns"] = h.steadyDebugInnerRawNS / max(1, h.steadyDebugInnerRawCalls)
		data["avg_inner_fib_raw_before_ns"] = h.steadyDebugInnerRawBeforeNS / max(1, h.steadyDebugInnerRawCalls)
		data["avg_inner_fib_raw_inside_ns"] = h.steadyDebugInnerRawInsideNS / max(1, h.steadyDebugInnerRawCalls)
		data["avg_inner_fib_raw_after_ns"] = h.steadyDebugInnerRawAfterNS / max(1, h.steadyDebugInnerRawCalls)
		data["avg_inner_fib_fallback_ns"] = h.steadyDebugInnerFallbackNS / max(1, h.steadyDebugInnerFallbackCalls)
	} else if h.steadyDebugCookie2RIDWrite > 0 {
		data["avg_cookie2rid_write_ns"] = h.steadyDebugCookie2RIDWriteNS / h.steadyDebugCookie2RIDWrite
	}
	if h.steadyDebugFirstWindowReported && h.steadyDebugCount > h.steadyDebugFirstWindowCount {
		lateCount := h.steadyDebugCount - h.steadyDebugFirstWindowCount
		lateTimingSamples := h.steadyDebugTimingSamples - h.steadyDebugFirstTimingSamples
		lateRawCalls := h.steadyDebugInnerRawCalls - h.steadyDebugFirstInnerRawCalls
		lateFallbackCalls := h.steadyDebugInnerFallbackCalls - h.steadyDebugFirstInnerFallbackCalls
		data["late_window_routes"] = lateCount
		data["late_timing_samples"] = lateTimingSamples
		if lateTimingSamples > 0 {
			data["late_avg_base_ns"] = (h.steadyDebugBaseNS - h.steadyDebugFirstBaseNS) / lateTimingSamples
			data["late_avg_base_residual_ns"] = (h.steadyDebugBaseResidualNS - h.steadyDebugFirstBaseResidualNS) / lateTimingSamples
			data["late_avg_local_if_ns"] = (h.steadyDebugLocalNS - h.steadyDebugFirstLocalNS) / lateTimingSamples
			data["late_avg_prepare_add_ns"] = (h.steadyDebugPrepareNS - h.steadyDebugFirstPrepareNS) / lateTimingSamples
			data["late_avg_prepare_residual_ns"] = (h.steadyDebugPrepareResidualNS - h.steadyDebugFirstPrepareResidualNS) / lateTimingSamples
			data["late_avg_fib_update_ns"] = (h.steadyDebugFibNS - h.steadyDebugFirstFibNS) / lateTimingSamples
			data["late_avg_fib_residual_ns"] = (h.steadyDebugFibResidualNS - h.steadyDebugFirstFibResidualNS) / lateTimingSamples
			data["late_avg_install_mon_ns"] = (h.steadyDebugInstallMonNS - h.steadyDebugFirstInstallMonNS) / lateTimingSamples
			data["late_avg_route_add_ns"] = (h.steadyDebugRouteNS - h.steadyDebugFirstRouteNS) / lateTimingSamples
			data["late_avg_route_residual_ns"] = (h.steadyDebugRouteResidualNS - h.steadyDebugFirstRouteResidualNS) / lateTimingSamples
			data["late_avg_inner_fib_total_ns"] = (h.steadyDebugInnerTotalNS - h.steadyDebugFirstInnerTotalNS) / lateTimingSamples
		}
		data["late_avg_inner_fib_raw_ns"] = (h.steadyDebugInnerRawNS - h.steadyDebugFirstInnerRawNS) / max(1, lateRawCalls)
		data["late_avg_inner_fib_raw_before_ns"] = (h.steadyDebugInnerRawBeforeNS - h.steadyDebugFirstInnerRawBeforeNS) / max(1, lateRawCalls)
		data["late_avg_inner_fib_raw_inside_ns"] = (h.steadyDebugInnerRawInsideNS - h.steadyDebugFirstInnerRawInsideNS) / max(1, lateRawCalls)
		data["late_avg_inner_fib_raw_after_ns"] = (h.steadyDebugInnerRawAfterNS - h.steadyDebugFirstInnerRawAfterNS) / max(1, lateRawCalls)
		data["late_avg_inner_fib_fallback_ns"] = (h.steadyDebugInnerFallbackNS - h.steadyDebugFirstInnerFallbackNS) / max(1, lateFallbackCalls)
		data["late_route_add_slow_50us"] = h.steadyDebugRouteSlow50US - h.steadyDebugFirstRouteSlow50US
		data["late_route_add_slow_100us"] = h.steadyDebugRouteSlow100US - h.steadyDebugFirstRouteSlow100US
		data["late_route_add_slow_500us"] = h.steadyDebugRouteSlow500US - h.steadyDebugFirstRouteSlow500US
		data["late_inner_fib_total_slow_50us"] = h.steadyDebugInnerTotalSlow50US - h.steadyDebugFirstInnerTotalSlow50US
		data["late_inner_fib_total_slow_100us"] = h.steadyDebugInnerTotalSlow100US - h.steadyDebugFirstInnerTotalSlow100US
		data["late_inner_fib_total_slow_500us"] = h.steadyDebugInnerTotalSlow500US - h.steadyDebugFirstInnerTotalSlow500US
		data["late_inner_fib_raw_calls"] = lateRawCalls
		data["late_inner_fib_raw_slow_50us"] = h.steadyDebugInnerRawSlow50US - h.steadyDebugFirstInnerRawSlow50US
		data["late_inner_fib_raw_slow_100us"] = h.steadyDebugInnerRawSlow100US - h.steadyDebugFirstInnerRawSlow100US
		data["late_inner_fib_raw_slow_500us"] = h.steadyDebugInnerRawSlow500US - h.steadyDebugFirstInnerRawSlow500US
		data["late_inner_fib_fallback_calls"] = lateFallbackCalls
	}
	return data
}

func (h *shardPreparedHandler) ReportRemainingScalingTailShardSummary(reason string) {
	if h.steadyDebugCount == 0 || h.steadyDebugFinalReported {
		return
	}
	h.steadyDebugFinalReported = true
	if h.remainingColdStartPending && h.remainingColdStartData != nil {
		// Defer cold-start reporting until worker-finished/final-summary time so it
		// does not perturb the first route on the hot path.
		reportRemainingScalingTailDebug("D", "internal/bpf/manager.go:shardPreparedHandler.ReportRemainingScalingTailShardSummary", "[DEBUG] remaining scaling cold-start path", h.remainingColdStartData)
		h.remainingColdStartPending = false
	}
	data := h.remainingScalingTailSummaryData("final", reason)
	// #region debug-point A:remaining-final-summary
	reportRemainingScalingTailDebug("A", "internal/bpf/manager.go:shardPreparedHandler.ReportRemainingScalingTailShardSummary", "[DEBUG] remaining scaling final summary", data)
	// #endregion
	// #region debug-point A:raw-syscall-final-summary
	reportRawSyscallTailDebug("A", "internal/bpf/manager.go:shardPreparedHandler.ReportRemainingScalingTailShardSummary", "[DEBUG] raw syscall tail final summary", data)
	// #endregion
}

func (m *Manager) BenchmarkInnerMapUpdate(count int, startIP [4]byte, prefixLen uint8, ifindex uint32, gwIP [4]byte) (time.Duration, error) {
	innerMap, err := ebpf.NewMap(m.innerMapSpec)
	if err != nil {
		return 0, fmt.Errorf("create inner map: %w", err)
	}
	defer innerMap.Close()

	startU := binary.BigEndian.Uint32(startIP[:])
	info := FibInfo{
		IfIndex: ifindex,
		GwIP:    bits.ReverseBytes32(binary.BigEndian.Uint32(gwIP[:])),
	}

	t0 := time.Now()
	for i := 0; i < count; i++ {
		key := FibKey{
			PrefixLen: uint32(prefixLen),
			Addr:      bits.ReverseBytes32(startU + uint32(i)),
		}
		if err := innerMap.Update(key, info, ebpf.UpdateAny); err != nil {
			return 0, fmt.Errorf("update fib: %w", err)
		}
	}
	return time.Since(t0), nil
}

func (m *Manager) BenchmarkRouteManagementOnly(cookie netns.Cookie, tableID uint32, count int, startIP [4]byte, prefixLen uint8, ifindex uint32, gwIP [4]byte) (time.Duration, error) {
	startU := binary.BigEndian.Uint32(startIP[:])
	gwMap := bits.ReverseBytes32(binary.BigEndian.Uint32(gwIP[:]))

	t0 := time.Now()
	for i := 0; i < count; i++ {
		rid := m.ridAlloc.GetOrAllocate(cookie, canonicalTableID(tableID))
		m.mu.RLock()
		innerMap := m.innerMaps[rid]
		spec := m.innerMapSpec
		m.mu.RUnlock()

		if innerMap == nil {
			newMap, err := ebpf.NewMap(spec)
			if err != nil {
				return 0, fmt.Errorf("create inner map: %w", err)
			}

			m.mu.Lock()
			innerMap = m.innerMaps[rid]
			if innerMap == nil {
				fk := FibDirKey{RID: uint32(rid)}
				if err := m.fibDir.Update(fk, uint32(newMap.FD()), ebpf.UpdateAny); err != nil {
					m.mu.Unlock()
					newMap.Close()
					return 0, fmt.Errorf("update fib_dir: %w", err)
				}
				m.innerMaps[rid] = newMap
				innerMap = newMap
				m.mu.Unlock()
			} else {
				m.mu.Unlock()
				newMap.Close()
			}
		}

		key := FibKey{
			PrefixLen: uint32(prefixLen),
			Addr:      bits.ReverseBytes32(startU + uint32(i)),
		}
		info := FibInfo{
			IfIndex: ifindex,
			GwIP:    gwMap,
		}

		if err := m.ensureCookie2RIDTarget(cookie, uint32(rid)); err != nil {
			return 0, fmt.Errorf("update cookie2rid: %w", err)
		}

		if key.PrefixLen == 255 && info.IfIndex == 0 && innerMap == nil {
			return 0, fmt.Errorf("unreachable benchmark state")
		}
	}
	return time.Since(t0), nil
}

type UpdateRouteBenchStats struct {
	TotalNS      uint64
	RIDActiveNS  uint64
	InnerMapNS   uint64
	Cookie2RIDNS uint64
	FibUpdateNS  uint64
}

type PreparedRouteUpdate struct {
	Cookie          netns.Cookie
	TableID         uint32
	RID             RID
	InnerMap        *ebpf.Map
	TargetRID       uint32
	Info            FibInfo
	Cookie2RIDReady bool
}

type shardPreparedRouteKey struct {
	EgressIfIndex uint32
	GwIP          uint32
}

type shardPreparedHandler struct {
	manager                             *Manager
	cookie                              netns.Cookie
	tableID                             uint32
	base                                preparedRouteBase
	baseReady                           bool
	lastBaseRIDNS                       uint64
	lastBaseActiveNS                    uint64
	lastBaseInnerNS                     uint64
	cookie2ridReady                     bool
	cookie2ridTargetRID                 uint32
	localIfCache                        map[IfKey]bool
	preparedAdd                         map[shardPreparedRouteKey]*PreparedRouteUpdate
	lastLocalIfIndex                    uint32
	lastLocalIfValue                    bool
	lastLocalIfReady                    bool
	lastLocalIfCacheHit                 bool
	lastPrepIfIndex                     uint32
	lastPrepGwU32                       uint32
	lastPrep                            *PreparedRouteUpdate
	lastPrepPath                        uint8
	lastCookie2RIDWrite                 bool
	lastCookie2RIDWriteNS               uint64
	coldStartReported                   bool
	remainingColdStartPending           bool
	remainingColdStartData              map[string]any
	firstRouteDebugReady                bool
	steadyDebugCount                    uint64
	steadyDebugTimingSamples            uint64
	steadyDebugBaseCacheHit             uint64
	steadyDebugBaseCacheMiss            uint64
	steadyDebugLocalCacheHit            uint64
	steadyDebugLocalCacheMiss           uint64
	steadyDebugPrepLastHit              uint64
	steadyDebugPrepMapHit               uint64
	steadyDebugPrepMiss                 uint64
	steadyDebugCookie2RIDHit            uint64
	steadyDebugCookie2RIDWrite          uint64
	steadyDebugBaseNS                   uint64
	steadyDebugBaseRIDNS                uint64
	steadyDebugBaseInnerNS              uint64
	steadyDebugBaseResidualNS           uint64
	steadyDebugLocalNS                  uint64
	steadyDebugPrepareNS                uint64
	steadyDebugPrepareResidualNS        uint64
	steadyDebugCookie2RIDWriteNS        uint64
	steadyDebugFibNS                    uint64
	steadyDebugFibResidualNS            uint64
	steadyDebugInstallMonNS             uint64
	steadyDebugRouteNS                  uint64
	steadyDebugRouteResidualNS          uint64
	steadyDebugRouteMaxNS               uint64
	steadyDebugRouteSlow50US            uint64
	steadyDebugRouteSlow100US           uint64
	steadyDebugRouteSlow500US           uint64
	steadyDebugInnerTotalNS             uint64
	steadyDebugInnerTotalMaxNS          uint64
	steadyDebugInnerTotalSlow50US       uint64
	steadyDebugInnerTotalSlow100US      uint64
	steadyDebugInnerTotalSlow500US      uint64
	steadyDebugInnerRawCalls            uint64
	steadyDebugInnerRawNS               uint64
	steadyDebugInnerRawBeforeNS         uint64
	steadyDebugInnerRawInsideNS         uint64
	steadyDebugInnerRawAfterNS          uint64
	steadyDebugInnerRawMaxNS            uint64
	steadyDebugInnerRawSlow50US         uint64
	steadyDebugInnerRawSlow100US        uint64
	steadyDebugInnerRawSlow500US        uint64
	steadyDebugInnerFallbackCalls       uint64
	steadyDebugInnerFallbackNS          uint64
	steadyDebugInnerFallbackMaxNS       uint64
	steadyDebugFirstWindowReported      bool
	steadyDebugFinalReported            bool
	steadyDebugFirstWindowCount         uint64
	steadyDebugFirstTimingSamples       uint64
	steadyDebugFirstBaseNS              uint64
	steadyDebugFirstBaseResidualNS      uint64
	steadyDebugFirstLocalNS             uint64
	steadyDebugFirstPrepareNS           uint64
	steadyDebugFirstPrepareResidualNS   uint64
	steadyDebugFirstFibNS               uint64
	steadyDebugFirstFibResidualNS       uint64
	steadyDebugFirstInstallMonNS        uint64
	steadyDebugFirstRouteNS             uint64
	steadyDebugFirstRouteResidualNS     uint64
	steadyDebugFirstRouteSlow50US       uint64
	steadyDebugFirstRouteSlow100US      uint64
	steadyDebugFirstRouteSlow500US      uint64
	steadyDebugFirstInnerTotalNS        uint64
	steadyDebugFirstInnerTotalSlow50US  uint64
	steadyDebugFirstInnerTotalSlow100US uint64
	steadyDebugFirstInnerTotalSlow500US uint64
	steadyDebugFirstInnerRawCalls       uint64
	steadyDebugFirstInnerRawNS          uint64
	steadyDebugFirstInnerRawBeforeNS    uint64
	steadyDebugFirstInnerRawInsideNS    uint64
	steadyDebugFirstInnerRawAfterNS     uint64
	steadyDebugFirstInnerRawSlow50US    uint64
	steadyDebugFirstInnerRawSlow100US   uint64
	steadyDebugFirstInnerRawSlow500US   uint64
	steadyDebugFirstInnerFallbackCalls  uint64
	steadyDebugFirstInnerFallbackNS     uint64
}

// BenchConcreteShardHandler is a bench-only concrete wrapper around the
// prepared shard handler, used to measure the cost of bypassing RouteHandler
// interface dispatch in hot paths.
type BenchConcreteShardHandler struct {
	inner *shardPreparedHandler
}

func (m *Manager) NewShardHandler(cookie netns.Cookie, tableID uint32) fpm.RouteHandler {
	return &shardPreparedHandler{
		manager:      m,
		cookie:       cookie,
		tableID:      canonicalTableID(tableID),
		localIfCache: make(map[IfKey]bool),
		preparedAdd:  make(map[shardPreparedRouteKey]*PreparedRouteUpdate),
	}
}

func (m *Manager) newShardPreparedHandler(cookie netns.Cookie, tableID uint32) *shardPreparedHandler {
	return &shardPreparedHandler{
		manager:      m,
		cookie:       cookie,
		tableID:      canonicalTableID(tableID),
		localIfCache: make(map[IfKey]bool),
		preparedAdd:  make(map[shardPreparedRouteKey]*PreparedRouteUpdate),
	}
}

func (m *Manager) NewBenchConcreteShardHandler(cookie netns.Cookie, tableID uint32) *BenchConcreteShardHandler {
	return &BenchConcreteShardHandler{inner: m.newShardPreparedHandler(cookie, tableID)}
}

func (m *Manager) BenchFastPathHits() uint64 {
	return atomic.LoadUint64(&m.benchFastPathHits)
}

func (m *Manager) BenchSlowPathHits() uint64 {
	return atomic.LoadUint64(&m.benchSlowPathHits)
}

func (m *Manager) NewDirectShardFuncs(cookie netns.Cookie, tableID uint32) (func(route.Update) error, func(*route.Update) error) {
	h := m.newShardPreparedHandler(cookie, tableID)
	return h.handleBoundRoute, h.handleBoundRoutePtr
}

func (m *Manager) NewShardRuntime(cookie netns.Cookie, tableID uint32) (fpm.RouteHandler, func(route.Update) error, func(*route.Update) error, func()) {
	h := m.newShardPreparedHandler(cookie, tableID)
	return h, h.handleBoundRoute, h.handleBoundRoutePtr, h.resetRuntime
}

func (m *Manager) HandleRoute(cookie netns.Cookie, update route.Update) error {
	return m.UpdateRoute(cookie, update)
}

func (m *Manager) HandleRoutePtr(cookie netns.Cookie, update *route.Update) error {
	if update == nil {
		return nil
	}
	return m.UpdateRoute(cookie, *update)
}

func (m *Manager) CleanupCookie(cookie netns.Cookie) error {
	return m.ResetCookieState(cookie)
}

func (m *Manager) HasCookieState(cookie netns.Cookie) bool {
	if len(m.ridAlloc.GetRIDsByCookie(cookie)) != 0 {
		return true
	}

	m.ckMu.RLock()
	_, ok := m.cookieIfKeys[cookie]
	_, cookieBound := m.cookie2ridCache[cookie]
	m.ckMu.RUnlock()
	if ok || cookieBound {
		return true
	}

	baseKey := makePreparedBaseKey(cookie)
	m.prepMu.RLock()
	_, ok = m.preparedBase[baseKey]
	m.prepMu.RUnlock()
	return ok
}

func (h *shardPreparedHandler) HandleRoute(cookie netns.Cookie, update route.Update) error {
	return h.manager.updateRouteWithShardState(cookie, update, h)
}

func (h *shardPreparedHandler) HandleRoutePtr(cookie netns.Cookie, update *route.Update) error {
	if update == nil {
		return nil
	}
	return h.manager.updateRouteWithShardState(cookie, *update, h)
}

func (h *shardPreparedHandler) handleBoundRoute(update route.Update) error {
	return h.manager.updateRouteWithShardState(h.cookie, update, h)
}

func (h *shardPreparedHandler) handleBoundRoutePtr(update *route.Update) error {
	if update == nil {
		return nil
	}
	return h.manager.updateRouteWithShardState(h.cookie, *update, h)
}

func (h *BenchConcreteShardHandler) HandleRoute(update route.Update) error {
	return h.inner.manager.updateRouteWithShardState(h.inner.cookie, update, h.inner)
}

func (h *BenchConcreteShardHandler) HandleRoutePtr(update *route.Update) error {
	if update == nil {
		return nil
	}
	return h.inner.manager.updateRouteWithShardState(h.inner.cookie, *update, h.inner)
}

func (h *BenchConcreteShardHandler) InnerMapFD() (int, error) {
	base, _, err := h.inner.getPreparedBase()
	if err != nil {
		return -1, err
	}
	if base.InnerMap == nil {
		return -1, fmt.Errorf("inner map not ready")
	}
	return base.InnerMap.FD(), nil
}

func (h *shardPreparedHandler) getPreparedBase() (preparedRouteBase, bool, error) {
	if h.baseReady && h.base.InnerMap != nil {
		h.lastBaseRIDNS = 0
		h.lastBaseActiveNS = 0
		h.lastBaseInnerNS = 0
		return h.base, true, nil
	}
	// atomic.AddUint64(&h.manager.benchSlowPathHits, 1)

	// PERF: zero-lock fast path - compute locally without Manager locks
	ridStart := time.Now()
	rid := h.manager.ridAlloc.GetOrAllocate(h.cookie, h.tableID)
	ridNS := uint64(time.Since(ridStart))

	innerStart := time.Now()
	h.manager.mu.RLock()
	innerMap := h.manager.innerMaps[rid]
	spec := h.manager.innerMapSpec
	h.manager.mu.RUnlock()

	if innerMap == nil {
		newMap, err := ebpf.NewMap(spec)
		if err != nil {
			return preparedRouteBase{}, false, fmt.Errorf("create inner map: %w", err)
		}

		h.manager.mu.Lock()
		innerMap = h.manager.innerMaps[rid]
		if innerMap == nil {
			fk := FibDirKey{RID: uint32(rid)}
			if err := h.manager.fibDir.Update(fk, uint32(newMap.FD()), ebpf.UpdateAny); err != nil {
				h.manager.mu.Unlock()
				newMap.Close()
				return preparedRouteBase{}, false, fmt.Errorf("update fib_dir: %w", err)
			}
			h.manager.innerMaps[rid] = newMap
			innerMap = newMap
			h.manager.mu.Unlock()
		} else {
			h.manager.mu.Unlock()
			newMap.Close()
		}
	}
	innerNS := uint64(time.Since(innerStart))

	if err := h.manager.ensureCookie2RIDTarget(h.cookie, uint32(rid)); err != nil {
		return preparedRouteBase{}, false, err
	}
	base := preparedRouteBase{RID: rid, InnerMap: innerMap}
	h.base = base
	h.baseReady = true
	h.lastBaseRIDNS = ridNS
	h.lastBaseActiveNS = 0
	h.lastBaseInnerNS = innerNS
	return base, false, nil
}

func (h *shardPreparedHandler) resetRuntime() {
	// #region debug-point A:reset-runtime
	reportRepeatLossDebug("A", "internal/bpf/manager.go:shardPreparedHandler.resetRuntime", "reset shard runtime state", map[string]any{
		"cookie":           h.cookie,
		"table_id":         h.tableID,
		"cookie2rid_ready": h.cookie2ridReady,
		"prepared_add":     len(h.preparedAdd),
		"local_if_cached":  len(h.localIfCache),
		"base_ready":       h.baseReady,
		"last_prep_if":     h.lastPrepIfIndex,
		"last_prep_gw":     h.lastPrepGwU32,
	})
	// #endregion
	h.base = preparedRouteBase{}
	h.baseReady = false
	h.lastBaseRIDNS = 0
	h.lastBaseActiveNS = 0
	h.lastBaseInnerNS = 0
	h.cookie2ridReady = false
	h.cookie2ridTargetRID = 0
	h.localIfCache = make(map[IfKey]bool)
	h.preparedAdd = make(map[shardPreparedRouteKey]*PreparedRouteUpdate)
	h.lastLocalIfIndex = 0
	h.lastLocalIfValue = false
	h.lastLocalIfReady = false
	h.lastLocalIfCacheHit = false
	h.lastPrepIfIndex = 0
	h.lastPrepGwU32 = 0
	h.lastPrep = nil
	h.lastPrepPath = 0
	h.lastCookie2RIDWrite = false
	h.lastCookie2RIDWriteNS = 0
	h.steadyDebugCount = 0
	h.steadyDebugTimingSamples = 0
	h.steadyDebugBaseCacheHit = 0
	h.steadyDebugBaseCacheMiss = 0
	h.steadyDebugLocalCacheHit = 0
	h.steadyDebugLocalCacheMiss = 0
	h.steadyDebugPrepLastHit = 0
	h.steadyDebugPrepMapHit = 0
	h.steadyDebugPrepMiss = 0
	h.steadyDebugCookie2RIDHit = 0
	h.steadyDebugCookie2RIDWrite = 0
	h.steadyDebugBaseNS = 0
	h.steadyDebugBaseRIDNS = 0
	h.steadyDebugBaseInnerNS = 0
	h.steadyDebugBaseResidualNS = 0
	h.steadyDebugLocalNS = 0
	h.steadyDebugPrepareNS = 0
	h.steadyDebugPrepareResidualNS = 0
	h.steadyDebugCookie2RIDWriteNS = 0
	h.steadyDebugFibNS = 0
	h.steadyDebugFibResidualNS = 0
	h.steadyDebugInstallMonNS = 0
	h.steadyDebugRouteNS = 0
	h.steadyDebugRouteResidualNS = 0
	h.steadyDebugRouteMaxNS = 0
	h.steadyDebugRouteSlow50US = 0
	h.steadyDebugRouteSlow100US = 0
	h.steadyDebugRouteSlow500US = 0
	h.steadyDebugInnerTotalNS = 0
	h.steadyDebugInnerTotalMaxNS = 0
	h.steadyDebugInnerTotalSlow50US = 0
	h.steadyDebugInnerTotalSlow100US = 0
	h.steadyDebugInnerTotalSlow500US = 0
	h.steadyDebugInnerRawCalls = 0
	h.steadyDebugInnerRawNS = 0
	h.steadyDebugInnerRawBeforeNS = 0
	h.steadyDebugInnerRawInsideNS = 0
	h.steadyDebugInnerRawAfterNS = 0
	h.steadyDebugInnerRawMaxNS = 0
	h.steadyDebugInnerRawSlow50US = 0
	h.steadyDebugInnerRawSlow100US = 0
	h.steadyDebugInnerRawSlow500US = 0
	h.steadyDebugInnerFallbackCalls = 0
	h.steadyDebugInnerFallbackNS = 0
	h.steadyDebugInnerFallbackMaxNS = 0
	h.steadyDebugFirstWindowReported = false
	h.steadyDebugFinalReported = false
	h.steadyDebugFirstWindowCount = 0
	h.steadyDebugFirstTimingSamples = 0
	h.steadyDebugFirstBaseNS = 0
	h.steadyDebugFirstBaseResidualNS = 0
	h.steadyDebugFirstLocalNS = 0
	h.steadyDebugFirstPrepareNS = 0
	h.steadyDebugFirstPrepareResidualNS = 0
	h.steadyDebugFirstFibNS = 0
	h.steadyDebugFirstFibResidualNS = 0
	h.steadyDebugFirstInstallMonNS = 0
	h.steadyDebugFirstRouteNS = 0
	h.steadyDebugFirstRouteResidualNS = 0
	h.steadyDebugFirstRouteSlow50US = 0
	h.steadyDebugFirstRouteSlow100US = 0
	h.steadyDebugFirstRouteSlow500US = 0
	h.steadyDebugFirstInnerTotalNS = 0
	h.steadyDebugFirstInnerTotalSlow50US = 0
	h.steadyDebugFirstInnerTotalSlow100US = 0
	h.steadyDebugFirstInnerTotalSlow500US = 0
	h.steadyDebugFirstInnerRawCalls = 0
	h.steadyDebugFirstInnerRawNS = 0
	h.steadyDebugFirstInnerRawBeforeNS = 0
	h.steadyDebugFirstInnerRawInsideNS = 0
	h.steadyDebugFirstInnerRawAfterNS = 0
	h.steadyDebugFirstInnerRawSlow50US = 0
	h.steadyDebugFirstInnerRawSlow100US = 0
	h.steadyDebugFirstInnerRawSlow500US = 0
	h.steadyDebugFirstInnerFallbackCalls = 0
	h.steadyDebugFirstInnerFallbackNS = 0
}

func (m *Manager) PrepareRouteReplace(cookie netns.Cookie, tableID uint32, ifindex uint32, gwIP net.IP) (*PreparedRouteUpdate, error) {
	base, err := m.getPreparedRouteBase(cookie, tableID)
	if err != nil {
		return nil, err
	}

	return &PreparedRouteUpdate{
		Cookie:          cookie,
		TableID:         canonicalTableID(tableID),
		RID:             base.RID,
		InnerMap:        base.InnerMap,
		TargetRID:       uint32(base.RID),
		Info:            NewFibInfo(ifindex, gwIP),
		Cookie2RIDReady: true,
	}, nil
}

func (m *Manager) UpdatePreparedRouteReplace(prep *PreparedRouteUpdate, update route.Update) error {
	key := NewFibKey(update.Prefix, update.PrefixLen)

	if !prep.Cookie2RIDReady {
		if err := m.EnsurePreparedCookie2RID(prep); err != nil {
			return err
		}
	}

	if err := m.updateInnerFib(prep.InnerMap, &key, &prep.Info); err != nil {
		return fmt.Errorf("update fib: %w", err)
	}
	if m.installMon != nil {
		m.installMon.RecordKey(uint64(prep.Cookie))
	}
	return nil
}

func (m *Manager) EnsurePreparedCookie2RID(prep *PreparedRouteUpdate) error {
	if prep.Cookie2RIDReady {
		return nil
	}
	if m.disableCookie2RID {
		prep.Cookie2RIDReady = true
		return nil
	}
	if err := m.ensureCookie2RIDTarget(prep.Cookie, prep.TargetRID); err != nil {
		return err
	}
	prep.Cookie2RIDReady = true
	return nil
}

func (m *Manager) writeCookie2RIDTargetTracked(cookie netns.Cookie, targetRID uint32) error {
	if m.disableCookie2RID {
		return nil
	}
	key := NewCookieKey(uint64(cookie))
	var err error
	for i := 0; i < 8; i++ {
		err = m.cookie2rid.Update(key, targetRID, ebpf.UpdateAny)
		if err == nil {
			break
		}
		if errors.Is(err, unix.EDEADLK) {
			time.Sleep(time.Duration(1<<i) * time.Microsecond)
			continue
		}
		break
	}
	if err != nil {
		reportRepeatLossDebug("B", "internal/bpf/manager.go:writeCookie2RIDTargetTracked:error", "canary cookie2rid update failed", map[string]any{
			"cookie":     cookie,
			"target_rid": targetRID,
			"error":      err.Error(),
		})
		return err
	}
	reportRepeatLossDebug("B", "internal/bpf/manager.go:writeCookie2RIDTargetTracked:ok", "canary cookie2rid updated", map[string]any{
		"cookie":     cookie,
		"target_rid": targetRID,
	})
	return nil
}

func (m *Manager) ensureCookie2RIDTarget(cookie netns.Cookie, targetRID uint32) error {
	if m.disableCookie2RID {
		return nil
	}
	m.ckMu.RLock()
	cachedRID, ok := m.cookie2ridCache[cookie]
	m.ckMu.RUnlock()
	if ok && cachedRID == targetRID {
		return nil
	}
	if err := m.writeCookie2RIDTargetTracked(cookie, targetRID); err != nil {
		return err
	}
	m.ckMu.Lock()
	m.cookie2ridCache[cookie] = targetRID
	m.ckMu.Unlock()
	return nil
}

func (m *Manager) BenchmarkUpdateRoutePhases(cookie netns.Cookie, update route.Update) (UpdateRouteBenchStats, error) {
	var stats UpdateRouteBenchStats
	var t0 time.Time

	if update.Family != route.AF_INET {
		return stats, nil
	}
	if update.PrefixLen > 32 {
		return stats, nil
	}
	if update.Prefix.To4() == nil {
		return stats, nil
	}
	nh, ok := update.FirstNextHop()
	if ok && nh.IP != nil && nh.IP.To4() == nil {
		return stats, nil
	}
	if update.Scope == route.RT_SCOPE_HOST {
		return stats, nil
	}
	if update.Scope == route.RT_SCOPE_LINK && !m.allowLinkScope {
		return stats, nil
	}
	if !ok {
		return stats, nil
	}

	totalStart := time.Now()

	t0 = time.Now()
	rid := m.ridAlloc.GetOrAllocate(cookie, canonicalTableID(update.TableID))
	stats.RIDActiveNS += uint64(time.Since(t0))

	t0 = time.Now()
	m.mu.RLock()
	innerMap := m.innerMaps[rid]
	spec := m.innerMapSpec
	m.mu.RUnlock()
	if innerMap == nil {
		newMap, err := ebpf.NewMap(spec)
		if err != nil {
			return stats, fmt.Errorf("create inner map: %w", err)
		}

		m.mu.Lock()
		innerMap = m.innerMaps[rid]
		if innerMap == nil {
			fk := FibDirKey{RID: uint32(rid)}
			if err := m.fibDir.Update(fk, uint32(newMap.FD()), ebpf.UpdateAny); err != nil {
				m.mu.Unlock()
				newMap.Close()
				return stats, fmt.Errorf("update fib_dir: %w", err)
			}
			m.innerMaps[rid] = newMap
			innerMap = newMap
			m.mu.Unlock()
		} else {
			m.mu.Unlock()
			newMap.Close()
		}
	}
	stats.InnerMapNS += uint64(time.Since(t0))

	key := NewFibKey(update.Prefix, update.PrefixLen)
	t0 = time.Now()
	if err := m.ensureCookie2RIDTarget(cookie, uint32(rid)); err != nil {
		return stats, fmt.Errorf("update cookie2rid: %w", err)
	}
	stats.Cookie2RIDNS += uint64(time.Since(t0))

	t0 = time.Now()
	info := NewFibInfo(nh.IfIndex, nh.IP)
	if err := innerMap.Update(&key, &info, ebpf.UpdateAny); err != nil {
		return stats, fmt.Errorf("update fib: %w", err)
	}
	stats.FibUpdateNS += uint64(time.Since(t0))
	stats.TotalNS += uint64(time.Since(totalStart))

	return stats, nil
}

func (m *Manager) getPreparedBaseState(key preparedBaseKey) *preparedBaseState {
	m.prepMu.Lock()
	state := m.preparedState[key]
	if state == nil {
		state = &preparedBaseState{}
		m.preparedState[key] = state
	}
	m.prepMu.Unlock()
	return state
}

func (m *Manager) RIDFor(cookie netns.Cookie, tableID uint32) RID {
	return m.ridAlloc.GetOrAllocate(cookie, canonicalTableID(tableID))
}

func (m *Manager) EnsureCookie2RID(cookie netns.Cookie, tableID uint32) (RID, error) {
	rid := m.ridAlloc.GetOrAllocate(cookie, canonicalTableID(tableID))
	if m.disableCookie2RID {
		return rid, nil
	}
	if err := m.ensureCookie2RIDTarget(cookie, uint32(rid)); err != nil {
		return 0, err
	}
	return rid, nil
}

type GwCount struct {
	GwIP    uint32
	Packets uint64
}

func (m *Manager) GatewayPacketCounts(limit int) ([]GwCount, error) {
	ncpu, err := ebpf.PossibleCPU()
	if err != nil {
		return nil, err
	}
	out := make([]GwCount, 0, 128)
	it := m.gwPkts.Iterate()
	var k uint32
	vals := make([]uint64, ncpu)
	for it.Next(&k, &vals) {
		var sum uint64
		for _, x := range vals {
			sum += x
		}
		out = append(out, GwCount{GwIP: k, Packets: sum})
		vals = make([]uint64, ncpu)
	}
	if err := it.Err(); err != nil {
		return nil, err
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Packets > out[j].Packets })
	if limit > 0 && limit < len(out) {
		out = out[:limit]
	}
	return out, nil
}

func (m *Manager) trackIfKey(cookie netns.Cookie, ifkey IfKey) {
	m.ckMu.Lock()
	defer m.ckMu.Unlock()

	keys, ok := m.cookieIfKeys[cookie]
	if !ok {
		keys = make(map[IfKey]struct{}, 4)
		m.cookieIfKeys[cookie] = keys
	}
	keys[ifkey] = struct{}{}
}

// GetStats returns manager statistics.
func (m *Manager) GetStats() ManagerStats {
	m.mu.RLock()
	defer m.mu.RUnlock()

	return ManagerStats{
		RIDStats:      m.ridAlloc.Stats(),
		InnerMapCount: len(m.innerMaps),
	}
}

// ManagerStats holds statistics.
type ManagerStats struct {
	RIDStats      RIDAllocatorStats
	InnerMapCount int
}

func (s ManagerStats) String() string {
	return fmt.Sprintf("InnerMaps=%d, %s", s.InnerMapCount, s.RIDStats)
}

func isNotFoundError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, unix.ENOENT) {
		return true
	}
	return strings.Contains(err.Error(), "key does not exist")
}

// EnsurePinPath ensures the pin path directory exists.
func EnsurePinPath(path string) error {
	return os.MkdirAll(path, 0755)
}

type FibRouterStat struct {
	Cookie netns.Cookie
	RID    RID
	Count  int
}

func (m *Manager) FibRouterStats() []FibRouterStat {
	m.mu.RLock()
	snap := make(map[RID]*ebpf.Map, len(m.innerMaps))
	for rid, innerMap := range m.innerMaps {
		snap[rid] = innerMap
	}
	m.mu.RUnlock()
	out := make([]FibRouterStat, 0, len(snap))
	for rid, innerMap := range snap {
		if innerMap == nil {
			continue
		}
		var k FibKey
		var v FibInfo
		it := innerMap.Iterate()
		c := 0
		for it.Next(&k, &v) {
			c++
		}
		key, _ := m.ridAlloc.GetKey(rid)
		out = append(out, FibRouterStat{
			Cookie: key.Cookie,
			RID:    rid,
			Count:  c,
		})
	}
	return out
}

type MapUsage struct {
	Cookie2RIDCurrent int
	Cookie2RIDMax     uint32
	FibDirCurrent     int
	FibDirMax         uint32
}

func (m *Manager) MapUsage() MapUsage {
	u := MapUsage{}
	if m.cookie2rid != nil {
		if info, err := m.cookie2rid.Info(); err == nil {
			u.Cookie2RIDMax = info.MaxEntries
		}
		var k CookieKey
		var v uint32
		it := m.cookie2rid.Iterate()
		for it.Next(&k, &v) {
			u.Cookie2RIDCurrent++
		}
	}
	if m.fibDir != nil {
		if info, err := m.fibDir.Info(); err == nil {
			u.FibDirMax = info.MaxEntries
		}
		var k FibDirKey
		var fd uint32
		it := m.fibDir.Iterate()
		for it.Next(&k, &fd) {
			u.FibDirCurrent++
		}
	}
	return u
}
