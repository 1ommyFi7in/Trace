package store

import (
	"fmt"
	"strings"

	"local/trace/internal/searchquery"
)

// These are the only SQL fragments substituted below. Each document
// expression matches its partial GIN indexes in 002_search.sql.
type searchSource struct {
	target   searchquery.Target
	columns  string
	document string
	from     string
	filter   string
}

var (
	sharedSearchSQL        = buildSearchSQL(false, false)
	sharedSearchPreviewSQL = buildSearchSQL(true, false)
	growthSearchSQL        = buildSearchSQL(false, true)
	growthSearchPreviewSQL = buildSearchSQL(true, true)
)

func buildSearchSQL(preview, includeGrowth bool) string {
	sources := []searchSource{
		{searchquery.Person, "name AS title, role AS subtitle, '' AS kind, false AS completed",
			"name || ' ' || role", "public.people", "archived_at IS NULL"},
		{searchquery.Project, "title, coalesce(jira_key, '') AS subtitle, '' AS kind, false AS completed",
			"title || ' ' || coalesce(jira_key, '')", "public.projects", "archived_at IS NULL"},
		{searchquery.Entry, "CASE WHEN NOT private THEN body END AS title, '' AS subtitle, kind, done_at IS NOT NULL AS completed",
			"CASE WHEN NOT private THEN body END", "public.entries", "NOT private AND ($7::text = '' OR kind = $7)"},
	}
	var branches []string
	for _, source := range sources {
		branches = append(branches, source.selectCandidates())
	}
	if includeGrowth {
		branches = append(branches, growthCandidatesSQL)
	}
	statement := searchInputSQL + strings.Join(branches, "\nUNION ALL\n") + searchPageSQL
	if preview {
		statement += searchPreviewSQL
	} else {
		statement += " FROM snippets"
	}
	return statement + " ORDER BY rank, score, ordinal, snippets.id"
}

// Only the opt-in search reads these preferences. Keep request text inside
// PostgreSQL and use a single rank for every match to hide its location.
const growthCandidatesSQL = `
		SELECT (g.value->>'id')::uuid AS id, 4 AS ordinal,
		       concat_ws(' ', g.value->>'notes', g.value->>'materials') AS title,
		       concat_ws(' ', person.name, g.value->>'gradeFrom', g.value->>'gradeTo',
		                 g.value->>'professionFrom', g.value->>'professionTo') AS subtitle,
		       '' AS kind, false AS completed,
		       concat_ws(' ', g.value->>'notes', g.value->>'materials', person.name,
		                 g.value->>'gradeFrom', g.value->>'gradeTo',
		                 g.value->>'professionFrom', g.value->>'professionTo') AS document
		FROM public.preferences g
		LEFT JOIN public.people person ON person.id = (g.value->>'personId')::uuid
		WHERE g.key LIKE '` + GrowthPrefix + `%' AND ($6::int = 0 OR $6 = 4)`

const searchInputSQL = `
	WITH input AS NOT MATERIALIZED (
		SELECT plainto_tsquery('pg_catalog.russian'::regconfig, nullif($4::text, '')) AS ru,
		       plainto_tsquery('pg_catalog.english'::regconfig, nullif($5::text, '')) AS en
	), candidates AS (
`

func (source searchSource) selectCandidates() string {
	// Search the combined document for an indexable superset. The final
	// strpos checks reject hex matches between bytes and across fields.
	return fmt.Sprintf(`
		SELECT id, %[1]d AS ordinal, %[2]s, %[3]s AS document
		FROM %[4]s CROSS JOIN input
		WHERE %[5]s AND ($6::int = 0 OR $6 = %[1]d)
		  AND (
		    octet_length($1::text) = 1
		    OR public.trace_search_hex(lower((%[3]s) COLLATE pg_catalog.pg_c_utf8))
		       LIKE '%%' || public.trace_search_hex($1) || '%%'
		    OR (%[6]s)
		  )`, source.target, source.columns, source.document, source.from, source.filter, wordMatch(source.document))
}

// The vector expressions must stay identical to the migration's indexes.
func searchVector(language, document string) string {
	return fmt.Sprintf("to_tsvector('pg_catalog.%s'::regconfig, lower(left(%s, 65536) COLLATE pg_catalog.pg_c_utf8))", language, document)
}

// An empty tsquery (including a stop-word-only query) cannot match by
// itself. With mixed languages, require all nonempty groups.
func wordMatch(document string) string {
	return fmt.Sprintf(`
		(coalesce(numnode(ru), 0) > 0 OR coalesce(numnode(en), 0) > 0)
		AND (coalesce(numnode(ru), 0) = 0 OR %s @@ ru)
		AND (coalesce(numnode(en), 0) = 0 OR %s @@ en)`, searchVector("russian", document), searchVector("english", document))
}

var searchPageSQL = `
	), folded AS (
		SELECT candidates.*, lower(title COLLATE pg_catalog.pg_c_utf8) AS primary_text,
		       lower(subtitle COLLATE pg_catalog.pg_c_utf8) AS secondary_text
		FROM candidates
		OFFSET 0
	), hits AS (
		SELECT folded.*, strpos(primary_text, $1) AS primary_pos,
		       strpos(secondary_text, $1) AS secondary_pos
		FROM folded
		WHERE NOT EXISTS (
			SELECT FROM unnest($2::text[]) AS phrase
			WHERE strpos(primary_text, phrase) = 0 AND strpos(secondary_text, phrase) = 0
		) AND NOT EXISTS (
			SELECT FROM unnest($3::text[]) AS excluded
			WHERE strpos(primary_text, excluded) > 0 OR strpos(secondary_text, excluded) > 0
		)
		OFFSET 0
	), ranked AS (
		SELECT id, ordinal, title, subtitle, kind, completed, primary_pos,
		       CASE
		         WHEN ordinal = 4 THEN 6
		         WHEN primary_text = $1 OR secondary_text = $1 THEN 0
		         WHEN primary_pos = 1 THEN 1
		         WHEN secondary_pos = 1 THEN 2
		         WHEN primary_pos > 0 THEN 3
		         WHEN secondary_pos > 0 THEN 4
		         ELSE 5
		       END AS rank,
		       -- Only stem matches use ts_rank. Negating the score keeps the
		       -- whole key ascending for both ORDER BY and the cursor.
		       CASE
		         WHEN primary_pos > 0 OR secondary_pos > 0 THEN 0::real
		         WHEN ordinal = 4 AND (` + wordMatch("document") + `) THEN 0::real
		         WHEN ` + wordMatch("document") + ` THEN
		           -coalesce(ts_rank(` + searchVector("russian", "document") + `, ru, 32), 0::real)
		           -coalesce(ts_rank(` + searchVector("english", "document") + `, en, 32), 0::real)
		       END AS score
		FROM hits CROSS JOIN input
		OFFSET 0
	), page AS (
		SELECT *
		FROM ranked
		WHERE score IS NOT NULL
		  AND ($11::uuid IS NULL OR (rank, score, ordinal, id) > ($8::int, $9::real, $10::int, $11::uuid))
		ORDER BY rank, score, ordinal, id
		LIMIT $12::int
	), snippets AS (
		SELECT page.*, greatest(1, CASE WHEN ordinal = 3 AND rank = 5 THEN
		    ` + wordPositionSQL + `
		    ELSE primary_pos END - 48) AS snippet_start
		FROM page
		OFFSET 0
	)
	SELECT snippets.id::text, (ARRAY['person','project','entry','growth'])[ordinal],
	       CASE WHEN ordinal = 4 THEN ''
	            WHEN ordinal = 3 THEN
	         CASE WHEN snippet_start > 1 THEN '…' ELSE '' END
	         || substring(snippets.title FROM snippet_start FOR 240)
	         || CASE WHEN length(substring(snippets.title FROM snippet_start FOR 241)) = 241
	                 THEN '…' ELSE '' END
	       ELSE left(snippets.title, 512) END,
	       CASE WHEN ordinal = 4 THEN '' ELSE left(subtitle, 512) END,
	       snippets.kind, completed, rank, score, ordinal`

// Enrich only the bounded page, in the same statement and snapshot as the
// text match. A UUID alone is ambiguous across the three source tables.
const searchPreviewSQL = `, CASE WHEN ordinal <> 4 THEN details.preview END
	FROM snippets
	LEFT JOIN public.entries e ON snippets.ordinal = 3 AND e.id = snippets.id AND NOT e.private
	LEFT JOIN public.projects project ON snippets.ordinal = 2 AND project.id = snippets.id AND project.archived_at IS NULL
	LEFT JOIN LATERAL (
		SELECT jsonb_build_object(
			'text', left(snippets.title, 512) || CASE WHEN substring(snippets.title FROM 513 FOR 1) <> '' THEN '…' ELSE '' END,
			'related', coalesce(jsonb_agg(jsonb_build_object(
				'id', link.id, 'type', link.type, 'title', left(link.title, 128)
			) ORDER BY link.priority, link.id), '[]'::jsonb)
		) AS preview
		FROM (
			SELECT 1 AS priority, p.id, 'project' AS type, p.title
			FROM public.projects p
			WHERE p.id = e.project_id AND p.archived_at IS NULL
			UNION ALL
			SELECT 2, person.id, 'person', person.name
			FROM public.people person
			WHERE person.id = coalesce(e.owner_id, project.lead_id) AND person.archived_at IS NULL
			UNION ALL
			SELECT 3, person.id, 'person', person.name
			FROM public.participants ep
			JOIN public.people person ON person.id = ep.person_id AND person.archived_at IS NULL
			WHERE ep.entry_id = e.id AND ep.person_id IS DISTINCT FROM e.owner_id
			ORDER BY priority, id LIMIT 6
		) AS link
	) AS details ON snippets.ordinal <> 4`

// A stem-only hit may have no literal occurrence. Locate a matching word
// only on the returned page, using a fixed pattern and the same dictionaries.
const wordPositionSQL = `(
	SELECT strpos(lower(title COLLATE pg_catalog.pg_c_utf8), word[1])
	FROM regexp_matches(lower(left(title, 65536) COLLATE pg_catalog.pg_c_utf8),
	                    '[[:alnum:]]+', 'g') AS word
	WHERE tsvector_to_array(to_tsvector('pg_catalog.russian'::regconfig, word[1]))
	          && tsvector_to_array(to_tsvector('pg_catalog.russian'::regconfig, $4))
	   OR tsvector_to_array(to_tsvector('pg_catalog.english'::regconfig, word[1]))
	          && tsvector_to_array(to_tsvector('pg_catalog.english'::regconfig, $5))
	LIMIT 1
)`
