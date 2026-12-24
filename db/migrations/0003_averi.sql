-- 0003: AVERi, the investment token (docs/AVERATO_LEDGER_SPEC.md §7b):
-- the euro price of a kWh (set by an admin until D16 names a source), the
-- projects with their own companies (ДПК), and purchases: priced when
-- ordered, issued when Averato Payments confirms the euros reached the
-- project's company, retired when VClaw enters the shares. AVERi has its own
-- journal accounts (averi:<account>:<project>, averi.issued:<project>), so
-- it never mixes with AVER. 1 µAVERi = 1 kWh.
BEGIN;

-- Append-only: the price in force is the latest one.
CREATE TABLE kwh_prices (
    price_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    eur_per_kwh    NUMERIC(12, 6) NOT NULL,
    source         TEXT NOT NULL,                   -- e.g. "IBEX DAM monthly average Oct 2026 + network charges"
    set_by         TEXT NOT NULL,
    valid_from     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT kwh_prices_positive CHECK (eur_per_kwh > 0)
);
CREATE TRIGGER kwh_prices_append_only BEFORE UPDATE OR DELETE ON kwh_prices FOR EACH ROW EXECUTE FUNCTION append_only();

CREATE TABLE averi_projects (
    project_id     TEXT PRIMARY KEY,                -- the Investment Platform's project (slug)
    company_id     UUID NOT NULL REFERENCES participants,   -- the project's own company (ДПК), which receives the euros
    active         BOOLEAN NOT NULL DEFAULT true,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE averi_investors (
    participant_id UUID PRIMARY KEY REFERENCES participants,
    verified_by    TEXT NOT NULL,                   -- who confirmed the identity check and investor test
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE averi_purchases (
    purchase_id    UUID PRIMARY KEY,
    investor_id    UUID NOT NULL REFERENCES participants,
    project_id     TEXT NOT NULL REFERENCES averi_projects,
    eur_amount     NUMERIC(14, 2) NOT NULL,
    price_id       BIGINT NOT NULL REFERENCES kwh_prices,     -- locked when ordered
    amount         NUMERIC(30, 0) NOT NULL,                   -- µAVERi = kWh = eur_amount / eur_per_kwh
    state          TEXT NOT NULL DEFAULT 'awaiting_payment',
    payment_ref    TEXT,                                      -- Averato Payments' payment (request) reference
    operation_id   UUID REFERENCES operations,
    caller         TEXT NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    paid_at        TIMESTAMPTZ,
    CONSTRAINT averi_purchases_state CHECK (state IN ('awaiting_payment', 'paid', 'issued', 'failed', 'cancelled')),
    CONSTRAINT averi_purchases_positive CHECK (eur_amount > 0 AND amount > 0)
);
CREATE UNIQUE INDEX averi_purchases_payment ON averi_purchases (payment_ref) WHERE payment_ref IS NOT NULL;

-- Each entry in a book of partners (or refund) retires AVERi once.
CREATE TABLE averi_retirements (
    book_ref       TEXT PRIMARY KEY,                -- VClaw's reference of the entry (or the refund)
    investor_id    UUID NOT NULL REFERENCES participants,
    project_id     TEXT NOT NULL REFERENCES averi_projects,
    amount         NUMERIC(30, 0) NOT NULL,
    reason         TEXT NOT NULL,
    operation_id   UUID NOT NULL REFERENCES operations,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT averi_retirements_reason CHECK (reason IN ('shares', 'refund'))
);

COMMIT;
