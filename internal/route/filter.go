package route

import (
	"net"
)

type prefixMatcher struct {
	family int
	ones   uint8
	size   int
	mask   [16]byte
	net    [16]byte
}

func newPrefixMatcher(prefix *net.IPNet) (prefixMatcher, bool) {
	if prefix == nil {
		return prefixMatcher{}, false
	}
	ones, _ := prefix.Mask.Size()
	if ip4 := prefix.IP.To4(); ip4 != nil {
		var m prefixMatcher
		m.family = AF_INET
		m.ones = uint8(ones)
		m.size = net.IPv4len
		copy(m.net[:], ip4)
		mask := prefix.Mask
		if len(mask) >= net.IPv4len {
			copy(m.mask[:], mask[len(mask)-net.IPv4len:])
		}
		return m, true
	}
	if ip16 := prefix.IP.To16(); ip16 != nil {
		var m prefixMatcher
		m.family = AF_INET6
		m.ones = uint8(ones)
		m.size = net.IPv6len
		copy(m.net[:], ip16)
		copy(m.mask[:], prefix.Mask)
		return m, true
	}
	return prefixMatcher{}, false
}

func (m prefixMatcher) contains(prefix net.IP, prefixLen uint8, family int) bool {
	if family != m.family || prefixLen < m.ones {
		return false
	}
	var ip net.IP
	switch m.family {
	case AF_INET:
		if len(prefix) == net.IPv4len {
			ip = prefix
		} else {
			ip = prefix.To4()
		}
	case AF_INET6:
		if len(prefix) == net.IPv6len {
			ip = prefix
		} else {
			ip = prefix.To16()
		}
	default:
		return false
	}
	if len(ip) < m.size {
		return false
	}
	for i := 0; i < m.size; i++ {
		if ip[i]&m.mask[i] != m.net[i] {
			return false
		}
	}
	return true
}

type defaultFilter struct {
	denyPrefixes []prefixMatcher
}

func (f *defaultFilter) Allow(u Update) bool {
	if u.Scope == RT_SCOPE_HOST {
		return false
	}
	for i := range f.denyPrefixes {
		if f.denyPrefixes[i].contains(u.Prefix, u.PrefixLen, u.Family) {
			return false
		}
	}
	return true
}

// Filter decides whether a route should be installed in eBPF.
type Filter interface {
	// Allow returns true if the route should be installed.
	Allow(update Update) bool
}

// FilterFunc is a function that implements Filter.
type FilterFunc func(Update) bool

// Allow implements Filter.
func (f FilterFunc) Allow(update Update) bool {
	return f(update)
}

// AllowAll returns a filter that allows all routes.
func AllowAll() Filter {
	return FilterFunc(func(u Update) bool {
		return true
	})
}

// DenyAll returns a filter that denies all routes.
func DenyAll() Filter {
	return FilterFunc(func(u Update) bool {
		return false
	})
}

// DenyPrefix returns a filter that denies routes matching specific prefixes.
// A route is denied if its prefix is contained within any of the given networks.
func DenyPrefix(prefixes ...*net.IPNet) Filter {
	return FilterFunc(func(u Update) bool {
		for _, p := range prefixes {
			if p == nil {
				continue
			}
			// 检查路由前缀是否在拒绝列表中
			if p.Contains(u.Prefix) {
				ones, _ := p.Mask.Size()
				if ones <= int(u.PrefixLen) {
					return false // 拒绝
				}
			}
		}
		return true // 允许
	})
}

// AllowPrefix returns a filter that only allows routes matching specific prefixes.
func AllowPrefix(prefixes ...*net.IPNet) Filter {
	return FilterFunc(func(u Update) bool {
		for _, p := range prefixes {
			if p == nil {
				continue
			}
			if p.Contains(u.Prefix) {
				ones, _ := p.Mask.Size()
				if ones <= int(u.PrefixLen) {
					return true // 允许
				}
			}
		}
		return false // 拒绝
	})
}

// DenyProtocol returns a filter that denies routes with specific protocols.
func DenyProtocol(protocols ...int) Filter {
	protoSet := make(map[int]bool)
	for _, p := range protocols {
		protoSet[p] = true
	}
	return FilterFunc(func(u Update) bool {
		return !protoSet[u.Protocol]
	})
}

// AllowProtocol returns a filter that only allows routes with specific protocols.
func AllowProtocol(protocols ...int) Filter {
	protoSet := make(map[int]bool)
	for _, p := range protocols {
		protoSet[p] = true
	}
	return FilterFunc(func(u Update) bool {
		return protoSet[u.Protocol]
	})
}

// DenyScope returns a filter that denies routes with specific scopes.
func DenyScope(scopes ...int) Filter {
	scopeSet := make(map[int]bool)
	for _, s := range scopes {
		scopeSet[s] = true
	}
	return FilterFunc(func(u Update) bool {
		return !scopeSet[u.Scope]
	})
}

// AllowScope returns a filter that only allows routes with specific scopes.
func AllowScope(scopes ...int) Filter {
	scopeSet := make(map[int]bool)
	for _, s := range scopes {
		scopeSet[s] = true
	}
	return FilterFunc(func(u Update) bool {
		return scopeSet[u.Scope]
	})
}

// DenyTableID returns a filter that denies routes from specific table IDs.
func DenyTableID(tables ...uint32) Filter {
	tableSet := make(map[uint32]bool)
	for _, t := range tables {
		tableSet[t] = true
	}
	return FilterFunc(func(u Update) bool {
		return !tableSet[u.TableID]
	})
}

// AllowTableID returns a filter that only allows routes from specific table IDs.
func AllowTableID(tables ...uint32) Filter {
	tableSet := make(map[uint32]bool)
	for _, t := range tables {
		tableSet[t] = true
	}
	return FilterFunc(func(u Update) bool {
		return tableSet[u.TableID]
	})
}

// DenyIfIndex returns a filter that denies routes with specific output interfaces.
func DenyIfIndex(ifindexes ...uint32) Filter {
	ifSet := make(map[uint32]bool)
	for _, i := range ifindexes {
		ifSet[i] = true
	}
	return FilterFunc(func(u Update) bool {
		if len(u.NextHops) > 0 {
			for _, nh := range u.NextHops {
				if ifSet[nh.IfIndex] {
					return false
				}
			}
			return true
		}
		if nh, ok := u.FirstNextHop(); ok && ifSet[nh.IfIndex] {
			return false
		}
		return true
	})
}

// DenyDefault returns a filter that denies default routes (0.0.0.0/0 or ::/0).
func DenyDefault() Filter {
	return FilterFunc(func(u Update) bool {
		return !u.IsDefault()
	})
}

// AllowDefault returns a filter that only allows default routes.
func AllowDefault() Filter {
	return FilterFunc(func(u Update) bool {
		return u.IsDefault()
	})
}

// Chain combines multiple filters with AND logic.
// A route is allowed only if all filters allow it.
func Chain(filters ...Filter) Filter {
	return FilterFunc(func(u Update) bool {
		for _, f := range filters {
			if !f.Allow(u) {
				return false
			}
		}
		return true
	})
}

// Any combines multiple filters with OR logic.
// A route is allowed if any filter allows it.
func Any(filters ...Filter) Filter {
	return FilterFunc(func(u Update) bool {
		for _, f := range filters {
			if f.Allow(u) {
				return true
			}
		}
		return false
	})
}

// Not returns a filter that inverts another filter.
func Not(f Filter) Filter {
	return FilterFunc(func(u Update) bool {
		return !f.Allow(u)
	})
}

// MustParseCIDR parses a CIDR string and panics on error.
// Useful for static configuration.
func MustParseCIDR(s string) *net.IPNet {
	_, n, err := net.ParseCIDR(s)
	if err != nil {
		panic(err)
	}
	return n
}

// DefaultFilter returns a recommended filter for typical use cases.
// It denies:
// - Management network prefixes
// - Host and link scope routes
// - Loopback prefixes
func DefaultFilter(mgmtNetworks ...*net.IPNet) Filter {
	// 始终排除的前缀
	denyPrefixes := []*net.IPNet{
		MustParseCIDR("127.0.0.0/8"),    // IPv4 loopback
		MustParseCIDR("::1/128"),        // IPv6 loopback
		MustParseCIDR("fe80::/10"),      // IPv6 link-local
		MustParseCIDR("169.254.0.0/16"), // IPv4 link-local
	}
	denyPrefixes = append(denyPrefixes, mgmtNetworks...)

	matchers := make([]prefixMatcher, 0, len(denyPrefixes))
	for _, prefix := range denyPrefixes {
		if m, ok := newPrefixMatcher(prefix); ok {
			matchers = append(matchers, m)
		}
	}
	return &defaultFilter{denyPrefixes: matchers}
}
