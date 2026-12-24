-- 0009: payment requests (payments at vending machines and other payees): a
-- payee asks for an exact amount (a shop in the Averato Messenger, a vending
-- machine through Averato Vending); the QR code or a 6-character code points
-- to it; the payer's app reads it here (who asks, how much, for what) and
-- pays it with the payer's own wallet. Paid once, when that payment is final.
BEGIN;
CREATE TABLE payment_requests (
    request_id    UUID PRIMARY KEY,
    short_code    TEXT NOT NULL UNIQUE,
    payee_id      UUID NOT NULL REFERENCES participants,
    amount        NUMERIC(30, 0) NOT NULL,          -- µAVER
    purpose       TEXT,
    ref           TEXT,                             -- the payee's own reference (e.g. a machine order)
    items         JSONB,
    state         TEXT NOT NULL DEFAULT 'open',     -- open | paying | paid | cancelled
    operation_id  UUID REFERENCES operations,       -- the payment, while paying and once paid
    paid_by       UUID REFERENCES participants,
    expires_at    TIMESTAMPTZ NOT NULL,
    paid_at       TIMESTAMPTZ,
    created_by    TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT payment_request_amount CHECK (amount > 0),
    CONSTRAINT payment_request_state CHECK (state IN ('open', 'paying', 'paid', 'cancelled'))
);
CREATE INDEX payment_requests_payee ON payment_requests (payee_id, created_at DESC);
CREATE INDEX payment_requests_operation ON payment_requests (operation_id);
COMMIT;
