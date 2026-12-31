package service

import (
	"context"
	"encoding/json"
	"regexp"

	"local/trace/internal/config"
	"local/trace/internal/store"
)

// time.Parse also accepts a one-digit hour, comma fractions and overflowing offsets.
var offlineDueFormat = regexp.MustCompile(`^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$`)

func parseOfflineApply(params fields) (store.OfflineChange, error) {
	var change store.OfflineChange
	var revision *int64
	var completed *bool
	if len(params) != 8 || json.Unmarshal(params["expectedRevision"], &revision) != nil || revision == nil || *revision < 0 ||
		json.Unmarshal(params["completed"], &completed) != nil || completed == nil {
		return change, store.ErrEntryInvalid
	}
	workspace, workspaceOK := entryID(params["workspace"])
	id, idOK := entryID(params["id"])
	database, databaseOK := stringField(params["database"])
	kind, kindOK := stringField(params["kind"])
	body, bodyOK := stringField(params["body"])
	body = canonicalEntrySource(body)
	due, dueOK := nullableTime(params["dueAt"])
	if due != nil {
		raw, _ := stringField(params["dueAt"])
		dueOK = offlineDueFormat.MatchString(raw)
	}
	if !workspaceOK || !idOK || !databaseOK || !config.ValidDatabaseID(database) ||
		!bodyOK || !validEntryBody(body) || !dueOK || !kindOK || !validKind(kind) ||
		kind == "goal" || kind == "feedback" || (*revision == 0 && kind != "inbox" && kind != "action") {
		return change, store.ErrEntryInvalid
	}
	return store.OfflineChange{
		Workspace: workspace, Database: database, ID: id, ExpectedRevision: *revision,
		Kind: kind, Body: body, DueAt: due, Completed: *completed,
	}, nil
}

func (s *Service) applyOffline(ctx context.Context, params fields) (store.Entry, error) {
	change, err := parseOfflineApply(params)
	if err != nil {
		return store.Entry{}, err
	}
	// The profile lock held by inspect prevents an active.json switch. Check
	// the pointer as well as the actual PostgreSQL connection inside the write.
	if _, err := s.inspect(ctx); err != nil {
		return store.Entry{}, err
	}
	state, err := s.profile.State()
	if err != nil {
		return store.Entry{}, err
	}
	if state.Database != change.Database {
		return store.Entry{}, store.ErrEntryConflict
	}
	return store.ApplyOffline(ctx, s.pool, change)
}
