-- Fraud monitoring, first step (P-7, owner 20 Dec 2026): unusual patterns flagged for a person to review, never
-- blocking a payment; and a payer's report of a mistaken or fraudulent payment, told to the receiver.
CREATE TABLE risk_flags (
    flag_id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    rule            TEXT NOT NULL,
    participant_id  UUID NOT NULL REFERENCES participants (participant_id),
    operation_id    UUID REFERENCES operations,
    detail          JSONB NOT NULL,
    state           TEXT NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'cleared', 'confirmed')),
    reviewed_by     TEXT,
    reviewed_at     TIMESTAMPTZ,
    note            TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX risk_flags_open ON risk_flags (state, created_at DESC);
CREATE INDEX risk_flags_participant ON risk_flags (participant_id, rule, created_at DESC);

CREATE TABLE payment_reports (
    report_id       UUID PRIMARY KEY,
    operation_id    UUID NOT NULL REFERENCES operations,
    payer_id        UUID NOT NULL REFERENCES participants (participant_id),
    payee_id        UUID NOT NULL REFERENCES participants (participant_id),
    amount          NUMERIC(30, 0) NOT NULL,
    reason          TEXT NOT NULL CHECK (reason IN ('mistake', 'fraud', 'not_received')),
    message         TEXT,
    state           TEXT NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'returned', 'declined', 'closed')),
    return_op       UUID REFERENCES operations,
    note            TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (operation_id)
);
CREATE INDEX payment_reports_payee ON payment_reports (payee_id, created_at DESC);
