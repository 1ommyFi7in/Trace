package replica

import (
	"context"
	"slices"

	"github.com/jackc/pgx/v5"
)

// All identifiers below are fixed by schema 3. Use PostgreSQL's native
// composite input so dates, UUIDs, NULLs and int64 revisions round-trip.
var writes = []struct{ table, query string }{
	{"people", `INSERT INTO public.people
		SELECT * FROM jsonb_populate_recordset(NULL::public.people,$1::jsonb)
		ON CONFLICT(id) DO UPDATE SET name=excluded.name,role=excluded.role,
			archived_at=excluded.archived_at,team=excluded.team`},
	{"projects", `INSERT INTO public.projects
		SELECT * FROM jsonb_populate_recordset(NULL::public.projects,$1::jsonb)
		ON CONFLICT(id) DO UPDATE SET title=excluded.title,lead_id=excluded.lead_id,
			jira_key=excluded.jira_key,state=excluded.state,target_date=excluded.target_date,
			archived_at=excluded.archived_at`},
	{"entries", `INSERT INTO public.entries
		SELECT * FROM jsonb_populate_recordset(NULL::public.entries,$1::jsonb)
		ON CONFLICT(id) DO UPDATE SET kind=excluded.kind,body=excluded.body,
			project_id=excluded.project_id,owner_id=excluded.owner_id,parent_id=excluded.parent_id,
			private=excluded.private,due_at=excluded.due_at,follow_up_at=excluded.follow_up_at,
			done_at=excluded.done_at,created_at=excluded.created_at,updated_at=excluded.updated_at,
			revision=excluded.revision,duration_minutes=excluded.duration_minutes,meeting_type=excluded.meeting_type`},
	{"participants", `INSERT INTO public.participants
		SELECT * FROM jsonb_populate_recordset(NULL::public.participants,$1::jsonb)`},
	{"preferences", `INSERT INTO public.preferences(key,value)
		SELECT v->>'key',v->'value' FROM jsonb_array_elements($1::jsonb) v
		ON CONFLICT(key) DO UPDATE SET value=excluded.value`},
}

func (p plan) apply(ctx context.Context, dst, src pgx.Tx, side int) (bool, error) {
	save := map[string][]row{}
	remove := map[string][]string{}
	var release []string
	for k, c := range p {
		if c.blocked() || equal(c.before[side], c.target) {
			continue
		}
		if k.table == "projects" && string(c.before[side]["jira_key"]) != string(c.target["jira_key"]) {
			release = append(release, k.id)
		}
		if c.target == nil {
			remove[k.table] = append(remove[k.table], k.id)
		} else {
			save[k.table] = append(save[k.table], c.target)
		}
	}
	if len(save)+len(remove) == 0 {
		return false, nil
	}
	// A Jira key can move between projects, including a project about to
	// disappear. Free only the affected keys within this transaction.
	if len(release) != 0 {
		if _, err := dst.Exec(ctx, "UPDATE public.projects SET jira_key=NULL WHERE id=ANY($1::text[]::uuid[])", release); err != nil {
			return false, err
		}
	}
	if ids := remove["participants"]; len(ids) != 0 {
		if _, err := dst.Exec(ctx, `DELETE FROM public.participants p USING unnest($1::text[]) k
			WHERE p.entry_id=split_part(k,'/',1)::uuid AND p.person_id=split_part(k,'/',2)::uuid`, ids); err != nil {
			return false, err
		}
	}
	if ids := remove["preferences"]; len(ids) != 0 {
		if _, err := dst.Exec(ctx, "DELETE FROM public.preferences WHERE key=ANY($1::text[])", ids); err != nil {
			return false, err
		}
	}
	save["entries"] = parentFirst(save["entries"])
	for _, w := range writes {
		for batch := range slices.Chunk(save[w.table], 128) {
			if _, err := dst.Exec(ctx, w.query, batch); err != nil {
				return false, err
			}
		}
	}
	for _, file := range save["attachments"] {
		var content []byte
		if err := src.QueryRow(ctx, "SELECT content FROM public.attachments WHERE id=$1::uuid", file.text("id")).Scan(&content); err != nil {
			return false, err
		}
		if _, err := dst.Exec(ctx, `INSERT INTO public.attachments(id,entry_id,filename,content_type,content)
			VALUES ($1::uuid,$2::uuid,$3,$4,$5)
			ON CONFLICT(id) DO UPDATE SET filename=excluded.filename,
				content_type=excluded.content_type,content=excluded.content`,
			file.text("id"), file.text("entry_id"), file.text("filename"), file.text("content_type"), content); err != nil {
			return false, err
		}
	}
	// Delete all removed entries in one statement: a parent and its children
	// may vanish together, while a surviving child may have a new parent.
	for _, table := range []string{"attachments", "entries", "projects", "people"} {
		if ids := remove[table]; len(ids) != 0 {
			if _, err := dst.Exec(ctx, "DELETE FROM public."+table+" WHERE id=ANY($1::text[]::uuid[])", ids); err != nil {
				return false, err
			}
		}
	}
	return true, nil
}

func parentFirst(entries []row) []row {
	pending := make(map[string]row, len(entries))
	for _, e := range entries {
		pending[e.text("id")] = e
	}
	out := make([]row, 0, len(entries))
	for id := range pending {
		var chain []row
		for e := pending[id]; e != nil; e = pending[id] {
			delete(pending, id)
			chain = append(chain, e)
			id = e.text("parent_id")
		}
		slices.Reverse(chain)
		out = append(out, chain...)
	}
	return out
}
