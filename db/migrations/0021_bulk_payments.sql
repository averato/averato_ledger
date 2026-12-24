-- Bulk payments and payroll (P-3, owner 19 Dec 2026): a payer's batch of payees (BulkPay on the chain), prepared and
-- funded by the payer's own two signatures, then paid out by the Ledger to every payee at once, all or none.
CREATE TABLE bulk_batches (
    batch_id        TEXT PRIMARY KEY,                -- the id on the chain (with the payer's account, unique there)
    payer_id        UUID NOT NULL REFERENCES participants (participant_id),
    payer_account   TEXT NOT NULL,
    purpose         TEXT NOT NULL,                   -- e.g. "Wages, December 2026"
    items           JSONB NOT NULL,                  -- [{participant_id, account, amount}]
    total           NUMERIC(30, 0) NOT NULL,
    state           TEXT NOT NULL DEFAULT 'preparing', -- preparing | prepared | funded | paid | cancelled
    prepare_op      UUID,
    fund_op         UUID,
    payout_op       UUID,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX bulk_batches_payer ON bulk_batches (payer_id, created_at DESC);
