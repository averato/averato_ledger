-- Merchant checkout (P-9, owner 20 Dec 2026): a shop's website or point of sale asks for a payment with a merchant key
-- and sends the customer to the hosted payment page; after payment the page returns the customer to the shop, and the
-- shop learns of it by its signed webhook (ledger.payment_request.paid).
ALTER TABLE payment_requests ADD COLUMN success_url TEXT, ADD COLUMN cancel_url TEXT;

-- A key for one company payee: it may only ask for payments to that payee, read and cancel them, and subscribe to their
-- webhook. Only its hash is kept; the key is shown once.
CREATE TABLE merchant_keys (
    key_id        UUID PRIMARY KEY,
    payee_id      UUID NOT NULL REFERENCES participants (participant_id),
    merchant_id   UUID NOT NULL,
    label         TEXT NOT NULL,
    key_hash      TEXT NOT NULL UNIQUE,
    hint          TEXT NOT NULL,                     -- the key's first characters, to tell keys apart
    created_by    TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_used_at  TIMESTAMPTZ,
    revoked_at    TIMESTAMPTZ,
    revoked_by    TEXT
);
CREATE INDEX merchant_keys_payee ON merchant_keys (payee_id);
