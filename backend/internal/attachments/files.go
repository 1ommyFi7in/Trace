// Package attachments moves bounded binary data between the selected local file and PostgreSQL.
package attachments

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

const MaxSize = 10 * 1024 * 1024

var (
	ErrName   = errors.New("invalid file name")
	ErrSize   = errors.New("attachment too large")
	ErrExists = errors.New("destination already exists")
)

func ValidName(name string) bool {
	return name != "" && name != "." && name != ".." && len(name) <= 255 && utf8.ValidString(name) &&
		strings.TrimSpace(name) != "" && !strings.ContainsAny(name, "/\\") &&
		strings.IndexFunc(name, unicode.IsControl) < 0
}

func Read(ctx context.Context, path string) ([]byte, string, error) {
	if !validPath(path) || !ValidName(filepath.Base(path)) {
		return nil, "", ErrName
	}
	fd, err := unix.Open(path, unix.O_RDONLY|unix.O_NONBLOCK|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, "", err
	}
	file := os.NewFile(uintptr(fd), "attachment")
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, "", err
	}
	if !info.Mode().IsRegular() {
		return nil, "", ErrName
	}
	if info.Size() > MaxSize {
		return nil, "", ErrSize
	}
	content, err := io.ReadAll(io.LimitReader(contextReader{ctx, file}, MaxSize+1))
	if err != nil {
		return nil, "", err
	}
	if len(content) > MaxSize {
		return nil, "", ErrSize
	}
	mediaType := mime.TypeByExtension(filepath.Ext(path))
	if mediaType == "" {
		mediaType = http.DetectContentType(content)
	}
	return content, mediaType, nil
}

func validPath(path string) bool {
	if !filepath.IsAbs(path) {
		return false
	}
	for _, part := range strings.Split(path, string(filepath.Separator)) {
		if part == ".." {
			return false
		}
	}
	return true
}

type contextReader struct {
	ctx context.Context
	in  io.Reader
}

func (r contextReader) Read(data []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.in.Read(data)
}

func Save(ctx context.Context, directory, name string, data []byte) (string, error) {
	if !validPath(directory) || !ValidName(name) {
		return "", ErrName
	}
	if len(data) > MaxSize {
		return "", ErrSize
	}
	dir, err := unix.Open(directory, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
	if err != nil {
		return "", err
	}
	defer unix.Close(dir)
	var suffix [16]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		return "", err
	}
	stage := ".trace-attachment-" + hex.EncodeToString(suffix[:])
	fd, err := unix.Openat(dir, stage, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0o600)
	if err != nil {
		return "", err
	}
	defer unix.Unlinkat(dir, stage, 0)
	file := os.NewFile(uintptr(fd), stage)
	defer file.Close()
	for len(data) != 0 {
		if err := ctx.Err(); err != nil {
			return "", err
		}
		chunk := min(len(data), 64*1024)
		n, err := file.Write(data[:chunk])
		if err != nil {
			return "", err
		}
		data = data[n:]
	}
	if err := file.Sync(); err != nil {
		return "", err
	}
	if err := file.Close(); err != nil {
		return "", err
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	// Both names are relative to the same open directory, even if its pathname changes.
	if err := publish(dir, stage, name); err != nil {
		if errors.Is(err, unix.EEXIST) {
			return "", ErrExists
		}
		return "", err
	}
	return filepath.Join(directory, name), nil
}
