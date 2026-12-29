-- Validate the installed objects independently of the migration ledger.
-- These are PostgreSQL 17's deparsed expressions, not the original DDL.
WITH documents(table_name, predicate, source) AS (
    VALUES ('people', '(archived_at IS NULL)', $$((name || ' '::text) || role)$$),
           ('projects', '(archived_at IS NULL)', $$((title || ' '::text) || COALESCE(jira_key, ''::text))$$),
           ('entries', '(NOT private)', E'\nCASE\n    WHEN (NOT private) THEN body\n    ELSE NULL::text\nEND')
)
SELECT to_regprocedure('public.trace_search_hex(text)') IS NOT NULL
   AND EXISTS (SELECT FROM pg_catalog.pg_extension WHERE extname = 'pg_trgm'
               AND extnamespace = 'public'::regnamespace)
   AND NOT EXISTS (
     SELECT FROM documents AS docs
     CROSS JOIN (VALUES ('russian'), ('english'), ('literal')) AS modes(mode_name)
     WHERE NOT EXISTS (
       SELECT FROM pg_catalog.pg_index AS idx
       JOIN pg_catalog.pg_class AS rel ON rel.oid = idx.indexrelid
       JOIN pg_catalog.pg_am AS am ON am.oid = rel.relam
       JOIN pg_catalog.pg_opclass AS ops ON ops.oid = idx.indclass[0]
       WHERE idx.indrelid = to_regclass('public.' || docs.table_name)
         AND rel.relname = docs.table_name || '_search_' || modes.mode_name
         AND idx.indisvalid AND idx.indisready AND idx.indnatts = 1
         AND am.amname = 'gin'
         AND pg_catalog.pg_get_expr(idx.indpred, idx.indrelid) = docs.predicate
         AND CASE WHEN modes.mode_name = 'literal' THEN
               ops.opcnamespace = 'public'::regnamespace AND ops.opcname = 'gin_trgm_ops'
               AND pg_catalog.pg_get_expr(idx.indexprs, idx.indrelid) =
                   'trace_search_hex(lower((' || docs.source || ' COLLATE pg_c_utf8)))'
             ELSE
               ops.opcnamespace = 'pg_catalog'::regnamespace AND ops.opcname = 'tsvector_ops'
               AND pg_catalog.pg_get_expr(idx.indexprs, idx.indrelid) =
                   'to_tsvector(' || quote_literal(modes.mode_name) || '::regconfig, lower(("left"(' ||
                   docs.source || ', 65536) COLLATE pg_c_utf8)))'
             END
     )
   );
