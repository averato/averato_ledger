-- The public status page (P-13, 20 Dec 2026): a sample of each component every minute (kept 95 days, for the daily
-- availability bars), and incidents written by the platform's admins in plain words.
CREATE TABLE status_samples (
    at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    component  TEXT NOT NULL,
    state      TEXT NOT NULL CHECK (state IN ('operational', 'degraded', 'down')),
    detail     TEXT
);
CREATE INDEX status_samples_at ON status_samples (at);
CREATE INDEX status_samples_component ON status_samples (component, at);

CREATE TABLE status_incidents (
    incident_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title        TEXT NOT NULL,
    impact       TEXT NOT NULL CHECK (impact IN ('minor', 'major')),
    components   TEXT[] NOT NULL DEFAULT '{}',
    state        TEXT NOT NULL CHECK (state IN ('investigating', 'identified', 'monitoring', 'resolved')),
    created_by   TEXT NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    resolved_at  TIMESTAMPTZ
);
CREATE TABLE status_updates (
    incident_id  BIGINT NOT NULL REFERENCES status_incidents,
    state        TEXT NOT NULL,
    message      TEXT NOT NULL,
    created_by   TEXT NOT NULL,
    at           TIMESTAMPTZ NOT NULL DEFAULT now()
);
