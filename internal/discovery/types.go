// Package discovery provides container discovery and network namespace mapping.
package discovery

import (
	"fmt"
	"net"

	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

// ContainerInfo holds network namespace information for a discovered container.
type ContainerInfo struct {
	// ContainerID is the Docker container ID.
	ContainerID string

	// Name is the container name (without leading slash).
	Name string

	// IP is the container's IP address on the management network.
	// This is used to correlate FPM connections with containers.
	IP net.IP

	// PID is the container's init process PID on the host.
	PID int

	// Cookie is the network namespace cookie.
	// This value matches bpf_get_netns_cookie() in eBPF programs.
	Cookie netns.Cookie
}

// String returns a human-readable representation.
func (c *ContainerInfo) String() string {
	return fmt.Sprintf("Container{id=%s, name=%s, ip=%s, pid=%d, cookie=%d}",
		c.ContainerID[:12], c.Name, c.IP, c.PID, c.Cookie)
}

// Validate checks if the container info is valid.
func (c *ContainerInfo) Validate() error {
	if c.ContainerID == "" {
		return fmt.Errorf("container ID is empty")
	}
	if c.IP == nil {
		return fmt.Errorf("container IP is nil")
	}
	if c.PID <= 0 {
		return fmt.Errorf("invalid PID: %d", c.PID)
	}
	if c.Cookie == 0 {
		return fmt.Errorf("cookie is zero")
	}
	return nil
}
