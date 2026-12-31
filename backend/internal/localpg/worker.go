package localpg

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"local/trace/internal/replica"
	"local/trace/internal/store"
	"local/trace/migrations"
)

type status struct {
	PeerWorkspace string `json:"peerWorkspace,omitempty"`
	PeerDatabase  string `json:"peerDatabase,omitempty"`
	State         string `json:"state"`
	Generation    string `json:"generation"`
	Conflicts     int    `json:"conflicts"`
}
type Worker struct {
	*Engine
	cancel                   context.CancelFunc
	done                     chan struct{}
	mu                       sync.Mutex
	state                    status
	maintenance              sync.Mutex
	lastCheck, lastBootstrap time.Time
	fingerprint              string
}

func (w *Worker) Status() any {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.state
}

func (w *Worker) Pause() func() {
	w.maintenance.Lock()
	return w.maintenance.Unlock
}

func (w *Worker) Close() {
	w.cancel()
	<-w.done
}

func (e *Engine) Watch(parent context.Context) *Worker {
	ctx, cancel := context.WithCancel(parent)
	w := &Worker{Engine: e, cancel: cancel, done: make(chan struct{}), state: status{State: "connecting", Generation: token(8)}}
	delay := 6 * time.Second
	if e.Local.Name == "test" {
		delay = time.Second
	}
	go func() {
		defer close(w.done)
		for ctx.Err() == nil {
			w.maintenance.Lock()
			state, result := w.sync(ctx)
			w.mu.Lock()
			w.state.State = state
			if state == "synced" {
				w.state.Conflicts = result.Conflicts
				if result.LocalChanged {
					w.state.Generation = token(8)
				}
			} else {
				w.fingerprint = ""
				w.state.PeerWorkspace, w.state.PeerDatabase = "", ""
				if state == "detached" {
					w.state.Conflicts = 0
				}
			}
			w.mu.Unlock()
			w.maintenance.Unlock()
			// Docker startup and an optional first image download never block the UI.
			if state == "local" && e.Peer.Name == "prod" && time.Since(w.lastBootstrap) >= time.Minute {
				w.lastBootstrap = time.Now()
				w.startPeer(ctx)
			}
			select {
			case <-ctx.Done():
				return
			case <-time.After(delay):
			}
		}
	}()
	return w
}

func dockerInstalled() bool {
	for _, file := range []string{"/opt/homebrew/bin/docker", "/usr/local/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"} {
		if info, err := os.Stat(file); err == nil && info.Mode().IsRegular() {
			return true
		}
	}
	return false
}

// Compose is only used for the optional, local Docker counterpart. Never start
// a remote Docker context or bootstrap production during an isolated launch.
func (w *Worker) startPeer(parent context.Context) {
	if os.Getenv("CFFIXED_USER_HOME") != "" || !dockerInstalled() {
		return
	}
	ctx, cancel := context.WithTimeout(parent, 160*time.Second)
	defer cancel()
	script := filepath.Join(w.Local.NativeBin, "../../ImportKit/scripts/app_import.py")
	for _, python := range []string{"/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"} {
		if _, err := os.Stat(python); err != nil {
			continue
		}
		cmd := exec.CommandContext(ctx, python, "-I", "-B", script)
		cmd.Env = []string{"PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/Applications/Docker.app/Contents/Resources/bin", "HOME=" + os.Getenv("HOME"), "TMPDIR=" + os.TempDir()}
		for _, key := range []string{"DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG"} {
			if value := os.Getenv(key); value != "" {
				cmd.Env = append(cmd.Env, key+"="+value)
			}
		}
		cmd.Stdin = strings.NewReader(`{"kind":"peer"}`)
		_ = cmd.Run()
		return
	}
}

func (w *Worker) sync(parent context.Context) (string, replica.Result) {
	var empty replica.Result
	ctx, cancel := context.WithTimeout(parent, 2*time.Minute)
	defer cancel()
	path := filepath.Join(w.Local.Home, "pair.json")
	var pair binding
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &pair) != nil {
		return "error", empty
	}
	localName, secret, err := w.Local.Connection()
	if err != nil {
		return "error", empty
	}
	if pair.Local != localName {
		return "detached", empty
	}
	if _, err := os.Lstat(filepath.Join(w.Peer.Home, "active.json")); os.IsNotExist(err) {
		return "local", empty
	}
	lock, err := w.Peer.Lock()
	if err != nil {
		return "local", empty
	}
	defer lock.Close()
	db, password, err := w.Peer.Connection()
	if err != nil {
		return "local", empty
	}
	if pair.Remote != "" && db != pair.Remote {
		return "detached", empty
	}
	remote, err := store.Open(ctx, w.Peer.Port, db, password)
	if err != nil {
		return "local", empty
	}
	defer remote.Close()
	probe, cancelProbe := context.WithTimeout(ctx, 2*time.Second)
	err = remote.Ping(probe)
	cancelProbe()
	if err != nil {
		return "local", empty
	}
	local, err := store.Open(ctx, w.Local.Port, localName, secret)
	if err != nil {
		return "error", empty
	}
	defer local.Close()
	meta, err := store.Inspect(ctx, remote)
	if err != nil {
		return "error", empty
	}
	if pair.Workspace != "" && meta.Workspace != pair.Workspace {
		return "detached", empty
	}
	// PostgreSQL may publish counters a little after commit. Sample before
	// merging, and periodically reconcile unconditionally (including stats resets).
	l, err := changes(ctx, local)
	if err != nil {
		return "error", empty
	}
	r, err := changes(ctx, remote)
	if err != nil {
		return "error", empty
	}
	fingerprint := l + "|" + r
	if w.fingerprint == fingerprint && time.Since(w.lastCheck) < 5*time.Minute {
		return "synced", replica.Result{Conflicts: w.Status().(status).Conflicts}
	}
	registry, err := migrations.Load(false)
	if err != nil || int(meta.Schema) != len(registry) {
		return "error", empty
	}
	for _, pool := range []*pgxpool.Pool{local, remote} {
		if _, err := store.CheckLedger(ctx, pool, len(registry), registry); err != nil {
			return "error", empty
		}
		if err := store.VerifyTables(ctx, pool, meta.Schema); err != nil {
			return "error", empty
		}
	}
	if pair.Remote == "" || pair.Workspace == "" {
		pair.Remote, pair.Workspace = db, meta.Workspace
		if writePrivate(path, pair) != nil {
			return "error", empty
		}
	}
	result, err := replica.Merge(ctx, local, remote, pair.Local+"/"+pair.Remote+"/"+pair.Workspace)
	if err != nil {
		return "error", empty
	}
	w.mu.Lock()
	w.state.PeerWorkspace, w.state.PeerDatabase = pair.Workspace, pair.Remote
	w.mu.Unlock()
	w.lastCheck, w.fingerprint = time.Now(), fingerprint
	return "synced", result
}

func changes(ctx context.Context, pool *pgxpool.Pool) (string, error) {
	var signature string
	err := pool.QueryRow(ctx, `SELECT pg_postmaster_start_time()::text || ':' ||
 coalesce(sum(n_tup_ins+n_tup_upd+n_tup_del),0)::text
 FROM pg_stat_user_tables WHERE schemaname='public'`).Scan(&signature)
	return signature, err
}
