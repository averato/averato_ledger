-- Agents whose chain key is held by the agent itself, in its node's key process,
-- never by the Ledger or its gateway (Messenger protocol 2.3 §9.3; the owner's
-- decision of 1 Dec 2026). The owner (a person) opens the account with the agent's
-- signature on a text naming them both; each transaction is prepared here and
-- signed by the agent: network_id || BLAKE2b-256(tx).
ALTER TABLE participants ADD COLUMN own_key BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE operations ADD COLUMN sign_bytes TEXT, ADD COLUMN tx TEXT;
CREATE TABLE agent_account_challenges (
    nonce       TEXT PRIMARY KEY,
    owner_id    UUID NOT NULL REFERENCES participants (participant_id),
    name        TEXT NOT NULL,
    message     TEXT NOT NULL,
    expires_at  TIMESTAMPTZ NOT NULL,
    used_at     TIMESTAMPTZ
);
