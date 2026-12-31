package replica

import (
	"bytes"
	"encoding/json"
	"fmt"
)

const historyPrefix = "system.entries.history."

// Both helpers can append revision N to a commitment while disconnected.
// When they edited separate fields from the same state, keep the local event
// at N, then apply the remote delta at the merged N+1. Never guess intermediate
// states for divergent longer histories or replace completion evidence.
func (p plan) mergeHistory(k key, base baseline) bool {
	c := p[k]
	id := owner(k, nil)
	e := p[key{"entries", id}]
	if e == nil || e.blocked() || e.target == nil || string(e.target["private"]) != "false" {
		return false
	}
	n := e.before[0].revision()
	if n < 1 || n != e.before[1].revision() || e.target.revision() != n+1 ||
		k.id != fmt.Sprintf("%s%s.%019d", historyPrefix, id, n) {
		return false
	}
	next := key{"preferences", fmt.Sprintf("%s%s.%019d", historyPrefix, id, n+1)}
	if p[next] != nil || base[next.digest()] != nil {
		return false
	}
	var l, r row
	if json.Unmarshal(c.before[0]["value"], &l) != nil || json.Unmarshal(c.before[1]["value"], &r) != nil ||
		l.revision() != n || r.revision() != n {
		return false
	}
	for _, event := range []row{l, r} {
		switch event.text("event") {
		case "changed", "completed", "reopened":
		default:
			return false
		}
	}
	if l.text("event") != "changed" && r.text("event") != "changed" {
		return false
	}
	for field, from := range map[string]string{"dueAt": "fromDueAt", "followUpAt": "fromFollowUpAt", "ownerId": "fromOwnerId"} {
		if !bytes.Equal(l[from], r[from]) {
			return false
		}
		if bytes.Equal(l[from], l[field]) {
			continue
		}
		if !bytes.Equal(r[from], r[field]) {
			return false
		}
		if v := l[field]; v != nil {
			r[from], r[field] = v, v
		} else {
			delete(r, from)
			delete(r, field)
		}
	}
	r["revision"] = e.target["revision"]
	value, err := json.Marshal(r)
	if err != nil {
		return false
	}
	c.target = c.before[0]
	name, _ := json.Marshal(next.id)
	p[next] = &change{target: row{"key": name, "value": value}, unit: e.unit}
	return true
}
