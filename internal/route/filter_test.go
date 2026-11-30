package route

import (
	"net"
	"testing"
)

func TestAllowAll(t *testing.T) {
	f := AllowAll()

	u := Update{
		Op:        OpAdd,
		Family:    AF_INET,
		Prefix:    net.ParseIP("10.0.0.0"),
		PrefixLen: 24,
	}

	if !f.Allow(u) {
		t.Error("AllowAll should allow all routes")
	}
}

func TestDenyAll(t *testing.T) {
	f := DenyAll()

	u := Update{
		Op:        OpAdd,
		Family:    AF_INET,
		Prefix:    net.ParseIP("10.0.0.0"),
		PrefixLen: 24,
	}

	if f.Allow(u) {
		t.Error("DenyAll should deny all routes")
	}
}

func TestDenyPrefix(t *testing.T) {
	mgmtNet := MustParseCIDR("10.255.0.0/24")
	f := DenyPrefix(mgmtNet)

	tests := []struct {
		name   string
		prefix string
		len    uint8
		want   bool
	}{
		{"mgmt exact", "10.255.0.0", 24, false},
		{"mgmt host", "10.255.0.1", 32, false},
		{"mgmt subnet", "10.255.0.0", 25, false},
		{"other net", "10.0.0.0", 24, true},
		{"other host", "192.168.1.1", 32, true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{
				Prefix:    net.ParseIP(tt.prefix),
				PrefixLen: tt.len,
			}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(%s/%d) = %v, want %v", tt.prefix, tt.len, got, tt.want)
			}
		})
	}
}

func TestDenyScope(t *testing.T) {
	f := DenyScope(RT_SCOPE_HOST, RT_SCOPE_LINK)

	tests := []struct {
		name  string
		scope int
		want  bool
	}{
		{"universe", RT_SCOPE_UNIVERSE, true},
		{"site", RT_SCOPE_SITE, true},
		{"link", RT_SCOPE_LINK, false},
		{"host", RT_SCOPE_HOST, false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{Scope: tt.scope}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(scope=%s) = %v, want %v", ScopeName(tt.scope), got, tt.want)
			}
		})
	}
}

func TestDenyProtocol(t *testing.T) {
	f := DenyProtocol(RTPROT_KERNEL)

	tests := []struct {
		name  string
		proto int
		want  bool
	}{
		{"kernel", RTPROT_KERNEL, false},
		{"static", RTPROT_STATIC, true},
		{"bgp", RTPROT_BGP, true},
		{"ospf", RTPROT_OSPF, true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{Protocol: tt.proto}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(proto=%s) = %v, want %v", ProtocolName(tt.proto), got, tt.want)
			}
		})
	}
}

func TestAllowProtocol(t *testing.T) {
	f := AllowProtocol(RTPROT_BGP, RTPROT_OSPF, RTPROT_STATIC)

	tests := []struct {
		name  string
		proto int
		want  bool
	}{
		{"kernel", RTPROT_KERNEL, false},
		{"static", RTPROT_STATIC, true},
		{"bgp", RTPROT_BGP, true},
		{"ospf", RTPROT_OSPF, true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{Protocol: tt.proto}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(proto=%s) = %v, want %v", ProtocolName(tt.proto), got, tt.want)
			}
		})
	}
}

func TestChain(t *testing.T) {
	mgmtNet := MustParseCIDR("10.255.0.0/16")

	f := Chain(
		DenyPrefix(mgmtNet),
		DenyScope(RT_SCOPE_HOST, RT_SCOPE_LINK),
	)

	tests := []struct {
		name   string
		prefix string
		len    uint8
		scope  int
		want   bool
	}{
		{"mgmt + universe", "10.255.0.1", 32, RT_SCOPE_UNIVERSE, false},
		{"other + host", "10.0.0.1", 32, RT_SCOPE_HOST, false},
		{"other + link", "10.0.0.0", 24, RT_SCOPE_LINK, false},
		{"other + universe", "10.0.0.0", 24, RT_SCOPE_UNIVERSE, true},
		{"bgp route", "192.168.0.0", 16, RT_SCOPE_UNIVERSE, true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{
				Prefix:    net.ParseIP(tt.prefix),
				PrefixLen: tt.len,
				Scope:     tt.scope,
			}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(%s/%d, scope=%s) = %v, want %v",
					tt.prefix, tt.len, ScopeName(tt.scope), got, tt.want)
			}
		})
	}
}

func TestDefaultFilter(t *testing.T) {
	mgmtNet := MustParseCIDR("10.255.0.0/16")
	f := DefaultFilter(mgmtNet)

	tests := []struct {
		name   string
		prefix string
		len    uint8
		scope  int
		want   bool
	}{
		// 应该拒绝的
		{"mgmt network", "10.255.0.0", 16, RT_SCOPE_UNIVERSE, false},
		{"mgmt host", "10.255.0.1", 32, RT_SCOPE_UNIVERSE, false},
		{"loopback", "127.0.0.1", 32, RT_SCOPE_HOST, false},
		{"link local", "169.254.1.1", 32, RT_SCOPE_LINK, false},
		{"host scope", "10.0.0.1", 32, RT_SCOPE_HOST, false},
		{"link scope", "10.0.0.0", 24, RT_SCOPE_LINK, true},

		// 应该允许的
		{"business route", "192.168.0.0", 16, RT_SCOPE_UNIVERSE, true},
		{"default route", "0.0.0.0", 0, RT_SCOPE_UNIVERSE, true},
		{"specific route", "10.0.0.0", 8, RT_SCOPE_UNIVERSE, true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{
				Family:    AF_INET,
				Prefix:    net.ParseIP(tt.prefix),
				PrefixLen: tt.len,
				Scope:     tt.scope,
			}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(%s/%d, scope=%s) = %v, want %v",
					tt.prefix, tt.len, ScopeName(tt.scope), got, tt.want)
			}
		})
	}
}

func TestNot(t *testing.T) {
	f := Not(AllowDefault())

	tests := []struct {
		name   string
		prefix string
		len    uint8
		want   bool
	}{
		{"default", "0.0.0.0", 0, false},
		{"non-default", "10.0.0.0", 8, true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{
				Prefix:    net.ParseIP(tt.prefix),
				PrefixLen: tt.len,
			}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(%s/%d) = %v, want %v", tt.prefix, tt.len, got, tt.want)
			}
		})
	}
}

func TestAny(t *testing.T) {
	f := Any(
		AllowProtocol(RTPROT_BGP),
		AllowProtocol(RTPROT_OSPF),
	)

	tests := []struct {
		name  string
		proto int
		want  bool
	}{
		{"bgp", RTPROT_BGP, true},
		{"ospf", RTPROT_OSPF, true},
		{"static", RTPROT_STATIC, false},
		{"kernel", RTPROT_KERNEL, false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			u := Update{Protocol: tt.proto}
			got := f.Allow(u)
			if got != tt.want {
				t.Errorf("Allow(proto=%s) = %v, want %v", ProtocolName(tt.proto), got, tt.want)
			}
		})
	}
}
