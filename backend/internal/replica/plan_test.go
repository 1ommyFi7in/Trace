package replica

import (
	"encoding/json"
	"maps"
	"testing"
)

func sample(data string) row {
	var r row
	if err := json.Unmarshal([]byte(data), &r); err != nil {
		panic(err)
	}
	return r
}

func changed(r row, patch string) row {
	r = maps.Clone(r)
	maps.Copy(r, sample(patch))
	return r
}

func TestIndependentEditsAndReplay(t *testing.T) {
	id := key{"entries", "a"}
	r := sample(`{"body":"old","revision":1,"private":false,"due_at":null}`)
	base := snapshot{id: r}
	left := snapshot{id: changed(r, `{"body":"new","revision":2}`)}
	right := snapshot{id: changed(r, `{"due_at":"2031-02-20","revision":2}`)}
	p := reconcile(left, right, baselineOf(base))
	want := changed(r, `{"body":"new","due_at":"2031-02-20","revision":3}`)
	if p.conflicts() != 0 || !equal(p[id].target, want) {
		t.Fatalf("independent changes: %s", p[id].target)
	}
	// The remote commit succeeded but the local transaction was interrupted.
	replayed := reconcile(left, snapshot{id: want}, baselineOf(base))
	if replayed.conflicts() != 0 || !equal(replayed[id].target, want) {
		t.Fatal("retry after a one-sided commit must converge")
	}
}

func TestConflictIsolation(t *testing.T) {
	id, file, other := key{"entries", "a"}, key{"attachments", "file"}, key{"people", "b"}
	r := sample(`{"body":"old","revision":1,"private":true}`)
	f := sample(`{"entry_id":"a","filename":"x","hash":"abc"}`)
	person := sample(`{"name":"new"}`)
	for name, left := range map[string]snapshot{
		"delete":         {},
		"publish":        {id: changed(r, `{"private":false,"revision":2}`)},
		"divergent body": {id: changed(r, `{"body":"other","revision":2}`)},
	} {
		t.Run(name, func(t *testing.T) {
			right := snapshot{id: changed(r, `{"body":"private edit","revision":2}`), file: f, other: person}
			p := reconcile(left, right, baselineOf(snapshot{id: r}))
			if p.conflicts() != 1 || !p[id].blocked() || !p[file].blocked() || !equal(p[other].target, person) || p[other].blocked() {
				t.Fatal("preserve the complete record on each side and sync the unrelated change")
			}
		})
	}
}

func TestLinksAndUniqueness(t *testing.T) {
	a, b := key{"entries", "a"}, key{"entries", "b"}
	x, y := key{"projects", "x"}, key{"projects", "y"}
	r := sample(`{"parent_id":null,"private":false,"revision":1}`)
	j := sample(`{"jira_key":"ABC"}`)
	left := snapshot{a: changed(r, `{"parent_id":"b","revision":2}`), b: r, x: j}
	right := snapshot{a: r, b: changed(r, `{"parent_id":"a","revision":2}`), y: j}
	p := reconcile(left, right, baselineOf(snapshot{a: r, b: r}))
	for _, k := range []key{a, b, x, y} {
		if !p[k].blocked() {
			t.Fatalf("unresolved collision for %v", k)
		}
	}
}

func baselineOf(s snapshot) baseline {
	b := baseline{}
	for k, r := range s {
		b[k.digest()] = fingerprint(r)
	}
	return b
}

func TestHistoryDivergence(t *testing.T) {
	entry := key{"entries", "a"}
	before := sample(`{"private":false,"due_at":"old","done_at":null,"revision":1}`)
	base := baselineOf(snapshot{entry: before})
	event := key{"preferences", historyPrefix + "a.0000000000000000002"}
	next := key{"preferences", historyPrefix + "a.0000000000000000003"}
	left := snapshot{
		entry: changed(before, `{"due_at":"new","revision":2}`),
		event: sample(`{"value":{"event":"changed","revision":2,"fromDueAt":"old","dueAt":"new"}}`),
	}
	right := snapshot{
		entry: changed(before, `{"done_at":"today","revision":2}`),
		event: sample(`{"value":{"event":"completed","result":"delivered","revision":2,"fromDueAt":"old","dueAt":"old"}}`),
	}
	p := reconcile(left, right, base)
	if p.conflicts() != 0 || p[next] == nil || !equal(p[event].target, left[event]) {
		t.Fatal("expected to retain both events")
	}
	done := sample(string(p[next].target["value"]))
	if done.revision() != 3 || done.text("result") != "delivered" || done.text("fromDueAt") != "new" || done.text("dueAt") != "new" {
		t.Fatalf("invalid completion snapshot %s", done)
	}
	right[event] = sample(`{"value":{"event":"completed","revision":2,"fromDueAt":"different"}}`)
	if p := reconcile(left, right, base); p.conflicts() != 1 || !p[entry].blocked() {
		t.Fatal("cannot assume the same previous state")
	}
}

func TestDeleteAgainstNewReference(t *testing.T) {
	person, task := key{"people", "p"}, key{"entries", "t"}
	p := sample(`{"name":"test"}`)
	r := sample(`{"owner_id":"p","revision":1}`)
	plan := reconcile(snapshot{}, snapshot{person: p, task: r}, baselineOf(snapshot{person: p}))
	if !plan[person].blocked() || !plan[task].blocked() {
		t.Fatal("deletion must not drop a new owner or restore the deleted record")
	}
}

func TestGrowthLinkConflicts(t *testing.T) {
	person := key{"people", "p"}
	x, y := key{"projects", "x"}, key{"projects", "y"}
	request := key{"preferences", "system.growth.v1.g"}
	active := sample(`{"name":"test","archived_at":null}`)
	project := sample(`{"jira_key":"ABC"}`)
	base := baselineOf(snapshot{person: active})
	growth := sample(`{"value":{"id":"g","personId":"p","revision":1}}`)
	t.Run("independent jira collision", func(t *testing.T) {
		p := reconcile(snapshot{person: active, x: project, request: growth}, snapshot{person: active, y: project}, base)
		if !p[x].blocked() || !p[y].blocked() || p[request].blocked() || p[person].blocked() ||
			!equal(p[request].after(0), growth) || !equal(p[request].after(1), growth) {
			t.Fatal("a project conflict must not block an independent request")
		}
	})
	t.Run("concurrent archive", func(t *testing.T) {
		archived := changed(active, `{"archived_at":"2031-02-20"}`)
		p := reconcile(snapshot{person: archived}, snapshot{person: active, request: growth}, base)
		if !p[person].blocked() || !p[request].blocked() || p[request].after(0) != nil ||
			!equal(p[request].after(1), growth) || !equal(p[person].after(1), active) {
			t.Fatal("a new request must not be linked to a concurrently archived person")
		}
	})
	t.Run("existing link", func(t *testing.T) {
		archived := changed(active, `{"archived_at":"2031-02-20"}`)
		p := reconcile(snapshot{person: archived, request: growth}, snapshot{person: active, request: growth},
			baselineOf(snapshot{person: active, request: growth}))
		if p.conflicts() != 0 || !equal(p[person].after(1), archived) {
			t.Fatal("an existing relationship must survive archival")
		}
	})
}
