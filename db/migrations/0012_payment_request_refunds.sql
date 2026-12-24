-- Refunds of a paid payment request (Averato Vending, TECHUPGRADE_AVER_VENDING_PAYMENTS.md
-- §4.5, §5.1): from the payee's account back to whoever paid, whom the caller never learns.
-- One row per refund key (e.g. 'full', or a dispense report's key): a second request with the
-- same key changes nothing; together they never exceed what was paid.
CREATE TABLE payment_request_refunds (
    request_id    UUID NOT NULL REFERENCES payment_requests,
    refund_key    TEXT NOT NULL,
    amount        NUMERIC(30, 0) NOT NULL CHECK (amount > 0),
    reason        TEXT,
    operation_id  UUID REFERENCES operations,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (request_id, refund_key)
);
