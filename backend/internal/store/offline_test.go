package store

import (
	"errors"
	"reflect"
	"testing"
	"time"
)

func TestOfflineApplyEditsOnlyBodyAndDeadlineOfSameSharedKind(t *testing.T) {
	project, owner, parent, category, duration := "project", "owner", "parent", "planning", 45
	at := time.Date(2031, 3, 5, 14, 0, 0, 0, time.UTC)
	current := Entry{EntryFields: EntryFields{
		Kind: "meeting", Body: "Черновик", ProjectID: &project, OwnerID: &owner, ParentID: &parent,
		Participants: []string{owner}, DueAt: &at, FollowUpAt: &at, MeetingType: &category, DurationMinutes: &duration,
	}, DoneAt: &at, Revision: 7}
	change := OfflineChange{Kind: current.Kind, Body: "Согласовано", ExpectedRevision: 7, Completed: true}
	updated, err := change.edit(current)
	want := current.EntryFields
	want.Body, want.DueAt = change.Body, nil
	if err != nil || !reflect.DeepEqual(updated, want) {
		t.Fatalf("edit changed unrelated fields: %+v, %v", updated, err)
	}
	current.Private = true
	if _, err := change.edit(current); !errors.Is(err, ErrEntryConflict) {
		t.Fatal("private edit accepted")
	}
	current.Private, current.Kind = false, "action"
	if _, err := change.edit(current); !errors.Is(err, ErrEntryConflict) {
		t.Fatal("kind change accepted")
	}
}

func TestOfflineApplyCreationReplayUsesCurrentState(t *testing.T) {
	at := time.Date(2031, 3, 5, 14, 0, 0, 0, time.UTC)
	change := OfflineChange{ID: "entry", Kind: "action", Body: "Черновик", DueAt: &at, Completed: true}
	current := Entry{ID: change.ID, EntryFields: change.creationFields(), DoneAt: &at, Revision: 2}
	if !change.matchesCreation(current) {
		t.Fatal("matching completed creation rejected")
	}
	for name, modify := range map[string]func(*Entry){
		"text":        func(e *Entry) { e.Body = "Изменено" },
		"kind":        func(e *Entry) { e.Kind = "inbox" },
		"deadline":    func(e *Entry) { e.DueAt = nil },
		"state":       func(e *Entry) { e.DoneAt = nil },
		"privacy":     func(e *Entry) { e.Private = true },
		"participant": func(e *Entry) { e.Participants = []string{"owner"} },
	} {
		copy := current
		modify(&copy)
		if change.matchesCreation(copy) {
			t.Errorf("replay accepted modified %s", name)
		}
	}
}
