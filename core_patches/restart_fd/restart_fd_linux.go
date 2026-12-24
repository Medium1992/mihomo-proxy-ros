package route

import (
	"os"
	"strconv"
	"syscall"
)

// closeFilesOnExec keeps everything but stdin, stdout and stderr out of the
// core that a restart through the API execs into. Go opens its files that way,
// but /dev/net/tun is opened without O_CLOEXEC, and a TUN from "listeners:" is
// not closed on shutdown: its descriptor survived the exec, so did the device,
// and the new core got "device or resource busy" and served no UDP.
func closeFilesOnExec() {
	files, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		return
	}
	for _, file := range files {
		if fd, err := strconv.Atoi(file.Name()); err == nil && fd > 2 {
			syscall.CloseOnExec(fd)
		}
	}
}
