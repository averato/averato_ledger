-- 0001: Averato Ledger, L2 first slice (docs/AVERATO_LEDGER_SPEC.md v0.6):
-- participants and their chain accounts, energy roles, meter readings,
-- operations (with the chain transaction behind each), the double-entry
-- journal written at finality, the event outbox, idempotency and a
-- hash-chained audit log. Amounts are integers in µAVER (= µkWh).
BEGIN;

CREATE OR REPLACE FUNCTION append_only() RETURNS trigger AS $$
BEGIN RAISE EXCEPTION 'append-only table'; END $$ LANGUAGE plpgsql;

-- A participant and its account on Averato Chain. Nothing here goes on the
-- chain except the account address (R5).
CREATE TABLE participants (
    participant_id  UUID PRIMARY KEY,
    type            TEXT NOT NULL,          -- company | person | agent | machine | service | pool
    external_id     TEXT,                   -- the caller's own reference (e.g. Core merchant id, machine id)
    merchant_id     UUID,                   -- the company it is, or belongs to (Core)
    owner_id        UUID REFERENCES participants,   -- agents, machines: the company that sets their limits
    account         TEXT NOT NULL UNIQUE,   -- ak_...
    auth_contract   TEXT,                   -- ct_... for wallet-controlled accounts
    eth_address     TEXT,                   -- the wallet that signs (companies, persons)
    energy_role     TEXT,                   -- producer | consumer
    meter_key       TEXT,                   -- ak_... of its meter's key
    capacity_w      BIGINT,                 -- producers: rated capacity
    licence_ref     TEXT,                   -- producers: opaque licence reference
    producer_id     UUID REFERENCES participants,   -- consumers: who supplies them
    state           TEXT NOT NULL DEFAULT 'active',
    created_by      TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT participants_type CHECK (type IN ('company', 'person', 'agent', 'machine', 'service', 'pool')),
    CONSTRAINT participants_energy CHECK (energy_role IS NULL OR energy_role IN ('producer', 'consumer')),
    CONSTRAINT participants_state CHECK (state IN ('active', 'disallowed'))
);
CREATE UNIQUE INDEX participants_external ON participants (created_by, external_id) WHERE external_id IS NOT NULL;
CREATE INDEX participants_merchant ON participants (merchant_id);

-- Anything the Ledger asks the chain to do. State follows spec §4.4:
-- awaiting_signature -> submitted -> included -> final | failed (| expired, cancelled).
CREATE TABLE operations (
    operation_id    UUID PRIMARY KEY,
    kind            TEXT NOT NULL,          -- transfer | settle | set_limits | reading | producer | consumer
    participant_id  UUID REFERENCES participants,   -- who acts (pays, settles, reports for)
    counterparty_id UUID REFERENCES participants,   -- transfers: who receives
    amount          NUMERIC(30, 0),
    purpose         TEXT,                   -- kept here, never on the chain
    state           TEXT NOT NULL,
    gateway_op      TEXT,                   -- the gateway's id while waiting for a wallet's signature
    message         TEXT,                   -- the text the wallet signs
    tx_hash         TEXT,
    height          BIGINT,
    events          JSONB,
    error           TEXT,
    caller          TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT operations_state CHECK (state IN ('awaiting_signature', 'submitted', 'included', 'final', 'failed', 'expired', 'cancelled'))
);
CREATE INDEX operations_open ON operations (state) WHERE state IN ('submitted', 'included');
CREATE INDEX operations_participant ON operations (participant_id, created_at DESC);

-- A meter's hourly reading, as received; the operation carries it to the chain.
CREATE TABLE meter_readings (
    kind            TEXT NOT NULL,          -- production | consumption
    participant_id  UUID NOT NULL REFERENCES participants,
    hour            BIGINT NOT NULL,        -- hours since 1970-01-01 UTC
    amount          NUMERIC(30, 0) NOT NULL,
    signature       TEXT NOT NULL,
    operation_id    UUID NOT NULL REFERENCES operations,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (kind, participant_id, hour),
    CONSTRAINT meter_readings_kind CHECK (kind IN ('production', 'consumption'))
);

-- The double-entry journal (spec §9), written when an operation is final.
-- Each operation's lines sum to zero. Ledger accounts:
--   ak_...               a participant's AVER
--   aver.issued          minus everything created (credited on mint, debited on settlement)
--   energy.debt:ak_...   a consumer's open kWh debt
--   energy.delivered     minus all open debt
CREATE TABLE journal (
    line_id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    operation_id    UUID NOT NULL REFERENCES operations,
    ledger_account  TEXT NOT NULL,
    delta           NUMERIC(30, 0) NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX journal_account ON journal (ledger_account);
CREATE TRIGGER journal_append_only BEFORE UPDATE OR DELETE ON journal FOR EACH ROW EXECUTE FUNCTION append_only();

CREATE TABLE reconciliations (
    reconciliation_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ok              BOOLEAN NOT NULL,
    height          BIGINT,
    differences     JSONB NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Events (spec §11.1): written in the same transaction as the change.
CREATE TABLE outbox (
    event_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type    TEXT NOT NULL,
    aggregate     TEXT NOT NULL,
    merchant_ids  UUID[] NOT NULL DEFAULT '{}',
    business_unit TEXT,
    data          JSONB NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE webhook_subscriptions (
    subscription_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner            TEXT NOT NULL,
    url              TEXT NOT NULL,
    event_types      TEXT[] NOT NULL DEFAULT '{}',
    secret           TEXT NOT NULL,
    active           BOOLEAN NOT NULL DEFAULT true,
    last_event_id    BIGINT NOT NULL DEFAULT 0,
    failures         INTEGER NOT NULL DEFAULT 0,
    first_failure_at TIMESTAMPTZ,
    next_attempt_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE dead_letters (
    subscription_id  BIGINT NOT NULL,
    event_id         BIGINT NOT NULL,
    error            TEXT,
    at               TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (subscription_id, event_id)
);

CREATE TABLE idempotency (
    caller       TEXT NOT NULL,
    key          TEXT NOT NULL,
    body_hash    TEXT NOT NULL,
    status       INTEGER NOT NULL,
    response     JSONB NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (caller, key)
);

CREATE TABLE audit_log (
    audit_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    actor        TEXT,
    action       TEXT NOT NULL,
    subject      TEXT NOT NULL,
    before       JSONB,
    after        JSONB,
    at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    prev_hash    TEXT NOT NULL,
    hash         TEXT NOT NULL
);
CREATE TRIGGER audit_no_update BEFORE UPDATE OR DELETE ON audit_log FOR EACH ROW EXECUTE FUNCTION append_only();

COMMIT;
