//go:build !darwin

package attachments

import "golang.org/x/sys/unix"

func publish(dir int, stage, name string) error {
	return unix.Linkat(dir, stage, dir, name, 0)
}
