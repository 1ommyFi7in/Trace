//go:build tracetest

package config

import (
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var testProject = regexp.MustCompile(`^trace_test_[a-f0-9]{12}$`)

func Resolve(name string) (Profile, error) {
	if name != "test" {
		return Profile{}, ErrProfile
	}
	port, err := strconv.ParseUint(os.Getenv("TRACE_TEST_PORT"), 10, 16)
	if err != nil || port < 1024 || port == 55432 || port == 55433 {
		return Profile{}, ErrProfile
	}
	path := os.Getenv("TRACE_TEST_HOME")
	if !filepath.IsAbs(path) {
		return Profile{}, ErrProfile
	}
	path, err = filepath.EvalSymlinks(path)
	if err != nil {
		return Profile{}, ErrProfile
	}
	temp, err := filepath.EvalSymlinks(os.TempDir())
	if err != nil {
		return Profile{}, ErrProfile
	}
	root := filepath.Dir(path)
	if filepath.Dir(root) != temp || !strings.HasPrefix(filepath.Base(root), "trace-core-test-") {
		return Profile{}, ErrProfile
	}
	for _, dir := range []string{root, path} {
		info, err := os.Stat(dir)
		if err != nil || !info.IsDir() || info.Mode().Perm()&0o077 != 0 {
			return Profile{}, ErrProfile
		}
	}
	marker, err := readRegular(filepath.Join(path, ".trace-test"), 64)
	if err != nil || string(marker) != "Trace test profile\n"+strconv.FormatUint(port, 10)+"\n" {
		return Profile{}, ErrProfile
	}
	project := os.Getenv("TRACE_TEST_PROJECT")
	if project != "" && !testProject.MatchString(project) {
		return Profile{}, ErrProfile
	}
	testDocker := ""
	if os.Getenv("TRACE_TEST_DOCKER_UNAVAILABLE") == "1" {
		testDocker = filepath.Join(path, "unavailable-docker")
	}
	profile := Profile{Name: name, Home: path, Port: uint16(port), Project: project, DockerPath: testDocker}
	switch os.Getenv("TRACE_TEST_SCHEMA") {
	case "", "3":
	case "4":
		profile.TestSchemaV4 = true
	default:
		return Profile{}, ErrProfile
	}
	profile.TestMigrationFail = profile.TestSchemaV4 && os.Getenv("TRACE_TEST_MIGRATION_FAIL") == "1"
	profile.TestAutoFail = os.Getenv("TRACE_TEST_AUTO_FAIL") == "1"

	if os.Getenv("TRACE_TEST_CLOCK_FILE") == "1" {
		profile.Clock = func() (time.Time, error) {
			data, err := readRegular(filepath.Join(path, ".focus-clock"), 64)
			if err != nil {
				return time.Time{}, ErrProfile
			}
			return time.Parse(time.RFC3339Nano, strings.TrimSpace(string(data)))
		}
	} else if value := os.Getenv("TRACE_TEST_NOW"); value != "" {
		at, err := time.Parse(time.RFC3339Nano, value)
		if err != nil {
			return Profile{}, ErrProfile
		}
		profile.Clock = func() (time.Time, error) { return at, nil }
	}
	return profile, nil
}

func RenameFault(stage string) {
	if os.Getenv("TRACE_TEST_RENAME_FAULT") == stage {
		os.Exit(75)
	}
}
