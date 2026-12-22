CREATE TABLE trace_meta (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  product text NOT NULL CHECK (product='Trace'),
  schema_version integer NOT NULL CHECK (schema_version>0),
  workspace_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid()
);
INSERT INTO trace_meta(product,schema_version) VALUES ('Trace',1);
CREATE TABLE people (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL CHECK (btrim(name)<>''),
  role text NOT NULL DEFAULT '',
  archived_at timestamptz
);
CREATE TABLE projects (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  title text NOT NULL CHECK (btrim(title)<>''),
  lead_id uuid REFERENCES people,
  jira_key text UNIQUE,
  state text NOT NULL DEFAULT 'active' CHECK (state IN ('planned','active','paused','done')),
  target_date date,
  archived_at timestamptz
);
CREATE TABLE entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind text NOT NULL DEFAULT 'inbox' CHECK (kind IN
    ('inbox','action','waiting','decision','meeting','feedback','risk','goal')),
  body text NOT NULL CHECK (btrim(body)<>''),
  project_id uuid REFERENCES projects,
  owner_id uuid REFERENCES people,
  parent_id uuid REFERENCES entries,
  private boolean NOT NULL DEFAULT false,
  due_at timestamptz,
  follow_up_at timestamptz,
  done_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  revision bigint NOT NULL DEFAULT 1 CHECK (revision>0),
  CHECK (parent_id IS DISTINCT FROM id),
  CHECK (kind <> 'waiting' OR owner_id IS NOT NULL),
  CHECK (kind <> 'feedback' OR private)
);
CREATE INDEX entries_focus ON entries(kind,due_at) WHERE done_at IS NULL;
CREATE INDEX entries_follow_up ON entries(follow_up_at) WHERE done_at IS NULL;
CREATE INDEX entries_project ON entries(project_id,created_at DESC,id);
CREATE INDEX entries_owner ON entries(owner_id,created_at DESC,id);
CREATE INDEX entries_parent ON entries(parent_id);
CREATE TABLE participants (
  entry_id uuid REFERENCES entries ON DELETE CASCADE,
  person_id uuid REFERENCES people,
  PRIMARY KEY (entry_id,person_id)
);
CREATE INDEX participants_person ON participants(person_id,entry_id);
CREATE TABLE attachments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_id uuid NOT NULL REFERENCES entries ON DELETE CASCADE,
  filename text NOT NULL CHECK (btrim(filename)<>''),
  content_type text NOT NULL,
  content bytea NOT NULL CHECK (octet_length(content)<=10485760)
);
CREATE INDEX attachments_entry ON attachments(entry_id);
CREATE TABLE preferences (
  key text PRIMARY KEY, value jsonb NOT NULL
);
