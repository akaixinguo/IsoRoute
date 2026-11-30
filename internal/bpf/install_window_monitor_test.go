package bpf

import (
	"testing"
	"time"
)

func TestInstallWindowMonitorSnapshotAggregatesStripes(t *testing.T) {
	mon := NewInstallWindowMonitor(InstallWindowMonitorConfig{
		IdleThreshold: 5 * time.Second,
		PrintEvery:    time.Second,
	})

	mon.RecordKey(1)
	time.Sleep(2 * time.Millisecond)
	mon.RecordKey(17)
	mon.RecordKey(33)

	snap := mon.Snapshot()
	if snap.Count != 3 {
		t.Fatalf("expected count 3, got %d", snap.Count)
	}
	if snap.FirstNs <= 0 {
		t.Fatalf("expected positive first timestamp, got %d", snap.FirstNs)
	}
	if snap.LastNs < snap.FirstNs {
		t.Fatalf("expected last >= first, got first=%d last=%d", snap.FirstNs, snap.LastNs)
	}
	if snap.WindowMs < 0 {
		t.Fatalf("expected non-negative window, got %d", snap.WindowMs)
	}
}

func TestInstallWindowMonitorResetClearsAllStripes(t *testing.T) {
	mon := NewInstallWindowMonitor(InstallWindowMonitorConfig{})
	mon.RecordKey(3)
	mon.RecordKey(7)

	mon.Reset()
	snap := mon.Snapshot()
	if snap.Count != 0 {
		t.Fatalf("expected count reset to 0, got %d", snap.Count)
	}
	if snap.FirstNs != 0 || snap.LastNs != 0 {
		t.Fatalf("expected timestamps reset to 0, got first=%d last=%d", snap.FirstNs, snap.LastNs)
	}
	if snap.Done {
		t.Fatalf("expected done reset to false")
	}
}
