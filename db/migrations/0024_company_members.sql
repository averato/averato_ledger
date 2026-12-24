-- Company members (P-10, first step, 20 Dec 2026): the people who act for a company from the Averato Messenger, each
-- with a role. owner: everything, including its merchant keys, webhooks and members; operator: its daily work (till
-- requests, payroll and bulk payments to sign); viewer: sees its accounts, statements and history. The chain's own
-- rule is unchanged: whatever moves the company's AVER is still signed by the company's wallet.
CREATE TABLE company_members (
    company_id   UUID NOT NULL REFERENCES participants (participant_id),
    person_id    UUID NOT NULL REFERENCES participants (participant_id),
    role         TEXT NOT NULL CHECK (role IN ('owner', 'operator', 'viewer')),
    added_by     TEXT NOT NULL,
    added_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    removed_at   TIMESTAMPTZ,
    removed_by   TEXT
);
CREATE UNIQUE INDEX company_members_active ON company_members (company_id, person_id) WHERE removed_at IS NULL;
CREATE INDEX company_members_person ON company_members (person_id) WHERE removed_at IS NULL;
