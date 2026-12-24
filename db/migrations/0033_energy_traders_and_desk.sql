-- The energy desk (owner, 23 Dec 2026): one desk for a company that produces electricity, trades it, or both
-- (Averato City Platform is both).
--
-- A trader is a company registered by a platform admin (its licence reference, as for producers). Its owner and
-- operators link their customers to meters (the regulated step: person ↔ meter); each customer remembers the trader
-- that serves it, so the trader sees its customers, their bills and their energy.
CREATE TABLE energy_traders (
    participant_id  UUID PRIMARY KEY REFERENCES participants (participant_id),
    licence_ref     TEXT NOT NULL DEFAULT '',
    registered_by   TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE participants ADD COLUMN trader_id UUID REFERENCES participants (participant_id);
CREATE INDEX participants_trader ON participants (trader_id) WHERE trader_id IS NOT NULL;

-- Signing in to the desk from the Messenger: the desk shows a QR code (login_id); a member of the company scans it
-- and approves on the phone; the desk, holding the secret only it has, collects a short session once. The secret is
-- kept only as its SHA-256.
CREATE TABLE desk_logins (
    login_id     UUID PRIMARY KEY,
    secret_hash  BYTEA NOT NULL,
    state        TEXT NOT NULL DEFAULT 'waiting' CHECK (state IN ('waiting', 'approved', 'declined', 'used')),
    person_id    UUID REFERENCES participants (participant_id),
    company_id   UUID REFERENCES participants (participant_id),
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at   TIMESTAMPTZ NOT NULL,
    decided_at   TIMESTAMPTZ
);
