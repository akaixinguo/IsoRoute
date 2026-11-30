package bpf

import (
	"context"
	"fmt"
	"runtime"
	"sync/atomic"
	"time"
)

type InstallWindowMonitorConfig struct {
	IdleThreshold  time.Duration
	PrintEvery     time.Duration
	AutoResetAfter time.Duration
}

type installWindowStripe struct {
	firstNs atomic.Int64
	lastNs  atomic.Int64
	count   atomic.Int64
	_       [40]byte
}

type InstallWindowMonitor struct {
	done     atomic.Int32
	doneAtNs atomic.Int64
	start    atomic.Value

	idleThreshold  time.Duration
	printEvery     time.Duration
	autoResetAfter time.Duration
	stripes        []installWindowStripe
	stripeMask     uint64
}

func NewInstallWindowMonitor(cfg InstallWindowMonitorConfig) *InstallWindowMonitor {
	idle := cfg.IdleThreshold
	if idle <= 0 {
		idle = 5 * time.Second
	}
	every := cfg.PrintEvery
	if every <= 0 {
		every = time.Second
	}
	m := &InstallWindowMonitor{
		idleThreshold:  idle,
		printEvery:     every,
		autoResetAfter: cfg.AutoResetAfter,
	}
	m.initStripes()
	m.start.Store(time.Now())
	return m
}

func (m *InstallWindowMonitor) initStripes() {
	n := runtime.GOMAXPROCS(0) * 4
	if n < 16 {
		n = 16
	}
	size := 1
	for size < n {
		size <<= 1
	}
	m.stripes = make([]installWindowStripe, size)
	m.stripeMask = uint64(size - 1)
}

func (m *InstallWindowMonitor) Reset() {
	for i := range m.stripes {
		m.stripes[i].firstNs.Store(0)
		m.stripes[i].lastNs.Store(0)
		m.stripes[i].count.Store(0)
	}
	m.done.Store(0)
	m.doneAtNs.Store(0)
	m.start.Store(time.Now())
}

func (m *InstallWindowMonitor) Record() {
	m.RecordKey(0)
}

func (m *InstallWindowMonitor) RecordKey(key uint64) {
	if m.done.Load() != 0 {
		return
	}
	start := m.start.Load().(time.Time)
	now := time.Since(start).Nanoseconds()
	if now <= 0 {
		now = 1
	}
	stripe := &m.stripes[key&m.stripeMask]
	if stripe.count.Load() == 0 {
		stripe.firstNs.CompareAndSwap(0, now)
	}
	stripe.lastNs.Store(now)
	stripe.count.Add(1)
}

type InstallWindowSnapshot struct {
	Count    int64
	FirstNs  int64
	LastNs   int64
	WindowMs int64
	IdleMs   int64
	Done     bool
}

func (m *InstallWindowMonitor) Snapshot() InstallWindowSnapshot {
	start := m.start.Load().(time.Time)
	now := time.Since(start).Nanoseconds()
	var first int64
	var last int64
	var count int64
	for i := range m.stripes {
		stripe := &m.stripes[i]
		scount := stripe.count.Load()
		if scount == 0 {
			continue
		}
		sfirst := stripe.firstNs.Load()
		slast := stripe.lastNs.Load()
		count += scount
		if first == 0 || (sfirst > 0 && sfirst < first) {
			first = sfirst
		}
		if slast > last {
			last = slast
		}
	}
	var windowMs int64
	if first > 0 && last >= first {
		windowMs = (last - first) / 1_000_000
	}
	var idleMs int64
	if last > 0 && now >= last {
		idleMs = (now - last) / 1_000_000
	}
	return InstallWindowSnapshot{
		Count:    count,
		FirstNs:  first,
		LastNs:   last,
		WindowMs: windowMs,
		IdleMs:   idleMs,
		Done:     m.done.Load() != 0,
	}
}

func (m *InstallWindowMonitor) Run(ctx context.Context) {
	t := time.NewTicker(m.printEvery)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if m.done.Load() != 0 {
				if m.autoResetAfter > 0 {
					start := m.start.Load().(time.Time)
					now := time.Since(start).Nanoseconds()
					doneAt := m.doneAtNs.Load()
					if doneAt > 0 && time.Duration(now-doneAt) >= m.autoResetAfter {
						m.Reset()
					}
				}
				continue
			}
			s := m.Snapshot()
			if s.Count <= 0 {
				continue
			}
			fmt.Printf("routes=%d window=%dms idle=%dms\n", s.Count, s.WindowMs, s.IdleMs)
			if time.Duration(s.IdleMs)*time.Millisecond > m.idleThreshold {
				if m.done.CompareAndSwap(0, 1) {
					m.doneAtNs.Store(s.LastNs)
					fmt.Printf("FINAL routes=%d window_ms=%d\n", s.Count, s.WindowMs)
				}
			}
		}
	}
}
