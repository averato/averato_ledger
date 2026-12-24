-- Recurring payroll (P-3, owner 20 Dec 2026): a firm saves its payroll once; on its day each month the Ledger makes a
-- payroll run and tells the firm; the firm approves it with its two usual signatures (the batch, then its funding,
-- which the Ledger prepares at once), and BulkPay pays everyone together. Nothing is ever paid without approval.
CREATE TABLE payroll_schedules (
    schedule_id   UUID PRIMARY KEY,
    payer_id      UUID NOT NULL REFERENCES participants (participant_id),
    name          TEXT NOT NULL,
    items         JSONB NOT NULL,
    day_of_month  INT NOT NULL CHECK (day_of_month BETWEEN 1 AND 28),
    active        BOOLEAN NOT NULL DEFAULT true,
    created_by    TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX payroll_schedules_payer ON payroll_schedules (payer_id);

CREATE TABLE payroll_runs (
    run_id        UUID PRIMARY KEY,
    schedule_id   UUID NOT NULL REFERENCES payroll_schedules,
    month         TEXT NOT NULL,                         -- YYYY-MM, Bulgarian time
    state         TEXT NOT NULL DEFAULT 'due' CHECK (state IN ('due', 'approved', 'paid', 'skipped')),
    batch_id      TEXT REFERENCES bulk_batches,           -- the latest batch made from it
    approved_by   TEXT,                                   -- who approved it: its funding is prepared for the same caller
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (schedule_id, month)
);

ALTER TABLE bulk_batches ADD COLUMN payroll_run UUID REFERENCES payroll_runs;
