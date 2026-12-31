// Package localpg owns the private, bundled PostgreSQL instance for one app profile.
package localpg

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"local/trace/internal/backup"
	"local/trace/internal/config"
	"local/trace/internal/store"
	"local/trace/migrations"
)

type Engine struct {
	Local, Peer config.Profile
	owner       *os.File
	data        string
	started     bool
}

func token(size int) string {
	b := make([]byte, size)
	rand.Read(b)
	return hex.EncodeToString(b)
}

func writePrivate(path string, value any) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".new-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if text, ok := value.(string); ok {
		_, err = file.WriteString(text + "\n")
	} else {
		err = json.NewEncoder(file).Encode(value)
	}
	if err != nil {
		return err
	}
	if err = file.Sync(); err != nil {
		return err
	}
	if err = file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

func Start(ctx context.Context, peer config.Profile, bin string) (*Engine, error) {
	local := peer
	local.Home = filepath.Join(peer.Home, "Native")
	local.NativeBin = bin
	for _, dir := range []string{peer.Home, local.Home} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			return nil, err
		}
		if info, err := os.Lstat(dir); err != nil || !info.IsDir() {
			return nil, config.ErrProfile
		}
	}
	if err := os.Chmod(local.Home, 0700); err != nil {
		return nil, err
	}
	owner, err := os.OpenFile(filepath.Join(local.Home, "engine.lock"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	if err = syscall.Flock(int(owner.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		owner.Close()
		return nil, config.ErrBusy
	}
	e := &Engine{Local: local, Peer: peer, owner: owner, data: filepath.Join(local.Home, "pg17")}
	if err = e.start(ctx); err != nil {
		e.Close()
		return nil, err
	}
	return e, nil
}

func (e *Engine) command(ctx context.Context, tool string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, filepath.Join(e.Local.NativeBin, tool), args...)
	cmd.Dir = e.Local.Home
	cmd.Env = []string{"PATH=/usr/bin:/bin", "LC_ALL=C", "TZ=UTC", "HOME=" + e.Local.Home}
	return cmd
}

func (e *Engine) start(ctx context.Context) error {
	local := &e.Local
	if _, err := os.Lstat(e.data); errors.Is(err, os.ErrNotExist) {
		// Stage initdb next to the destination so an interruption cannot publish a partial cluster.
		if _, err = os.Lstat(filepath.Join(local.Home, "active.json")); !errors.Is(err, os.ErrNotExist) {
			return config.ErrPointer
		}
		for _, name := range []string{"admin.secret", "app.secret"} {
			if err = writePrivate(filepath.Join(local.Home, name), token(32)); err != nil {
				return err
			}
		}
		stage, err := os.MkdirTemp(local.Home, ".initializing-")
		if err != nil {
			return err
		}
		defer os.RemoveAll(stage)
		if err = e.command(ctx, "initdb", "-D", stage, "--encoding=UTF8", "--locale=C", "--username=postgres",
			"--auth=scram-sha-256", "--pwfile="+filepath.Join(local.Home, "admin.secret"), "--no-instructions").Run(); err != nil {
			return err
		}
		if err = os.Rename(stage, e.data); err != nil {
			return err
		}
	} else if err != nil {
		return err
	}
	if _, err := local.Password(); err != nil {
		return err
	}
	if _, err := local.AdminPassword(); err != nil {
		return err
	}
	// A killed helper can leave its private postmaster running. Only the engine lock
	// holder may restart it, and only through this cluster's own data directory.
	if e.command(ctx, "pg_ctl", "-D", e.data, "status").Run() == nil {
		if err := e.stop(ctx); err != nil {
			return err
		}
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	local.Port = uint16(listener.Addr().(*net.TCPAddr).Port)
	listener.Close()
	port := strconv.Itoa(int(local.Port))
	// pg_ctl passes -o to a shell. Only a kernel-allocated decimal port varies.
	opts := "-p " + port + " -h 127.0.0.1 -c unix_socket_directories= -c shared_buffers=32MB -c max_connections=24 -c log_min_error_statement=panic -c log_statement=none"
	if err = e.command(ctx, "pg_ctl", "-D", e.data, "-o", opts, "-l", "/dev/null", "-w", "-t", "15", "start").Run(); err != nil {
		return err
	}
	e.started = true
	if err = writePrivate(filepath.Join(local.Home, "port"), port); err != nil {
		return err
	}
	if _, err = os.Lstat(filepath.Join(local.Home, "active.json")); errors.Is(err, os.ErrNotExist) {
		return e.initialize(ctx)
	}
	_, err = local.State()
	if err == nil {
		_ = os.Remove(filepath.Join(local.Home, "initializing.json"))
	}
	return err
}

func (e *Engine) Running() bool {
	b, err := os.ReadFile(filepath.Join(e.data, "postmaster.pid"))
	if err != nil {
		return false
	}
	line, _, _ := strings.Cut(string(b), "\n")
	pid, err := strconv.Atoi(line)
	return err == nil && pid > 1 && syscall.Kill(pid, 0) == nil
}

func (e *Engine) stop(ctx context.Context) error {
	return e.command(ctx, "pg_ctl", "-D", e.data, "-m", "fast", "-w", "-t", "5", "stop").Run()
}
func (e *Engine) Close() {
	if e.started {
		ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		defer cancel()
		_ = e.stop(ctx)
	}
	e.owner.Close()
}

type binding struct{ Local, Remote, Workspace string }

func (e *Engine) initialize(ctx context.Context) error {
	local := e.Local
	cfg, err := pgx.ParseConfig("host=127.0.0.1 sslmode=disable passfile=/dev/null user=postgres dbname=postgres")
	if err != nil {
		return err
	}
	cfg.Port = local.Port
	cfg.Password, err = local.AdminPassword()
	if err != nil {
		return err
	}
	admin, err := pgx.ConnectConfig(ctx, cfg)
	if err != nil {
		return err
	}
	defer admin.Close(context.Background())
	password, err := local.Password()
	if err != nil {
		return err
	}
	// Password() only accepts 64 hexadecimal characters.
	_, err = admin.Exec(ctx, "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='trace_app') THEN CREATE ROLE trace_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '"+password+"'; END IF; END $$")
	if err != nil {
		return err
	}
	id := binding{Local: "trace_" + token(8)}
	if peer, err := e.Peer.State(); err == nil {
		id.Remote = peer.Database
		// Preserve workspace identity for reminders and drafts on upgrade, even
		// though the initial data transfer itself takes place in the background.
		if secret, err := e.Peer.Password(); err == nil {
			probe, cancel := context.WithTimeout(ctx, 800*time.Millisecond)
			if other, err := store.Open(probe, e.Peer.Port, peer.Database, secret); err == nil {
				if meta, err := store.Inspect(probe, other); err == nil {
					id.Workspace = meta.Workspace
					id.Local = id.Remote
				}
				other.Close()
			}
			cancel()
		}
	}
	// The marker names the only candidate that is safe to resume after a
	// power loss. A missing active.json on an established cluster fails closed.
	pending := filepath.Join(local.Home, "initializing.json")
	data, err := os.ReadFile(pending)
	fresh := errors.Is(err, os.ErrNotExist)
	if !fresh && (err != nil || json.Unmarshal(data, &id) != nil || !config.ValidDatabaseID(id.Local)) {
		return config.ErrPointer
	}
	var exists, other bool
	if err = admin.QueryRow(ctx, "SELECT bool_or(datname=$1),bool_or(datname<>$1 AND datname ~ '^trace_[0-9a-f]{16}$') FROM pg_database", id.Local).Scan(&exists, &other); err != nil {
		return err
	}
	if other || fresh && exists {
		return config.ErrPointer
	}
	if fresh {
		if err = writePrivate(pending, id); err != nil {
			return err
		}
	}
	if !exists {
		if _, err = admin.Exec(ctx, "CREATE DATABASE "+id.Local+" WITH OWNER trace_app TEMPLATE template0"); err != nil {
			return err
		}
	}
	pool, err := store.Open(ctx, local.Port, id.Local, password)
	if err != nil {
		return err
	}
	defer pool.Close()
	registry, err := migrations.Load(false)
	if err != nil {
		return err
	}
	var initialized bool
	if err = pool.QueryRow(ctx, "SELECT to_regclass('public.trace_meta') IS NOT NULL").Scan(&initialized); err != nil {
		return err
	}
	if !initialized {
		if _, err = pool.Exec(ctx, registry[0].SQL); err != nil {
			return err
		}
	}
	meta, err := store.Inspect(ctx, pool)
	if err != nil {
		return err
	}
	if id.Workspace != "" && meta.Schema == 1 {
		if _, err = pool.Exec(ctx, "UPDATE public.trace_meta SET workspace_id=$1", id.Workspace); err != nil {
			return err
		}
	}
	if err = store.MigrateCandidate(ctx, pool, int(meta.Schema), registry, false); err != nil {
		return err
	}
	if err = store.VerifyTables(ctx, pool, int32(len(registry))); err != nil {
		return err
	}
	if err = writePrivate(filepath.Join(local.Home, "pair.json"), id); err != nil {
		return err
	}
	if err = backup.Publish(ctx, local.Home, config.State{Database: id.Local, History: []string{}}); err != nil {
		return err
	}
	_ = os.Remove(pending)
	return nil
}
