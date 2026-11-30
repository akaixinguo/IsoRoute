// Package route provides route update types and utilities.
package route

import (
	"fmt"
	"net"
)

// Op represents a route operation type.
type Op int

const (
	OpAdd Op = iota
	OpDelete
	OpReplace
)

func (o Op) String() string {
	switch o {
	case OpAdd:
		return "ADD"
	case OpDelete:
		return "DELETE"
	case OpReplace:
		return "REPLACE"
	default:
		return fmt.Sprintf("UNKNOWN(%d)", o)
	}
}

// Netlink route protocol constants.
const (
	RTPROT_UNSPEC   = 0
	RTPROT_REDIRECT = 1
	RTPROT_KERNEL   = 2
	RTPROT_BOOT     = 3
	RTPROT_STATIC   = 4
	RTPROT_GATED    = 8
	RTPROT_RA       = 9
	RTPROT_MRT      = 10
	RTPROT_ZEBRA    = 11
	RTPROT_BIRD     = 12
	RTPROT_DNROUTED = 13
	RTPROT_XORP     = 14
	RTPROT_NTK      = 15
	RTPROT_DHCP     = 16
	RTPROT_MROUTED  = 17
	RTPROT_BABEL    = 42
	RTPROT_BGP      = 186
	RTPROT_ISIS     = 187
	RTPROT_OSPF     = 188
	RTPROT_RIP      = 189
	RTPROT_EIGRP    = 192

	// FRR specific protocols
	RTPROT_FRR = 196 // FRR 统一使用的协议号
)

// ProtocolName returns a human-readable name for a route protocol.
func ProtocolName(proto int) string {
	names := map[int]string{
		RTPROT_UNSPEC:   "unspec",
		RTPROT_REDIRECT: "redirect",
		RTPROT_KERNEL:   "kernel",
		RTPROT_BOOT:     "boot",
		RTPROT_STATIC:   "static",
		RTPROT_ZEBRA:    "zebra",
		RTPROT_BGP:      "bgp",
		RTPROT_ISIS:     "isis",
		RTPROT_OSPF:     "ospf",
		RTPROT_RIP:      "rip",
		RTPROT_EIGRP:    "eigrp",
		RTPROT_FRR:      "frr", // 添加 FRR
	}
	if name, ok := names[proto]; ok {
		return name
	}
	return fmt.Sprintf("proto(%d)", proto)
}

// Netlink route scope constants.
const (
	RT_SCOPE_UNIVERSE = 0
	RT_SCOPE_SITE     = 200
	RT_SCOPE_LINK     = 253
	RT_SCOPE_HOST     = 254
	RT_SCOPE_NOWHERE  = 255
)

// ScopeName returns a human-readable name for a route scope.
func ScopeName(scope int) string {
	names := map[int]string{
		RT_SCOPE_UNIVERSE: "universe",
		RT_SCOPE_SITE:     "site",
		RT_SCOPE_LINK:     "link",
		RT_SCOPE_HOST:     "host",
		RT_SCOPE_NOWHERE:  "nowhere",
	}
	if name, ok := names[scope]; ok {
		return name
	}
	return fmt.Sprintf("scope(%d)", scope)
}

// Address family constants.
const (
	AF_INET  = 2
	AF_INET6 = 10
)

// Update represents a route update from FPM.
type Update struct {
	// Op is the operation type (add, delete, replace).
	Op Op

	// Family is the address family (AF_INET or AF_INET6).
	Family int

	// TableID is the routing table ID from the FPM message.
	TableID uint32

	// Protocol is the route protocol (RTPROT_*).
	Protocol int

	// Scope is the route scope (RT_SCOPE_*).
	Scope int

	// Prefix is the destination prefix.
	Prefix net.IP

	// PrefixLen is the prefix length in bits.
	PrefixLen uint8

	// NextHops contains the next hop information.
	NextHops []NextHop

	primaryNextHop    NextHop
	hasPrimaryNextHop bool

	// Priority is the route metric/priority.
	Priority uint32
}

// NextHop represents a route next hop.
type NextHop struct {
	// IP is the next hop IP address. May be nil for directly connected routes.
	IP net.IP

	// IfIndex is the output interface index.
	IfIndex uint32

	// Weight is the next hop weight for ECMP.
	Weight uint32
}

func (u *Update) NextHopCount() int {
	if len(u.NextHops) > 0 {
		return len(u.NextHops)
	}
	if u.hasPrimaryNextHop {
		return 1
	}
	return 0
}

func (u *Update) FirstNextHop() (NextHop, bool) {
	if len(u.NextHops) > 0 {
		return u.NextHops[0], true
	}
	if u.hasPrimaryNextHop {
		return u.primaryNextHop, true
	}
	return NextHop{}, false
}

func (u *Update) MutableFirstNextHop() *NextHop {
	if len(u.NextHops) > 0 {
		return &u.NextHops[0]
	}
	u.hasPrimaryNextHop = true
	return &u.primaryNextHop
}

func (u *Update) AppendNextHop(nh NextHop) {
	if len(u.NextHops) == 0 && u.hasPrimaryNextHop {
		u.NextHops = append(u.NextHops, u.primaryNextHop)
		u.hasPrimaryNextHop = false
	}
	if len(u.NextHops) == 0 && !u.hasPrimaryNextHop {
		u.primaryNextHop = nh
		u.hasPrimaryNextHop = true
		return
	}
	u.NextHops = append(u.NextHops, nh)
}

// String returns a human-readable representation of the update.
func (u *Update) String() string {
	family := "inet"
	if u.Family == AF_INET6 {
		family = "inet6"
	}

	prefix := fmt.Sprintf("%s/%d", u.Prefix, u.PrefixLen)

	var nhStr string
	if nh, ok := u.FirstNextHop(); ok {
		if nh.IP != nil {
			nhStr = fmt.Sprintf("via %s dev %d", nh.IP, nh.IfIndex)
		} else {
			nhStr = fmt.Sprintf("dev %d", nh.IfIndex)
		}
	}

	return fmt.Sprintf("%s %s %s table %d proto %s scope %s %s",
		u.Op, family, prefix, u.TableID,
		ProtocolName(u.Protocol), ScopeName(u.Scope), nhStr)
}

// IsIPv4 returns true if this is an IPv4 route.
func (u *Update) IsIPv4() bool {
	return u.Family == AF_INET
}

// IsIPv6 returns true if this is an IPv6 route.
func (u *Update) IsIPv6() bool {
	return u.Family == AF_INET6
}

// IsDefault returns true if this is a default route.
func (u *Update) IsDefault() bool {
	return u.PrefixLen == 0
}

// PrefixString returns the prefix in CIDR notation.
func (u *Update) PrefixString() string {
	return fmt.Sprintf("%s/%d", u.Prefix, u.PrefixLen)
}
