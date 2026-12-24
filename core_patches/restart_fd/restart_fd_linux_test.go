package route

import (
	"os"
	"syscall"
	"testing"
)

func TestRestartClosesFilesOnExec(t *testing.T) {
	// as sing-tun opens /dev/net/tun: without O_CLOEXEC
	fd, err := syscall.Open(os.DevNull, syscall.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(fd)
	flags := func(fd int) uintptr {
		r, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_GETFD, 0)
		if errno != 0 {
			t.Fatal(errno)
		}
		return r & syscall.FD_CLOEXEC
	}
	if flags(fd) != 0 {
		t.Fatal("the descriptor is close-on-exec from the start, the test checks nothing")
	}
	std := [3]uintptr{flags(0), flags(1), flags(2)}

	closeFilesOnExec()

	if flags(fd) == 0 {
		t.Error("the descriptor would survive the exec")
	}
	if now := [3]uintptr{flags(0), flags(1), flags(2)}; now != std {
		t.Errorf("stdin, stdout, stderr changed: %v, were %v", now, std)
	}
}
