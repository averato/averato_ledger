-- 0006: citizens sign in with their own wallet (docs/AVERATO_TRANSACTIONS_
-- INTERFACE.md §3, D23-D24): a one-time Sign-In with Ethereum (EIP-4361)
-- text, valid 10 minutes and usable once; its signature by the person's
-- registered wallet opens a citizen session.
BEGIN;
CREATE TABLE citizen_challenges (
    nonce        TEXT PRIMARY KEY,
    eth_address  TEXT NOT NULL,
    message      TEXT NOT NULL,
    expires_at   TIMESTAMPTZ NOT NULL,
    used_at      TIMESTAMPTZ,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX citizen_challenges_expiry ON citizen_challenges (expires_at);
COMMIT;
