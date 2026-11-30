// Package netns provides utilities for working with Linux network namespaces.
package netns

import (
	"errors"
	"fmt"
	"os"
	"runtime"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Cookie represents a Linux network namespace cookie (net_cookie).
// This value matches bpf_get_netns_cookie() in eBPF programs and
// getsockopt(SOL_SOCKET, SO_NETNS_COOKIE).
type Cookie uint64

// Linux: include/uapi/linux/socket.h => SO_NETNS_COOKIE
// It's 71 on current kernels. x/sys/unix may not expose it on all versions.
const soNetnsCookie = 71

// Common errors
var (
	// NOTE: setns() into another netns usually needs CAP_SYS_ADMIN (or root).
	ErrPermissionDenied = errors.New("permission denied: requires root or CAP_SYS_ADMIN")
	ErrProcessNotFound  = errors.New("process not found")
)

// GetCookie returns the netns cookie (net_cookie) for the given process.
// The returned value matches bpf_get_netns_cookie() in eBPF programs.
//
// Implementation detail:
// - setns() is per-thread, so we LockOSThread.
// - We switch to target netns, read SO_NETNS_COOKIE, then switch back.
func GetCookie(pid int) (Cookie, error) {
	path := fmt.Sprintf("/proc/%d/ns/net", pid)

	// Fast existence/permission check (keeps your old error behavior mostly intact)
	if _, err := os.Stat(path); err != nil {
		if os.IsNotExist(err) {
			return 0, fmt.Errorf("%w: pid %d", ErrProcessNotFound, pid)
		}
		if os.IsPermission(err) {
			return 0, fmt.Errorf("%w: cannot access pid %d", ErrPermissionDenied, pid)
		}
		return 0, fmt.Errorf("stat %s: %w", path, err)
	}

	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	// Save current netns so we can restore.
	origFD, err := unix.Open("/proc/self/ns/net", unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return 0, fmt.Errorf("open current netns: %w", err)
	}
	defer unix.Close(origFD)

	targetFD, err := unix.Open(path, unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		// In case Stat succeeded but open fails due to perms/race
		if errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM) {
			return 0, fmt.Errorf("%w: open %s: %v", ErrPermissionDenied, path, err)
		}
		if errors.Is(err, syscall.ENOENT) {
			return 0, fmt.Errorf("%w: pid %d", ErrProcessNotFound, pid)
		}
		return 0, fmt.Errorf("open target netns %s: %w", path, err)
	}
	defer unix.Close(targetFD)

	// Switch into target netns
	if err := unix.Setns(targetFD, unix.CLONE_NEWNET); err != nil {
		if errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES) {
			return 0, fmt.Errorf("%w: setns(%s): %v", ErrPermissionDenied, path, err)
		}
		return 0, fmt.Errorf("setns(%s): %w", path, err)
	}

	// Always restore netns before returning.
	c, getErr := getCurrentNetnsCookie()

	restoreErr := unix.Setns(origFD, unix.CLONE_NEWNET)
	if restoreErr != nil {
		// 恢复失败是严重问题：线程会留在错误的 netns
		if getErr != nil {
			return 0, fmt.Errorf("get cookie err: %v; restore netns err: %w", getErr, restoreErr)
		}
		return 0, fmt.Errorf("restore netns: %w", restoreErr)
	}

	if getErr != nil {
		return 0, getErr
	}
	return c, nil
}

// GetCurrentCookie returns the netns cookie (net_cookie) of the current thread's netns.
func GetCurrentCookie() (Cookie, error) {
	// 不切 ns 时不需要 LockOSThread；但如果你调用方可能并发 setns，建议调用方自己保证。
	return getCurrentNetnsCookie()
}

// getCurrentNetnsCookie reads SO_NETNS_COOKIE from a socket created in current netns.
func getCurrentNetnsCookie() (Cookie, error) {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return 0, fmt.Errorf("socket(AF_INET,SOCK_DGRAM): %w", err)
	}
	defer unix.Close(fd)

	var cookie uint64
	vallen := uint32(unsafe.Sizeof(cookie))

	_, _, errno := unix.Syscall6(
		unix.SYS_GETSOCKOPT,
		uintptr(fd),
		uintptr(unix.SOL_SOCKET),
		uintptr(soNetnsCookie),
		uintptr(unsafe.Pointer(&cookie)),
		uintptr(unsafe.Pointer(&vallen)),
		0,
	)
	if errno != 0 {
		return 0, fmt.Errorf("getsockopt(SO_NETNS_COOKIE): %w", errno)
	}
	if vallen != uint32(unsafe.Sizeof(cookie)) {
		return 0, fmt.Errorf("getsockopt(SO_NETNS_COOKIE): short read: %d", vallen)
	}
	return Cookie(cookie), nil
}

// GetInode returns the inode number of /proc/<pid>/ns/net.
// This is NOT equal to bpf_get_netns_cookie(). Keep it only if other modules still need inode.
func GetInode(pid int) (uint64, error) {
	path := fmt.Sprintf("/proc/%d/ns/net", pid)
	fi, err := os.Stat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, fmt.Errorf("%w: pid %d", ErrProcessNotFound, pid)
		}
		if os.IsPermission(err) {
			return 0, fmt.Errorf("%w: cannot access pid %d", ErrPermissionDenied, pid)
		}
		return 0, fmt.Errorf("stat %s: %w", path, err)
	}
	stat, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, fmt.Errorf("unexpected stat type for %s", path)
	}
	return stat.Ino, nil
}

func (c Cookie) String() string { return fmt.Sprintf("%d", c) }
func (c Cookie) UInt64() uint64 { return uint64(c) }
