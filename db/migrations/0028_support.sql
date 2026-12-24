-- Customer support (P-8, 20 Dec 2026): a person (or a company's member) opens a case from the Messenger, may attach
-- one of its own operations, and writes with Averato's support in the case's thread. Support sees the case and what
-- was attached, never the rest of the person's history; it can never move AVER or ask for recovery words or keys.
CREATE TABLE support_cases (
    case_id         UUID PRIMARY KEY,
    number          BIGINT GENERATED ALWAYS AS IDENTITY UNIQUE,      -- what a person quotes ("case 1042")
    participant_id  UUID NOT NULL REFERENCES participants (participant_id),
    topic           TEXT NOT NULL CHECK (topic IN ('payment', 'account', 'recovery', 'electricity', 'shop', 'other')),
    subject         TEXT NOT NULL,
    operation_id    UUID REFERENCES operations,
    state           TEXT NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'waiting_for_you', 'resolved')),
    assigned_to     TEXT,
    opened_by       TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    first_reply_at  TIMESTAMPTZ,
    resolved_at     TIMESTAMPTZ
);
CREATE INDEX support_cases_participant ON support_cases (participant_id, created_at DESC);
CREATE INDEX support_cases_queue ON support_cases (state, updated_at);

CREATE TABLE support_messages (
    message_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    case_id     UUID NOT NULL REFERENCES support_cases,
    from_support BOOLEAN NOT NULL,
    author      TEXT NOT NULL,
    body        TEXT NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX support_messages_case ON support_messages (case_id, message_id);
