-- 0002: the policy (docs/AVERATO_LEDGER_SPEC.md §8): versioned rules that
-- pay out of a funded pool (credit) or charge a participant (charge), and
-- every application of a rule, which makes each business event count once
-- and lets limits and monthly budgets be counted. Amounts in µAVER.
BEGIN;

CREATE TABLE policy_rules (
    rule_id         TEXT NOT NULL,                   -- e.g. geogame.relay_finished
    version         INTEGER NOT NULL,
    effect          TEXT NOT NULL,                   -- credit: pool -> participant; charge: participant -> beneficiary
    account_id      UUID NOT NULL REFERENCES participants,  -- the pool (credit) or the beneficiary (charge)
    amount          NUMERIC(30, 0),                  -- a fixed amount, or
    amount_per_unit NUMERIC(30, 0),                  -- per unit of `quantity' (e.g. per player)
    max_quantity    INTEGER,
    eligible        TEXT[] NOT NULL,                 -- participant types
    per_participant_day   NUMERIC(30, 0),
    per_participant_month NUMERIC(30, 0),
    budget_month    NUMERIC(30, 0),
    source          TEXT,                            -- the only service that may apply it (e.g. geogame)
    valid_from      TIMESTAMPTZ NOT NULL,
    valid_to        TIMESTAMPTZ,
    created_by      TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (rule_id, version),
    CONSTRAINT policy_effect CHECK (effect IN ('credit', 'charge')),
    CONSTRAINT policy_amount CHECK ((amount IS NULL) <> (amount_per_unit IS NULL)),
    CONSTRAINT policy_positive CHECK (COALESCE(amount, amount_per_unit) > 0)
);
CREATE TRIGGER policy_rules_append_only BEFORE UPDATE OR DELETE ON policy_rules FOR EACH ROW EXECUTE FUNCTION append_only();

-- One row per business event a rule was applied to. A refused or failed
-- operation frees its source_ref again (the row is removed with it).
CREATE TABLE rule_applications (
    rule_id         TEXT NOT NULL,
    version         INTEGER NOT NULL,
    source_ref      TEXT NOT NULL,                   -- the business unit's own reference
    participant_id  UUID NOT NULL REFERENCES participants,
    amount          NUMERIC(30, 0) NOT NULL,
    operation_id    UUID NOT NULL REFERENCES operations,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (rule_id, source_ref),
    FOREIGN KEY (rule_id, version) REFERENCES policy_rules
);
CREATE INDEX rule_applications_counting ON rule_applications (rule_id, participant_id, created_at);

ALTER TABLE operations ADD COLUMN rule_id TEXT, ADD COLUMN rule_version INTEGER;
ALTER TABLE operations DROP CONSTRAINT IF EXISTS operations_kind;

COMMIT;
