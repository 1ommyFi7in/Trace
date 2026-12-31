// Package replica reconciles two trusted copies of a Trace workspace.
package replica

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"maps"
	"math"
	"strconv"
	"strings"
)

// Postgres supplies canonical jsonb, in UTC on both connections. RawMessage
// keeps bigint revisions and arbitrary preference values lossless.
type row map[string]json.RawMessage
type key struct{ table, id string }
type snapshot map[key]row
type marks map[string]string
type baseline map[string]marks

func digest(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func (k key) digest() string { return digest([]byte(k.table + "\x00" + k.id)) }

func fingerprint(r row) marks {
	if r == nil {
		return nil
	}
	m := make(marks, len(r))
	for field, raw := range r {
		m[field] = digest(raw)
	}
	return m
}

func equal(a, b row) bool {
	return maps.EqualFunc(a, b, func(x, y json.RawMessage) bool { return bytes.Equal(x, y) })
}
func (r row) text(field string) string {
	var s string
	if raw := r[field]; len(raw) != 0 {
		_ = json.Unmarshal(raw, &s)
	}
	return s
}

func (r row) revision() int64 {
	n, _ := strconv.ParseInt(string(r["revision"]), 10, 64)
	return n
}

// Entries, their files, participants, completion results and idempotency
// keys form one unit: a visibility conflict must also quarantine its files.
type group struct {
	blocked bool
	changed [2]bool
}

type change struct {
	before [2]row
	target row
	unit   *group
}

func (c *change) blocked() bool { return c.unit.blocked }
func (c *change) after(side int) row {
	if c == nil {
		return nil
	}
	if c.blocked() {
		return c.before[side]
	}
	return c.target
}

type plan map[key]*change

func (p plan) conflicts() int {
	units := map[*group]bool{}
	for _, c := range p {
		if c.blocked() {
			units[c.unit] = true
		}
	}
	return len(units)
}

func owner(k key, r row) string {
	switch k.table {
	case "participants", "attachments":
		return r.text("entry_id")
	case "preferences":
		for _, prefix := range []string{"system.entries.create.", "system.entries.goalResult.", "system.meeting.create.", historyPrefix} {
			if suffix, ok := strings.CutPrefix(k.id, prefix); ok {
				id, _, _ := strings.Cut(suffix, ".")
				return id
			}
		}
	}
	return ""
}

func reconcile(left, right snapshot, base baseline) plan {
	p := plan{}
	for side, rows := range [2]snapshot{left, right} {
		for k, r := range rows {
			if p[k] == nil {
				p[k] = &change{unit: &group{}}
			}
			p[k].before[side] = r
		}
	}
	for k, c := range p {
		l, r := c.before[0], c.before[1]
		a, b := owner(k, l), owner(k, r)
		if a != "" && b != "" && a != b {
			// A file cannot be moved between records by a sync.
			for _, id := range []string{a, b} {
				if e := p[key{"entries", id}]; e != nil {
					e.unit.blocked = true
				}
			}
		}
		if a == "" {
			a = b
		}
		if e := p[key{"entries", a}]; e != nil {
			c.unit = e.unit
		}
	}
	var collisions []key
	for k, c := range p {
		l, r := c.before[0], c.before[1]
		old := base[k.digest()]
		lm, rm := fingerprint(l), fingerprint(r)
		a, b := !maps.Equal(lm, old), !maps.Equal(rm, old)
		c.unit.changed[0] = c.unit.changed[0] || a
		c.unit.changed[1] = c.unit.changed[1] || b
		switch {
		case equal(l, r), !b:
			c.target = l
		case !a:
			c.target = r
		case old != nil && l != nil && r != nil && (k.table == "entries" || k.table == "people" || k.table == "projects"):
			c.target = mergeFields(k.table, l, r, lm, rm, old)
			if c.target == nil {
				c.unit.blocked = true
			}
		case old == nil && l != nil && r != nil && k.table == "preferences" && strings.HasPrefix(k.id, historyPrefix):
			collisions = append(collisions, k)
		default:
			c.unit.blocked = true
		}
	}
	for k, c := range p {
		if k.table != "entries" || c.unit.changed != [2]bool{true, true} {
			continue
		}
		l, r := c.before[0], c.before[1]
		// Deletion or reclassification versus an edit to any member.
		if l == nil || r == nil || !bytes.Equal(l["private"], r["private"]) || !bytes.Equal(l["kind"], r["kind"]) {
			c.unit.blocked = true
		}
	}
	for _, k := range collisions {
		if !p.mergeHistory(k, base) {
			p[k].unit.blocked = true
		}
	}
	p.guardLinks()
	return p
}

func mergeFields(table string, l, r row, lm, rm, base marks) row {
	out := maps.Clone(l)
	for f, original := range base {
		if table == "entries" && (f == "revision" || f == "updated_at") {
			continue
		}
		switch {
		case lm[f] == rm[f], rm[f] == original:
		case lm[f] == original:
			out[f] = r[f]
		default:
			return nil
		}
	}
	if table != "entries" {
		return out
	}
	// A retry after just the remote commit must reuse the revision already
	// containing both edits. Otherwise synthesize one optimistic-lock step.
	newest := l
	if r.revision() > l.revision() || (r.revision() == l.revision() && r.text("updated_at") > l.text("updated_at")) {
		newest = r
	}
	for _, f := range []string{"revision", "updated_at"} {
		if raw := newest[f]; raw != nil {
			out[f] = raw
		}
	}
	if equal(out, newest) && l.revision() != r.revision() {
		return out
	}
	if newest.revision() == math.MaxInt64 {
		return nil
	}
	out["revision"] = json.RawMessage(strconv.FormatInt(newest.revision()+1, 10))
	if l.text("updated_at") > r.text("updated_at") {
		out["updated_at"] = l["updated_at"]
	} else if r["updated_at"] != nil {
		out["updated_at"] = r["updated_at"]
	}
	return out
}
