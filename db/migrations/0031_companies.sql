-- A person opens its own company from the Messenger (P-10, 20 Dec 2026). The company's account is signed by the
-- person's own wallet at first (FirmAuth 1 of 1), the person is its owner, and it may add members and signers
-- later (2 of 3). Its registration (EIK) is the person's own statement until the company is verified (KYB, a legal
-- question still open): every company shows whether it is verified.
CREATE TABLE companies (
    participant_id  UUID PRIMARY KEY REFERENCES participants (participant_id),
    eik             TEXT UNIQUE,                     -- the Bulgarian company number (BULSTAT/EIK), 9 or 13 digits
    opened_by       UUID REFERENCES participants (participant_id),
    verified        BOOLEAN NOT NULL DEFAULT false,
    verified_by     TEXT,
    verified_at     TIMESTAMPTZ,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
