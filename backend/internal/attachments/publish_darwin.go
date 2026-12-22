//go:build darwin

package attachments

import "golang.org/x/sys/unix"

func publish(dir int, stage, name string) error {
	return unix.RenameatxNp(dir, stage, dir, name, unix.RENAME_EXCL)
}
