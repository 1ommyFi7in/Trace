-- PostgreSQL's C locale does not recognize Cyrillic as word characters in
-- pg_trgm. Index ASCII hex instead. The caller verifies the literal hit to
-- exclude matches that start in the middle of a byte.
CREATE EXTENSION pg_trgm WITH SCHEMA public;

CREATE FUNCTION public.trace_search_hex(text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN pg_catalog.encode(pg_catalog.convert_to($1, 'UTF8'), 'hex');

-- Keep the vector below PostgreSQL's 1 MiB limit even for unusually long
-- documents from legacy databases. Literal matching covers the entire text.
CREATE INDEX people_search_russian ON public.people USING gin
  (to_tsvector('pg_catalog.russian'::regconfig, lower(left(name || ' ' || role, 65536) COLLATE pg_catalog.pg_c_utf8)))
  WHERE archived_at IS NULL;
CREATE INDEX people_search_english ON public.people USING gin
  (to_tsvector('pg_catalog.english'::regconfig, lower(left(name || ' ' || role, 65536) COLLATE pg_catalog.pg_c_utf8)))
  WHERE archived_at IS NULL;
CREATE INDEX people_search_literal ON public.people USING gin
  (public.trace_search_hex(lower((name || ' ' || role) COLLATE pg_catalog.pg_c_utf8)) public.gin_trgm_ops)
  WHERE archived_at IS NULL;

CREATE INDEX projects_search_russian ON public.projects USING gin
  (to_tsvector('pg_catalog.russian'::regconfig, lower(left(title || ' ' || coalesce(jira_key, ''), 65536) COLLATE pg_catalog.pg_c_utf8)))
  WHERE archived_at IS NULL;
CREATE INDEX projects_search_english ON public.projects USING gin
  (to_tsvector('pg_catalog.english'::regconfig, lower(left(title || ' ' || coalesce(jira_key, ''), 65536) COLLATE pg_catalog.pg_c_utf8)))
  WHERE archived_at IS NULL;
CREATE INDEX projects_search_literal ON public.projects USING gin
  (public.trace_search_hex(lower((title || ' ' || coalesce(jira_key, '')) COLLATE pg_catalog.pg_c_utf8)) public.gin_trgm_ops)
  WHERE archived_at IS NULL;

CREATE INDEX entries_search_russian ON public.entries USING gin
  (to_tsvector('pg_catalog.russian'::regconfig, lower(left(CASE WHEN NOT private THEN body END, 65536) COLLATE pg_catalog.pg_c_utf8)))
  WHERE NOT private;
CREATE INDEX entries_search_english ON public.entries USING gin
  (to_tsvector('pg_catalog.english'::regconfig, lower(left(CASE WHEN NOT private THEN body END, 65536) COLLATE pg_catalog.pg_c_utf8)))
  WHERE NOT private;
CREATE INDEX entries_search_literal ON public.entries USING gin
  (public.trace_search_hex(lower((CASE WHEN NOT private THEN body END) COLLATE pg_catalog.pg_c_utf8)) public.gin_trgm_ops)
  WHERE NOT private;
