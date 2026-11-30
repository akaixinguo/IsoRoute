package discovery

import (
	"fmt"
	"net"
	"testing"

	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

func TestRegistry_Upsert(t *testing.T) {
	r := NewRegistry()

	info := &ContainerInfo{
		ContainerID: "abc123def456",
		Name:        "test-container",
		IP:          net.ParseIP("10.255.0.2"),
		PID:         1234,
		Cookie:      netns.Cookie(4026532456),
	}

	err := r.Upsert(info)
	if err != nil {
		t.Fatalf("Upsert failed: %v", err)
	}

	if r.Count() != 1 {
		t.Errorf("expected count 1, got %d", r.Count())
	}
}

func TestRegistry_Upsert_Invalid(t *testing.T) {
	r := NewRegistry()

	// 缺少必填字段
	info := &ContainerInfo{
		ContainerID: "abc123",
	}

	err := r.Upsert(info)
	if err == nil {
		t.Error("expected error for invalid container info")
	}
}

func TestRegistry_LookupByIP(t *testing.T) {
	r := NewRegistry()

	ip := net.ParseIP("10.255.0.2")
	info := &ContainerInfo{
		ContainerID: "abc123def456",
		Name:        "test-container",
		IP:          ip,
		PID:         1234,
		Cookie:      netns.Cookie(4026532456),
	}

	_ = r.Upsert(info)

	// 查找存在的 IP
	found, ok := r.LookupByIP(ip)
	if !ok {
		t.Fatal("expected to find container by IP")
	}
	if found.ContainerID != info.ContainerID {
		t.Errorf("container ID mismatch: got %s, want %s", found.ContainerID, info.ContainerID)
	}

	// 查找不存在的 IP
	_, ok = r.LookupByIP(net.ParseIP("10.255.0.99"))
	if ok {
		t.Error("should not find non-existent IP")
	}
}

func TestRegistry_LookupByCookie(t *testing.T) {
	r := NewRegistry()

	cookie := netns.Cookie(4026532456)
	info := &ContainerInfo{
		ContainerID: "abc123def456",
		Name:        "test-container",
		IP:          net.ParseIP("10.255.0.2"),
		PID:         1234,
		Cookie:      cookie,
	}

	_ = r.Upsert(info)

	// 查找存在的 cookie
	found, ok := r.LookupByCookie(cookie)
	if !ok {
		t.Fatal("expected to find container by cookie")
	}
	if found.Name != info.Name {
		t.Errorf("name mismatch: got %s, want %s", found.Name, info.Name)
	}

	// 查找不存在的 cookie
	_, ok = r.LookupByCookie(netns.Cookie(999999))
	if ok {
		t.Error("should not find non-existent cookie")
	}
}

func TestRegistry_DeleteByContainerID(t *testing.T) {
	r := NewRegistry()

	info := &ContainerInfo{
		ContainerID: "abc123def456",
		Name:        "test-container",
		IP:          net.ParseIP("10.255.0.2"),
		PID:         1234,
		Cookie:      netns.Cookie(4026532456),
	}

	_ = r.Upsert(info)

	// 删除
	deleted, ok := r.DeleteByContainerID(info.ContainerID)
	if !ok {
		t.Fatal("expected to delete container")
	}
	if deleted.Cookie != info.Cookie {
		t.Errorf("cookie mismatch: got %d, want %d", deleted.Cookie, info.Cookie)
	}

	// 确认已删除
	if r.Count() != 0 {
		t.Error("expected empty registry after delete")
	}

	// 确认所有索引都已清理
	_, ok = r.LookupByIP(info.IP)
	if ok {
		t.Error("should not find deleted container by IP")
	}
	_, ok = r.LookupByCookie(info.Cookie)
	if ok {
		t.Error("should not find deleted container by cookie")
	}

	// 删除不存在的容器
	_, ok = r.DeleteByContainerID("nonexistent")
	if ok {
		t.Error("should not delete non-existent container")
	}
}

func TestRegistry_Upsert_Replace(t *testing.T) {
	r := NewRegistry()

	// 第一次插入
	info1 := &ContainerInfo{
		ContainerID: "abc123def456",
		Name:        "container-v1",
		IP:          net.ParseIP("10.255.0.2"),
		PID:         1234,
		Cookie:      netns.Cookie(4026532456),
	}
	_ = r.Upsert(info1)

	// 同 ID 更新（模拟容器重启，新 IP 和 cookie）
	info2 := &ContainerInfo{
		ContainerID: "abc123def456",
		Name:        "container-v2",
		IP:          net.ParseIP("10.255.0.3"),
		PID:         5678,
		Cookie:      netns.Cookie(4026532789),
	}
	_ = r.Upsert(info2)

	// 验证只有一个容器
	if r.Count() != 1 {
		t.Errorf("expected count 1, got %d", r.Count())
	}

	// 验证新值
	found, _ := r.LookupByContainerID(info2.ContainerID)
	if found.Name != "container-v2" {
		t.Errorf("expected updated name, got %s", found.Name)
	}

	// 验证旧 IP 已删除
	_, ok := r.LookupByIP(info1.IP)
	if ok {
		t.Error("old IP should be removed")
	}

	// 验证新 IP 可查
	_, ok = r.LookupByIP(info2.IP)
	if !ok {
		t.Error("new IP should be findable")
	}
}

func TestRegistry_List(t *testing.T) {
	r := NewRegistry()

	for i := 1; i <= 3; i++ {
		info := &ContainerInfo{
			ContainerID: fmt.Sprintf("container%d", i),
			Name:        fmt.Sprintf("name%d", i),
			IP:          net.ParseIP(fmt.Sprintf("10.255.0.%d", i)),
			PID:         1000 + i,
			Cookie:      netns.Cookie(4026532000 + uint64(i)),
		}
		_ = r.Upsert(info)
	}

	list := r.List()
	if len(list) != 3 {
		t.Errorf("expected 3 containers, got %d", len(list))
	}
}

func TestRegistry_Clear(t *testing.T) {
	r := NewRegistry()

	_ = r.Upsert(&ContainerInfo{
		ContainerID: "abc123",
		Name:        "test",
		IP:          net.ParseIP("10.0.0.1"),
		PID:         1234,
		Cookie:      netns.Cookie(12345),
	})

	r.Clear()

	if r.Count() != 0 {
		t.Error("expected empty registry after clear")
	}
}
