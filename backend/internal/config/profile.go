//go:build !tracetest

package config

import (
	"os"
	"path/filepath"
)

func Resolve(name string) (Profile, error) {
	var folder string
	var port uint16
	switch name {
	case "dev":
		folder, port = "Trace Dev", 55432
	case "prod":
		folder, port = "Trace", 55433
	default:
		return Profile{}, ErrProfile
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return Profile{}, ErrProfile
	}
	return Profile{Name: name, Home: filepath.Join(home, "Library", "Application Support", folder),
		Port: port, Project: "trace_" + name}, nil
}

func RenameFault(stage string) {}
