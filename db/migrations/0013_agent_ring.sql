-- The Agent Ring's agents as the Ledger knows them (averato_payment_rings docs/AGENT_RING.md): principal, own key or
-- not, limits in AT and the last move, kept from AgentToken's events and the Ledger's own operations, so a person's
-- view of their agents needs no chain read. Reconciliation still compares AT balances with the chain.
BEGIN;
CREATE TABLE agent_ring_agents (
    account       TEXT PRIMARY KEY,
    principal     TEXT NOT NULL,
    own_key       BOOLEAN NOT NULL DEFAULT false,
    per_tx        BIGINT NOT NULL DEFAULT 0,
    per_day       BIGINT NOT NULL DEFAULT 0,
    per_period    BIGINT,                          -- NULL: to be read again from the chain (limits just changed)
    last_active   TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMIT;
