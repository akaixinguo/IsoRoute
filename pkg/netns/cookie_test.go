package netns

import (
	"errors"
	"os"
	"syscall"
	"testing"
)

func TestGetCurrentCookie(t *testing.T) {
	cookie, err := GetCurrentCookie()
	if err != nil {
		t.Fatalf("GetCurrentCookie failed: %v", err)
	}

	// Cookie 不应该是 0
	if cookie == 0 {
		t.Error("cookie should not be 0")
	}

	// Cookie 不应该与 inode 相同（验证我们获取的是真正的 cookie）
	fi, _ := os.Stat("/proc/self/ns/net")
	if stat, ok := fi.Sys().(*syscall.Stat_t); ok {
		if uint64(cookie) == stat.Ino {
			t.Error("cookie equals inode - this suggests we're still getting inode instead of real cookie")
		}
	}

	t.Logf("NetNS Cookie: %d (0x%x)", cookie, cookie)
}

func TestGetCookie(t *testing.T) {
	pid := os.Getpid()
	cookie, err := GetCookie(pid)
	if err != nil {
		if errors.Is(err, ErrPermissionDenied) {
			t.Skipf("GetCookie requires root/CAP_SYS_ADMIN: %v", err)
		}
		t.Fatalf("GetCookie(%d) failed: %v", pid, err)
	}

	currentCookie, _ := GetCurrentCookie()
	if cookie != currentCookie {
		t.Errorf("GetCookie(self) = %d, GetCurrentCookie() = %d, should be equal",
			cookie, currentCookie)
	}
}
