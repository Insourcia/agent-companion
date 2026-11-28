//go:build !windows

package socket

import "syscall"

func umask(m int) int { return syscall.Umask(m) }
