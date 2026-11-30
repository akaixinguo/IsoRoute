package bpf

import (
	"fmt"
	"sync"

	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

// RIDKey uniquely identifies a routing instance.
// The redesigned model is one router/table per container, so only Cookie
// participates in identity. TableID is kept in the API surface for
// compatibility with existing callers and admin endpoints.
type RIDKey struct {
	Cookie netns.Cookie
}

// RIDAllocator manages RID allocation per netns cookie.
type RIDAllocator struct {
	mu sync.RWMutex

	// Next RID to allocate (starts from 1, 0 is reserved)
	nextRID RID

	// Forward mapping: cookie -> RID
	ridMap map[RIDKey]RID

	// Reverse mapping: RID -> cookie
	reverseMap map[RID]RIDKey

	// Cookie to RIDs mapping (for cleanup when container stops)
	cookieRIDs map[netns.Cookie][]RID
}

// NewRIDAllocator creates a new RID allocator.
func NewRIDAllocator() *RIDAllocator {
	return &RIDAllocator{
		nextRID:    1,
		ridMap:     make(map[RIDKey]RID),
		reverseMap: make(map[RID]RIDKey),
		cookieRIDs: make(map[netns.Cookie][]RID),
	}
}

func canonicalRIDKey(cookie netns.Cookie) RIDKey {
	return RIDKey{Cookie: cookie}
}

// GetOrAllocate returns an existing RID or allocates a new one.
func (a *RIDAllocator) GetOrAllocate(cookie netns.Cookie, tableID uint32) RID {
	key := canonicalRIDKey(cookie)

	// Fast path
	a.mu.RLock()
	if rid, ok := a.ridMap[key]; ok {
		a.mu.RUnlock()
		return rid
	}
	a.mu.RUnlock()

	// Slow path
	a.mu.Lock()
	defer a.mu.Unlock()

	// Double check
	if rid, ok := a.ridMap[key]; ok {
		return rid
	}

	rid := a.nextRID
	a.nextRID++

	a.ridMap[key] = rid
	a.reverseMap[rid] = key
	a.cookieRIDs[cookie] = append(a.cookieRIDs[cookie], rid)

	// Debug log for RID allocation
	// if rid <= 300 || rid > 65000 {
	// 	// Log early allocations and wraparounds
	// 	println("RID allocated:", rid, "cookie:", cookie, "nextRID:", a.nextRID)
	// }

	return rid
}

// Lookup returns the RID for a given cookie, or 0 if not found.
func (a *RIDAllocator) Lookup(cookie netns.Cookie, tableID uint32) (RID, bool) {
	key := canonicalRIDKey(cookie)

	a.mu.RLock()
	defer a.mu.RUnlock()

	rid, ok := a.ridMap[key]
	return rid, ok
}

// GetKey returns the (cookie, table_id) for a given RID.
func (a *RIDAllocator) GetKey(rid RID) (RIDKey, bool) {
	a.mu.RLock()
	defer a.mu.RUnlock()

	key, ok := a.reverseMap[rid]
	return key, ok
}

// GetRIDsByCookie returns all RIDs associated with a netns cookie.
func (a *RIDAllocator) GetRIDsByCookie(cookie netns.Cookie) []RID {
	a.mu.RLock()
	defer a.mu.RUnlock()

	rids := a.cookieRIDs[cookie]
	if rids == nil {
		return nil
	}

	result := make([]RID, len(rids))
	copy(result, rids)
	return result
}

// ReleaseByCookie releases all RIDs associated with a netns cookie.
func (a *RIDAllocator) ReleaseByCookie(cookie netns.Cookie) []RID {
	a.mu.Lock()
	defer a.mu.Unlock()

	rids := a.cookieRIDs[cookie]
	if rids == nil {
		return nil
	}

	for _, rid := range rids {
		if key, ok := a.reverseMap[rid]; ok {
			delete(a.ridMap, key)
			delete(a.reverseMap, rid)
		}
	}

	delete(a.cookieRIDs, cookie)
	return rids
}

// Stats returns allocator statistics.
func (a *RIDAllocator) Stats() RIDAllocatorStats {
	a.mu.RLock()
	defer a.mu.RUnlock()

	return RIDAllocatorStats{
		TotalRIDs:    len(a.ridMap),
		TotalCookies: len(a.cookieRIDs),
		NextRID:      uint32(a.nextRID),
	}
}

// RIDAllocatorStats holds statistics.
type RIDAllocatorStats struct {
	TotalRIDs    int
	TotalCookies int
	NextRID      uint32
}

func (s RIDAllocatorStats) String() string {
	return fmt.Sprintf("RIDs=%d, Cookies=%d, NextRID=%d",
		s.TotalRIDs, s.TotalCookies, s.NextRID)
}
