-- 0004: AVERi with Averato Payments (spec §7b). Investors who hold only
-- AVERi get an `investor' account: a key the gateway holds, never allowed to
-- hold AVER (so no wallet is needed: AVERi never moves on the holder's
-- signature). A purchase carries its payment request in Averato Payments;
-- the Ledger follows Payments' event feed from a stored position.
BEGIN;
ALTER TABLE participants DROP CONSTRAINT participants_type;
ALTER TABLE participants ADD CONSTRAINT participants_type
    CHECK (type IN ('company', 'person', 'agent', 'machine', 'service', 'pool', 'investor'));
ALTER TABLE averi_purchases ADD COLUMN payment_reference TEXT, ADD COLUMN pay_to JSONB;
CREATE TABLE feed_positions (
    feed        TEXT PRIMARY KEY,                 -- e.g. payments
    position    BIGINT NOT NULL DEFAULT 0,
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMIT;
