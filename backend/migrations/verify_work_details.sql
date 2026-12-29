-- Catalog-only check for startup and restored snapshots. A ledger entry
-- alone cannot guarantee that the restored columns and constraints exist.
SELECT NOT EXISTS (
  SELECT FROM (VALUES
    ('public.entries'::regclass, 'duration_minutes', 'integer'::regtype, false, 'entries_duration_minutes_check',
     '((duration_minutes >= 1) AND (duration_minutes <= 10080))'),
    ('public.entries'::regclass, 'meeting_type', 'text'::regtype, false, 'entries_meeting_type_check',
     $$(meeting_type = ANY (ARRAY['oneOnOne'::text, 'project'::text, 'retro'::text, 'planning'::text]))$$),
    ('public.people'::regclass, 'team', 'text'::regtype, true, 'people_team_check', '(char_length(team) <= 160)')
  ) AS expected(relation, column_name, data_type, required, constraint_name, expression)
  WHERE NOT EXISTS (
    SELECT FROM pg_catalog.pg_attribute AS col
    JOIN pg_catalog.pg_constraint AS chk ON chk.conrelid = col.attrelid AND chk.conkey = ARRAY[col.attnum]
    LEFT JOIN pg_catalog.pg_attrdef AS def ON def.adrelid = col.attrelid AND def.adnum = col.attnum
    WHERE col.attrelid = expected.relation AND col.attname = expected.column_name
      AND col.atttypid = expected.data_type AND col.attnotnull = expected.required
      AND col.atthasdef = expected.required AND NOT col.attisdropped
      AND pg_catalog.pg_get_expr(chk.conbin, chk.conrelid) = expected.expression
      AND (NOT expected.required OR pg_catalog.pg_get_expr(def.adbin, def.adrelid) = $$''::text$$)
      AND chk.contype = 'c' AND chk.conname = expected.constraint_name AND chk.convalidated
  )
);
