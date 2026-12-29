-- PostgreSQL 17, psql -X -v ON_ERROR_STOP=1 -U postgres -d DATABASE -f import.sql
-- Pass -v trace_database=DATABASE and -v trace_workspace=UUID.
-- Standard input: UTF-8 CSV (table_name, JSON object), with no header.
-- JSON keys match the application table columns. For bytea use "\x" and hex.
-- By default always ROLLBACK. The CLI holds the transaction open while
-- saving a backup, then can send COMMIT after confirming the fingerprint.
\set ON_ERROR_STOP on
\set QUIET on
\encoding UTF8
BEGIN;
-- The local postgres session disables diagnostic logging before loading data.
-- All subsequent database work runs with the application's permissions.
SET LOCAL log_statement = 'none';
SET LOCAL log_min_duration_statement = -1;
SET LOCAL log_min_duration_sample = -1;
SET LOCAL log_transaction_sample_rate = 0;
SET LOCAL log_duration = off;
SET LOCAL log_min_messages = 'panic';
SET LOCAL log_min_error_statement = 'panic';
SET LOCAL ROLE trace_app;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL timezone = 'UTC';
SET LOCAL statement_timeout = '120s';
SET LOCAL lock_timeout = '5s';
SET LOCAL idle_in_transaction_session_timeout = '15min';

-- Allow pg_dump to take ACCESS SHARE while preventing other writers from
-- changing the state preserved by the pre-commit backup.
LOCK TABLE public.trace_meta, public.people, public.projects, public.entries,
           public.participants, public.attachments, public.preferences
IN SHARE ROW EXCLUSIVE MODE;

SELECT current_database() = :'trace_database'
       AND current_setting('server_version_num')::integer / 10000 = 17
       AND EXISTS (
           SELECT 1 FROM public.trace_meta
           WHERE singleton AND product = 'Trace' AND schema_version = 3
             AND workspace_id = :'trace_workspace'::uuid
       ) AS context_ok
\gset
\if :context_ok
\else
DO $$BEGIN RAISE EXCEPTION 'IMPORT_CONTEXT'; END$$;
\endif

CREATE TEMP TABLE incoming (kind text NOT NULL CHECK
    (kind IN ('people', 'projects', 'entries', 'participants', 'attachments')), row jsonb NOT NULL);
\copy incoming FROM PSTDIN WITH (FORMAT csv, ENCODING 'UTF8')

CREATE TEMP TABLE incoming_people AS
    SELECT r.* FROM incoming i
    CROSS JOIN LATERAL jsonb_populate_record(NULL::public.people, i.row) r WHERE i.kind = 'people';
ALTER TABLE incoming_people ADD PRIMARY KEY (id);
CREATE TEMP TABLE incoming_projects AS
    SELECT r.* FROM incoming i
    CROSS JOIN LATERAL jsonb_populate_record(NULL::public.projects, i.row) r WHERE i.kind = 'projects';
ALTER TABLE incoming_projects ADD PRIMARY KEY (id);
CREATE TEMP TABLE incoming_entries AS
    SELECT r.* FROM incoming i
    CROSS JOIN LATERAL jsonb_populate_record(NULL::public.entries, i.row) r WHERE i.kind = 'entries';
ALTER TABLE incoming_entries ADD PRIMARY KEY (id);
CREATE TEMP TABLE incoming_participants AS
    SELECT r.* FROM incoming i
    CROSS JOIN LATERAL jsonb_populate_record(NULL::public.participants, i.row) r WHERE i.kind = 'participants';
ALTER TABLE incoming_participants ADD PRIMARY KEY (entry_id, person_id);
CREATE TEMP TABLE incoming_attachments AS
    SELECT r.* FROM incoming i
    CROSS JOIN LATERAL jsonb_populate_record(NULL::public.attachments, i.row) r WHERE i.kind = 'attachments';
ALTER TABLE incoming_attachments ADD PRIMARY KEY (id);
DROP TABLE incoming;

CREATE TEMP VIEW active_people AS
    SELECT id FROM public.people WHERE archived_at IS NULL
    UNION ALL SELECT id FROM incoming_people WHERE archived_at IS NULL;
CREATE TEMP VIEW active_projects AS
    SELECT id FROM public.projects WHERE archived_at IS NULL
    UNION ALL SELECT id FROM incoming_projects WHERE archived_at IS NULL;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM incoming_people
               WHERE archived_at IS NOT NULL OR name IS NULL OR btrim(name) = '' OR role IS NULL
                  OR team IS NULL OR char_length(team) > 160)
       OR EXISTS (SELECT 1 FROM incoming_projects p
                  WHERE p.archived_at IS NOT NULL OR p.title IS NULL OR btrim(p.title) = ''
                     OR p.state IS NULL OR p.state NOT IN ('planned','active','paused','done')
                     OR (p.lead_id IS NOT NULL AND
                      NOT EXISTS (SELECT 1 FROM active_people a WHERE a.id = p.lead_id)))
       OR EXISTS (SELECT 1 FROM incoming_projects WHERE jira_key IS NOT NULL
                  GROUP BY jira_key HAVING count(*) > 1)
       OR EXISTS (SELECT 1 FROM incoming_entries e
                  LEFT JOIN incoming_entries p ON p.id = e.parent_id
                  WHERE e.body IS NULL OR btrim(e.body) = '' OR octet_length(e.body) > 16384
                     OR e.kind IS NULL OR e.kind NOT IN ('inbox','action','waiting','decision','meeting','feedback','risk','goal')
                     OR (e.kind = 'waiting' AND e.owner_id IS NULL)
                     OR e.private IS NULL OR (e.kind IN ('feedback', 'goal') AND NOT e.private)
                     OR (e.parent_id IS NOT NULL AND
                         (p.id IS NULL OR (p.private AND NOT e.private)))
                     OR (e.owner_id IS NOT NULL AND
                         NOT EXISTS (SELECT 1 FROM active_people a WHERE a.id = e.owner_id))
                     OR (e.project_id IS NOT NULL AND
                         NOT EXISTS (SELECT 1 FROM active_projects a WHERE a.id = e.project_id)))
       OR EXISTS (SELECT 1 FROM incoming_participants p
                  WHERE NOT EXISTS (SELECT 1 FROM incoming_entries e WHERE e.id = p.entry_id)
                     OR NOT EXISTS (SELECT 1 FROM active_people a WHERE a.id = p.person_id))
       OR EXISTS (SELECT 1 FROM incoming_attachments a
                  WHERE NOT EXISTS (SELECT 1 FROM incoming_entries e WHERE e.id = a.entry_id)
                     OR a.filename IS NULL OR btrim(a.filename) = '' OR a.content_type IS NULL OR a.content IS NULL
                     OR a.filename IN ('.', '..') OR a.filename ~ '[/\\[:cntrl:]]'
                     OR octet_length(a.content) > 10485760)
    THEN RAISE EXCEPTION 'IMPORT_INVALID'; END IF;

    IF EXISTS (
        WITH RECURSIVE reachable(id) AS (
            SELECT id FROM incoming_entries WHERE parent_id IS NULL
            UNION ALL
            SELECT e.id FROM incoming_entries e JOIN reachable r ON e.parent_id = r.id
        )
        SELECT id FROM incoming_entries EXCEPT SELECT id FROM reachable
    ) THEN RAISE EXCEPTION 'IMPORT_CYCLE'; END IF;
END
$$;

-- Exact comparisons protect edited Trace rows. A missing timestamp in the
-- source matches the generated creation time from the first successful run.
CREATE TEMP VIEW comparisons AS
    SELECT 'people' AS kind, p.id IS NOT NULL AS present, p IS NOT DISTINCT FROM i AS equal
    FROM incoming_people i LEFT JOIN public.people p USING (id)
    UNION ALL
    SELECT 'projects', p.id IS NOT NULL OR j.id IS NOT NULL,
           p IS NOT DISTINCT FROM i
           AND j.id IS NULL
    FROM incoming_projects i LEFT JOIN public.projects p USING (id)
    LEFT JOIN public.projects j ON j.jira_key = i.jira_key AND j.id <> i.id
    UNION ALL
    SELECT 'entries', e.id IS NOT NULL,
           ROW(e.kind,e.body,e.project_id,e.owner_id,e.parent_id,e.private,e.due_at,e.follow_up_at,e.done_at,
               e.created_at,e.updated_at,e.revision,e.duration_minutes,e.meeting_type)
           IS NOT DISTINCT FROM
           ROW(i.kind,i.body,i.project_id,i.owner_id,i.parent_id,i.private,i.due_at,i.follow_up_at,i.done_at,
               COALESCE(i.created_at,e.created_at),COALESCE(i.updated_at,i.created_at,e.created_at),1::bigint,
               i.duration_minutes,i.meeting_type)
           AND NOT EXISTS (
                SELECT person_id FROM public.participants WHERE entry_id = i.id
                EXCEPT SELECT person_id FROM incoming_participants WHERE entry_id = i.id
           )
           AND NOT EXISTS (
                SELECT person_id FROM incoming_participants WHERE entry_id = i.id
                EXCEPT SELECT person_id FROM public.participants WHERE entry_id = i.id
           )
           AND NOT EXISTS (
                SELECT id FROM incoming_attachments WHERE entry_id = i.id
                EXCEPT SELECT id FROM public.attachments WHERE entry_id = i.id
           )
    FROM incoming_entries i LEFT JOIN public.entries e USING (id)
    UNION ALL
    SELECT 'participants', p.entry_id IS NOT NULL, p.entry_id IS NOT NULL
    FROM incoming_participants i LEFT JOIN public.participants p USING (entry_id, person_id)
    UNION ALL
    SELECT 'attachments', a.id IS NOT NULL, a IS NOT DISTINCT FROM i
    FROM incoming_attachments i LEFT JOIN public.attachments a USING (id);

CREATE TEMP TABLE change_counts AS
SELECT kinds.kind,
       count(*) FILTER (WHERE c.present IS FALSE) AS new,
       count(*) FILTER (WHERE c.present AND c.equal) AS repeated,
       count(*) FILTER (WHERE c.present AND NOT c.equal) AS conflict
FROM (VALUES ('people'), ('projects'), ('entries'), ('participants'), ('attachments')) kinds(kind)
LEFT JOIN comparisons c USING (kind)
GROUP BY kinds.kind;

SELECT EXISTS (SELECT 1 FROM change_counts WHERE conflict > 0) AS conflict
\gset
SELECT jsonb_object_agg(kind, jsonb_build_object('new',new,'repeated',repeated,'conflict',conflict)) AS changes
FROM change_counts;

-- TRACE_IMPORT_WRITE
\if :{?trace_cli}
\if :conflict
\else
INSERT INTO public.people
    SELECT i.* FROM incoming_people i WHERE NOT EXISTS (SELECT 1 FROM public.people p WHERE p.id = i.id);
INSERT INTO public.projects
    SELECT i.* FROM incoming_projects i WHERE NOT EXISTS (SELECT 1 FROM public.projects p WHERE p.id = i.id);
INSERT INTO public.entries
    SELECT id,kind,body,project_id,owner_id,parent_id,private,due_at,follow_up_at,done_at,
           COALESCE(created_at,transaction_timestamp()),
           COALESCE(updated_at,created_at,transaction_timestamp()),1,duration_minutes,meeting_type
    FROM incoming_entries i WHERE NOT EXISTS (SELECT 1 FROM public.entries e WHERE e.id = i.id);
INSERT INTO public.participants
    SELECT i.* FROM incoming_participants i WHERE NOT EXISTS
    (SELECT 1 FROM public.participants p WHERE p.entry_id = i.entry_id AND p.person_id = i.person_id);
INSERT INTO public.attachments
    SELECT i.* FROM incoming_attachments i WHERE NOT EXISTS (SELECT 1 FROM public.attachments a WHERE a.id = i.id);
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM comparisons WHERE NOT present OR NOT equal)
    THEN RAISE EXCEPTION 'IMPORT_VERIFY'; END IF;
END
$$;
\endif
\else
ROLLBACK;
\endif
