-- Metered compute sessions in AT (M-6; averato_payment_rings docs/METERED_SESSIONS.md; contract SessionEscrow): the
-- Ledger's own list of each agent's sessions, so a person can see what is held now and what each provider cost per
-- day without reading the chain session by session. Kept current from SessionEscrow's events at finality.
CREATE TABLE agent_sessions (
    ref              TEXT PRIMARY KEY,               -- 32 hex, the session's reference on the chain
    agent            TEXT NOT NULL,                  -- ak_ of the agent paying
    provider         TEXT NOT NULL,                  -- ak_ of the provider
    max              BIGINT NOT NULL,                -- µAT held
    duration_ms      BIGINT NOT NULL,
    grace_ms         BIGINT NOT NULL,
    max_unvouchered  BIGINT NOT NULL DEFAULT 0,      -- what the agent allows unvouchered (for the person to see)
    total            BIGINT,                         -- paid to the provider at close
    state            TEXT NOT NULL DEFAULT 'opening',-- opening | opened | held | closed | reclaimed | cancelled
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    closed_at        TIMESTAMPTZ
);
CREATE INDEX agent_sessions_agent ON agent_sessions (agent, state);
