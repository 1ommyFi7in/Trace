package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"local/trace/internal/config"
	"local/trace/internal/localpg"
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
	signal.Ignore(syscall.SIGPIPE)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	native := profile == "prod" || (profile == "test" && os.Getenv("TRACE_TEST_NATIVE") == "1")
	app := service.New(resolved, build)
	var engine *localpg.Engine
	var worker *localpg.Worker
	closeSession := func() {
		if worker != nil {
			worker.Close()
		}
		app.Close()
		if engine != nil {
			engine.Close()
		}
		worker = nil
		engine = nil
	}
	defer closeSession()
	if !native {
		_ = app.AcquireLock()
	}
	// A version probe must never initialize storage. The first health check
	// boots the native cluster and keeps it alive until the RPC pipe closes.
	handle := func(requestCtx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
		if engine != nil && request.Method == "health" && len(request.Params) == 0 && !engine.Running() {
			closeSession()
		}
		if native && engine == nil && service.NeedsStorage(request) {
			executable, err := os.Executable()
			if err == nil {
				bin := filepath.Join(filepath.Dir(executable), "../Resources/Postgres/bin")
				engine, err = localpg.Start(requestCtx, resolved, bin)
			}
			if err != nil {
				problem := &rpc.Error{Code: "LOCAL_UNAVAILABLE", Message: "Не удалось открыть встроенную базу. Закройте другие экземпляры Orbit и проверьте свободное место.", Retryable: true}
				if request.Method == "health" {
					return map[string]any{"profile": profile, "connected": false, "error": problem}, nil, false
				}
				return nil, problem, false
			}
			app = service.New(engine.Local, build)
			_ = app.AcquireLock()
			if os.Getenv("TRACE_IMPORT_SESSION") != "1" {
				worker = engine.Watch(ctx)
				app.SyncStatus = worker.Status
			}
		}
		if worker != nil && strings.HasPrefix(request.Method, "backup.") {
			defer worker.Pause()()
		}
		return app.Handle(requestCtx, request)
	}
	if err := rpc.ServeContext(ctx, os.Stdin, os.Stdout, handle); err != nil {
		fmt.Fprintln(os.Stderr, "trace-core: ошибка транспорта")
		return false
	}
	return true
}
