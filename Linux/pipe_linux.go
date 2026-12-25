package main

import (
	"os"
	"syscall"
)

// shortenPipe holds the microphone to about 85 ms of waiting sound. Linux gives pipes 680 ms.
func shortenPipe(pipe *os.File) {
	const setPipeSize = 1031 // F_SETPIPE_SZ
	if raw, err := pipe.SyscallConn(); err == nil {
		raw.Control(func(fd uintptr) { syscall.Syscall(syscall.SYS_FCNTL, fd, setPipeSize, 8192) })
	}
}
