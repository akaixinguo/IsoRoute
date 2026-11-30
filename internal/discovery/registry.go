package discovery

import (
	"fmt"
	"net"
	"sync"

	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

// Registry maintains a mapping from container IP to container info.
// It is safe for concurrent access.
type Registry struct {
	mu sync.RWMutex

	// byIP maps IP string to container info
	byIP map[string]*ContainerInfo

	// byContainerID maps container ID to container info
	byContainerID map[string]*ContainerInfo

	// byCookie maps netns cookie to container info
	byCookie map[netns.Cookie]*ContainerInfo
}

// NewRegistry creates a new container registry.
func NewRegistry() *Registry {
	return &Registry{
		byIP:          make(map[string]*ContainerInfo),
		byContainerID: make(map[string]*ContainerInfo),
		byCookie:      make(map[netns.Cookie]*ContainerInfo),
	}
}

// Upsert adds or updates a container's info in the registry.
// If a container with the same ID exists, it will be replaced.
func (r *Registry) Upsert(info *ContainerInfo) error {
	if err := info.Validate(); err != nil {
		return fmt.Errorf("invalid container info: %w", err)
	}

	r.mu.Lock()
	defer r.mu.Unlock()

	// 如果已存在相同 ID 的容器，先清理旧的映射
	if old, exists := r.byContainerID[info.ContainerID]; exists {
		delete(r.byIP, old.IP.String())
		delete(r.byCookie, old.Cookie)
	}

	// 添加新映射
	ipKey := info.IP.String()
	r.byIP[ipKey] = info
	r.byContainerID[info.ContainerID] = info
	r.byCookie[info.Cookie] = info

	return nil
}

// LookupByIP finds container info by IP address.
// Returns nil and false if not found.
func (r *Registry) LookupByIP(ip net.IP) (*ContainerInfo, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	info, ok := r.byIP[ip.String()]
	return info, ok
}

// LookupByContainerID finds container info by container ID.
// Returns nil and false if not found.
func (r *Registry) LookupByContainerID(id string) (*ContainerInfo, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	info, ok := r.byContainerID[id]
	return info, ok
}

// LookupByCookie finds container info by netns cookie.
// Returns nil and false if not found.
func (r *Registry) LookupByCookie(cookie netns.Cookie) (*ContainerInfo, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	info, ok := r.byCookie[cookie]
	return info, ok
}

// DeleteByContainerID removes a container from the registry.
// Returns the removed container info and true if found, nil and false otherwise.
func (r *Registry) DeleteByContainerID(id string) (*ContainerInfo, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()

	info, ok := r.byContainerID[id]
	if !ok {
		return nil, false
	}

	// 删除所有映射
	delete(r.byContainerID, id)
	if info.IP != nil {
		delete(r.byIP, info.IP.String())
	}
	delete(r.byCookie, info.Cookie)

	return info, true
}

// Count returns the number of registered containers.
func (r *Registry) Count() int {
	r.mu.RLock()
	defer r.mu.RUnlock()

	return len(r.byContainerID)
}

// List returns a copy of all registered containers.
func (r *Registry) List() []*ContainerInfo {
	r.mu.RLock()
	defer r.mu.RUnlock()

	result := make([]*ContainerInfo, 0, len(r.byContainerID))
	for _, info := range r.byContainerID {
		result = append(result, info)
	}
	return result
}

// Clear removes all containers from the registry.
func (r *Registry) Clear() {
	r.mu.Lock()
	defer r.mu.Unlock()

	r.byIP = make(map[string]*ContainerInfo)
	r.byContainerID = make(map[string]*ContainerInfo)
	r.byCookie = make(map[netns.Cookie]*ContainerInfo)
}
