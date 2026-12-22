package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"local/trace/internal/config"
	"local/trace/internal/rpc"
	"local/trace/internal/service"
)

// The app build selects the profile with -ldflags "-X main.profile=prod".
var profile = "dev"
var build = "dev"

func main() {
	if !run() {
		os.Exit(1)
	}
}

func run() bool {
	// pgx supports service and password files via PG* settings. This helper
	// uses only the profile credentials and the local TCP endpoint.
	for _, entry := range os.Environ() {
		name, _, _ := strings.Cut(entry, "=")
		if strings.HasPrefix(name, "PG") {
			_ = os.Unsetenv(name)
		}
	}

	resolved, err := config.Resolve(profile)
	if err != nil {
		fmt.Fprintln(os.Stderr, "trace-core: профиль недоступен")
		return false
	}
	app := service.New(resolved, build)
	defer app.Close()
	// Hold the shared lock from process startup. A health call can retry if
	// maintenance is in progress or the profile has yet to be initialized.
	_ = app.AcquireLock()
	signal.Ignore(syscall.SIGPIPE)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	if err := rpc.ServeContext(ctx, os.Stdin, os.Stdout, app.Handle); err != nil {
		fmt.Fprintln(os.Stderr, "trace-core: ошибка транспорта")
		return false
	}
	return true
}
