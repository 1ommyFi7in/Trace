ALTER TABLE public.entries
  ADD COLUMN duration_minutes integer
    CONSTRAINT entries_duration_minutes_check CHECK (duration_minutes BETWEEN 1 AND 10080),
  ADD COLUMN meeting_type text
    CONSTRAINT entries_meeting_type_check CHECK (meeting_type IN ('oneOnOne', 'project', 'retro', 'planning'));

ALTER TABLE public.people
  ADD COLUMN team text NOT NULL DEFAULT ''
    CONSTRAINT people_team_check CHECK (char_length(team) <= 160);
