package backup

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
)

const autoKeep = 7

var autoName = regexp.MustCompile(`^Trace-Auto-[0-9]{8}-[0-9]{6}Z-[a-f0-9]{16}\.tracebackup$`)

type AutoStatus struct {
	Created         bool    `json:"created"`
	LastSuccess     *string `json:"lastSuccess"`
	Count           int     `json:"count"`
	RotationWarning bool    `json:"rotationWarning,omitempty"`
}

type autoRecord struct {
	Name    string `json:"name"`
	Created string `json:"created"`
	Day     string `json:"day,omitempty"`
	Device  uint64 `json:"device"`
	Inode   uint64 `json:"inode"`
	Size    int64  `json:"size"`
	MTime   int64  `json:"mtime"`
}

type autoIndex struct {
	Files []autoRecord `json:"files"`
}

// Automatic serializes daily checks and pre-migration exports across clients.
// Only indexed names still matching the original file identity can be pruned.
func Automatic(ctx context.Context, home, day string, export func(string) (ExportResult, error)) (AutoStatus, error) {
	directory := filepath.Join(home, "Backups", "Automatic")
	if err := os.MkdirAll(directory, 0o700); err != nil {
		return AutoStatus{}, err
	}
	info, err := os.Lstat(directory)
	if err != nil || !info.IsDir() {
		return AutoStatus{}, errors.New("invalid automatic backup directory")
	}
	lock, err := os.OpenFile(filepath.Join(directory, ".automatic.lock"),
		os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return AutoStatus{}, err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return AutoStatus{}, err
	}
	path := filepath.Join(directory, "index.json")
	index, err := readAutoIndex(path)
	if err != nil {
		return AutoStatus{}, err
	}
	existing := index.Files[:0]
	dailyExists := false
	for _, record := range index.Files {
		if matchesAuto(directory, record) {
			existing = append(existing, record)
			dailyExists = dailyExists || (day != "" && record.Day == day)
		}
	}
	index.Files = existing
	if dailyExists {
		return automaticStatus(directory, index, false, rotateAutomatic(directory, path, index)), nil
	}
	if err := ctx.Err(); err != nil {
		return AutoStatus{}, err
	}
	result, err := export(directory)
	if err != nil {
		return AutoStatus{}, err
	}
	name := filepath.Base(result.Path)
	if result.Path != filepath.Join(directory, name) || !autoName.MatchString(name) {
		return AutoStatus{}, errors.New("invalid automatic backup filename")
	}
	record, err := autoIdentity(result.Path)
	if err != nil {
		return AutoStatus{}, err
	}
	record.Name, record.Created, record.Day = name, result.Manifest.Created, day
	index.Files = append(index.Files, record)
	if err := writeAutoIndex(path, index); err != nil {
		if matchesAuto(directory, record) {
			_ = os.Remove(result.Path)
		}
		return AutoStatus{}, err
	}
	return automaticStatus(directory, index, true, rotateAutomatic(directory, path, index)), nil
}

func rotateAutomatic(directory, path string, index autoIndex) bool {
	if len(index.Files) <= autoKeep {
		return false
	}
	warning := false
	for len(index.Files) > autoKeep {
		old := index.Files[0]
		if matchesAuto(directory, old) {
			if err := os.Remove(filepath.Join(directory, old.Name)); err != nil {
				warning = true
				break
			}
		}
		index.Files = index.Files[1:]
	}
	if err := writeAutoIndex(path, index); err != nil {
		warning = true
	}
	return warning
}

func automaticStatus(directory string, index autoIndex, created, warning bool) AutoStatus {
	status := AutoStatus{Created: created, RotationWarning: warning}
	for _, record := range index.Files {
		if matchesAuto(directory, record) {
			last := record.Created
			status.LastSuccess = &last
			status.Count++
		}
	}
	return status
}

func matchesAuto(directory string, original autoRecord) bool {
	info, err := autoIdentity(filepath.Join(directory, original.Name))
	return err == nil && info.Device == original.Device && info.Inode == original.Inode &&
		info.Size == original.Size && info.MTime == original.MTime
}

func autoIdentity(path string) (autoRecord, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return autoRecord{}, err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.Mode().IsRegular() {
		return autoRecord{}, errors.New("invalid automatic backup file")
	}
	return autoRecord{Device: uint64(stat.Dev), Inode: uint64(stat.Ino),
		Size: info.Size(), MTime: info.ModTime().UnixNano()}, nil
}

func readAutoIndex(path string) (autoIndex, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if errors.Is(err, os.ErrNotExist) {
		return autoIndex{Files: []autoRecord{}}, nil
	}
	if err != nil {
		return autoIndex{}, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > 1<<20 {
		return autoIndex{}, errors.New("invalid automatic backup index")
	}
	data, err := io.ReadAll(io.LimitReader(file, (1<<20)+1))
	var value autoIndex
	if err != nil || json.Unmarshal(data, &value) != nil || value.Files == nil {
		return autoIndex{}, errors.New("invalid automatic backup index")
	}
	seen := make(map[string]bool, len(value.Files))
	for _, record := range value.Files {
		if !autoName.MatchString(record.Name) || seen[record.Name] || !utcStamp.MatchString(record.Created) ||
			record.Size <= 0 || strings.ContainsAny(record.Name, "/\\") {
			return autoIndex{}, errors.New("invalid automatic backup index")
		}
		seen[record.Name] = true
	}
	return value, nil
}

func writeAutoIndex(path string, index autoIndex) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".auto-index-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if err := json.NewEncoder(file).Encode(index); err != nil {
		return err
	}
	if err := file.Sync(); err != nil {
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}
