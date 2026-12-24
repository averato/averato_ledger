-- 0007: buying AVER from a licensed producer and selling it back (spec
-- §7a; D14, D15, D17, D18). One price for both: the price of a kWh (an
-- admin's until D16) less the discount (D15, 5 %). Buying: the euros go to
-- the producer through Averato Payments, then the producer's sales account
-- pays the AVER out. Selling back: the seller's AVER waits in AverEscrow
-- until the seller confirms the euros arrived (or returns when the producer
-- declines or the deadline passes; the admin settles disputes).
BEGIN;

-- A producer's sales account: an agent of the producer, funded by it, within
-- limits it signed, which pays bought AVER out.
CREATE TABLE sales_accounts (
    producer_id   UUID PRIMARY KEY REFERENCES participants,
    account_id    UUID NOT NULL UNIQUE REFERENCES participants,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE exchange_orders (
    order_id          UUID PRIMARY KEY,
    kind              TEXT NOT NULL,                     -- buy | sell
    participant_id    UUID NOT NULL REFERENCES participants,   -- the buyer or the seller
    producer_id       UUID NOT NULL REFERENCES participants,
    amount            NUMERIC(30, 0) NOT NULL,           -- µAVER
    eur_amount        NUMERIC(14, 2) NOT NULL,
    price_id          BIGINT NOT NULL REFERENCES kwh_prices,
    discount_pct      INTEGER NOT NULL,
    state             TEXT NOT NULL,
    payment_ref       TEXT UNIQUE,                       -- buy: Averato Payments' request
    payment_reference TEXT,
    pay_to            JSONB,                             -- buy: the producer's account to pay
    payout            JSONB,                             -- sell: the seller's account to be paid (seen by the two only)
    operation_id      UUID REFERENCES operations,        -- buy: the delivery; sell: the deposit into escrow
    release_operation_id UUID REFERENCES operations,     -- sell: the release to the producer
    refund_operation_id  UUID REFERENCES operations,     -- sell: the return to the seller
    producer_paid_at  TIMESTAMPTZ,                       -- sell: the producer says it paid
    error             TEXT,
    caller            TEXT NOT NULL,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT exchange_kind CHECK (kind IN ('buy', 'sell')),
    CONSTRAINT exchange_positive CHECK (amount > 0 AND eur_amount >= 0)
);
CREATE INDEX exchange_orders_parties ON exchange_orders (participant_id, producer_id, created_at DESC);

COMMIT;
