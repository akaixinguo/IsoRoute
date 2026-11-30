// Package bpf provides eBPF map management for the FPM agent.
package bpf

import (
	"encoding/binary"
	"net"
)

// RID is a route instance ID for one container routing instance.
type RID uint32

type FibDirKey struct {
	RID uint32
}

// CookieKey is the key for cookie2rid map.
// Must match struct cookie_key in router.bpf.c:
//
//	     struct cookie_key {
//		    __u64 cookie;
//		};
type CookieKey struct {
	Cookie uint64
}

// IfKey is still used by user-space local interface caches.
type IfKey struct {
	Cookie  uint64
	IfIndex uint32
	Pad     uint32
}

// FibKey is the key for inner FIB map (LPM trie).
// Must match struct fib_key in router.bpf.c:
//
//	struct fib_key {
//	    __u32 prefixlen;
//	    __u32 addr;
//	};
type FibKey struct {
	PrefixLen uint32
	Addr      uint32 // network byte order
}

// FibInfo is the value for inner FIB map.
// Must match struct fib_info in router.bpf.c:
//
//	struct fib_info {
//	    __u32 ifindex;
//	    __u32 gw_ip;
//	    __u64 packets;
//	};
type FibInfo struct {
	IfIndex uint32
	GwIP    uint32 // network byte order
	Packets uint64
}

// NewCookieKey creates a CookieKey from cookie.
func NewCookieKey(cookie uint64) CookieKey {
	return CookieKey{Cookie: cookie}
}

// NewIfKey creates an IfKey from cookie and ifindex.
func NewIfKey(cookie uint64, ifindex uint32) IfKey {
	return IfKey{
		Cookie:  cookie,
		IfIndex: ifindex,
		Pad:     0,
	}
}

// IPToMapU32 converts net.IP to uint32 for map storage (little-endian).
func IPToMapU32(ip net.IP) uint32 {
	ip4 := ip.To4()
	if ip4 == nil {
		return 0
	}
	// 关键：用 LittleEndian，让写入 map 时（native little）字节保持为 ip4 原样
	return binary.LittleEndian.Uint32(ip4)
}

// NewFibKey creates a FibKey from prefix and length.
func NewFibKey(prefix net.IP, prefixLen uint8) FibKey {
	return FibKey{
		PrefixLen: uint32(prefixLen),
		Addr:      IPToMapU32(prefix),
	}
}

// NewFibInfo creates a FibInfo from next hop info.
func NewFibInfo(ifindex uint32, gateway net.IP) FibInfo {
	return FibInfo{
		IfIndex: ifindex,
		GwIP:    IPToMapU32(gateway),
		Packets: 0,
	}
}

// IPFromUint32 converts a uint32 (network byte order) to net.IP.
func IPFromUint32(addr uint32) net.IP {
	ip := make(net.IP, 4)
	binary.LittleEndian.PutUint32(ip, addr)
	return ip
}

// Size constants (must match C struct sizes)
const (
	CookieKeySize = 8
	IfKeySize     = 16 // 8 + 4 + 4
	FibDirKeySize = 4
	FibKeySize    = 8  // 4 + 4
	FibInfoSize   = 16 // 4 + 4 + 8
)
