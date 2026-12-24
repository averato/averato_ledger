-- Support answered by a dedicated eAgent (owner, 20 Dec 2026: by chat first, later by a synthesised voice). It holds a
-- support key: only the support queue and its events, revocable, kept as a hash. Its replies are marked as an AI's,
-- so a person always knows; it hands a case to a person (escalated) whenever a person should decide.
CREATE TABLE support_keys (
    key_id        UUID PRIMARY KEY,
    label         TEXT NOT NULL,
    key_hash      TEXT NOT NULL UNIQUE,
    hint          TEXT NOT NULL,
    created_by    TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_used_at  TIMESTAMPTZ,
    revoked_at    TIMESTAMPTZ,
    revoked_by    TEXT
);
ALTER TABLE support_messages ADD COLUMN by_ai BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE support_cases DROP CONSTRAINT support_cases_state_check;
ALTER TABLE support_cases ADD CONSTRAINT support_cases_state_check CHECK (state IN ('open', 'waiting_for_you', 'escalated', 'resolved'));
ALTER TABLE support_cases ADD COLUMN escalation_note TEXT;
