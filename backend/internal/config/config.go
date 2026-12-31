// Package config opens the local profile and its maintenance lock.
package config

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

var (
	ErrProfile  = errors.New("unsupported or unavailable profile")
	ErrBusy     = errors.New("maintenance lock held")
	ErrPointer  = errors.New("missing or invalid active database")
	ErrPassword = errors.New("missing or invalid application password")

	databaseID  = regexp.MustCompile(`^trace_[0-9a-f]{16}$`)
	appPassword = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

type Profile struct {
	Name              string
	Home              string
	Port              uint16
	Project           string
	DockerPath        string
	NativeBin         string
	Clock             func() (time.Time, error)
	TestSchemaV4      bool
	TestMigrationFail bool
	TestAutoFail      bool
}

func (p Profile) Lock() (*os.File, error) {
	return p.lock(syscall.LOCK_SH)
}

func (p Profile) ExclusiveLock() (*os.File, error) {
	return p.lock(syscall.LOCK_EX)
}

func (p Profile) lock(mode int) (*os.File, error) {
	f, err := os.OpenFile(filepath.Join(p.Home, "maintenance.lock"),
		os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), mode|syscall.LOCK_NB); err != nil {
		f.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, ErrBusy
		}
		return nil, err
	}
	return f, nil
}

func Downgrade(lock *os.File) error {
	return syscall.Flock(int(lock.Fd()), syscall.LOCK_SH|syscall.LOCK_NB)
}

type State struct {
	Database string   `json:"database"`
	History  []string `json:"history"`
}

// ValidDatabaseID also constrains offline requests to the profile's database-name format.
func ValidDatabaseID(name string) bool { return databaseID.MatchString(name) }

func (p Profile) State() (State, error) {
	var state State
	data, err := readRegular(filepath.Join(p.Home, "active.json"), 1<<20)
	if err != nil || json.Unmarshal(data, &state) != nil || !ValidDatabaseID(state.Database) || state.History == nil {
		return State{}, ErrPointer
	}
	for _, previous := range state.History {
		if !ValidDatabaseID(previous) {
			return State{}, ErrPointer
		}
	}
	return state, nil
}

// Connection reads the profile pointer and credentials while the caller holds the lock.
func (p Profile) Connection() (database, password string, err error) {
	state, err := p.State()
	if err != nil {
		return "", "", err
	}
	password, err = p.Password()
	return state.Database, password, err
}

func (p Profile) Password() (string, error) {
	secret, err := readRegular(filepath.Join(p.Home, "app.secret"), 256)
	if err != nil || !appPassword.MatchString(strings.TrimSpace(string(secret))) {
		return "", ErrPassword
	}
	return strings.TrimSpace(string(secret)), nil
}

func readRegular(path string, max int64) ([]byte, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() > max {
		return nil, errors.New("invalid profile file")
	}
	data, err := io.ReadAll(io.LimitReader(f, max+1))
	if int64(len(data)) > max {
		return nil, errors.New("profile file too large")
	}
	return data, err
}

// AdminPassword is only used by the bundled database maintenance utilities.
func (p Profile) AdminPassword() (string, error) {
	data, err := readRegular(filepath.Join(p.Home, "admin.secret"), 256)
	if err != nil || !appPassword.MatchString(strings.TrimSpace(string(data))) {
		return "", ErrPassword
	}
	return strings.TrimSpace(string(data)), nil
}
