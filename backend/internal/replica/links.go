package replica

import (
	"encoding/json"
	"strings"

	"local/trace/internal/store"
)

func growthLinks(r row) row {
	var value row
	if r != nil && json.Unmarshal(r["value"], &value) == nil {
		return value
	}
	return nil
}

// A blocked row retains its own version on each side. Recheck both proposed
// graphs until no additional row depends on a change that cannot be applied.
func (p plan) guardLinks() {
	for {
		changed := false
		block := func(items ...*change) {
			for _, c := range items {
				if c != nil && !c.blocked() {
					c.unit.blocked = true
					changed = true
				}
			}
		}
		for side := range 2 {
			projects := map[string]*change{}
			parents := map[string]string{}
			for k, c := range p {
				r := c.after(side)
				if r == nil {
					continue
				}
				before := c.before
				isGrowth := k.table == "preferences" && strings.HasPrefix(k.id, store.GrowthPrefix)
				if isGrowth {
					r = growthLinks(r)
					if r.text("personId") == "" {
						block(c)
						continue
					}
					for i := range before {
						before[i] = growthLinks(before[i])
					}
				}
				link := func(field, table string) {
					id := r.text(field)
					if id == "" {
						return
					}
					dst := p[key{table, id}]
					target := dst.after(side)
					if target == nil {
						block(c, dst)
						return
					}
					// Respect existing archived associations and hidden parents.
					// Never create a new link that was invalid on both replicas.
					if target.text("archived_at") != "" || (field == "parent_id" && string(r["private"]) == "false" && string(target["private"]) == "true") {
						for i := range 2 {
							old := dst.before[i]
							if before[i].text(field) == id && old != nil &&
								old.text("archived_at") == target.text("archived_at") &&
								string(old["private"]) == string(target["private"]) &&
								(field != "parent_id" || string(before[i]["private"]) == string(r["private"])) {
								return
							}
						}
						block(c, dst)
					}
				}
				switch k.table {
				case "preferences":
					if isGrowth {
						link("personId", "people")
					}
				case "projects":
					link("lead_id", "people")
					if jira := string(r["jira_key"]); jira != "" && jira != "null" {
						if prior := projects[jira]; prior != nil {
							block(c, prior)
						}
						projects[jira] = c
					}
				case "entries":
					link("owner_id", "people")
					link("project_id", "projects")
					link("parent_id", "entries")
					parents[k.id] = r.text("parent_id")
				case "participants":
					link("person_id", "people")
					link("entry_id", "entries")
				case "attachments":
					link("entry_id", "entries")
				}
			}
			// Each row has at most one parent. Mark just the cycle, not all
			// descendants (e.g. simultaneous edits A→B and B→A).
			seen := map[string]string{}
			for start := range parents {
				id := start
				for id != "" && seen[id] == "" {
					seen[id] = start
					id = parents[id]
				}
				if id != "" && seen[id] == start {
					block(p[key{"entries", id}])
					for next := parents[id]; next != id; next = parents[next] {
						block(p[key{"entries", next}])
					}
				}
			}
		}
		if !changed {
			return
		}
	}
}
