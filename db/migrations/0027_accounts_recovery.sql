-- Account security (owner, 20 Dec 2026). CompanyAuth let anyone replace an account's key, so wallet accounts move to
-- PersonAuth (people) and FirmAuth (companies); a moved account's old address is kept here and refused afterwards
-- (ACCOUNT_MOVED). Recovery without the recovery words (P-6): one of the person's trusted contacts asks for its new
-- wallet; enough contacts confirm with their own wallets; after the waiting period the account answers to the new
-- wallet.
CREATE TABLE participants_moved (
    participant_id     UUID NOT NULL REFERENCES participants (participant_id),
    old_account        TEXT NOT NULL UNIQUE,
    old_auth_contract  TEXT,
    new_account        TEXT NOT NULL,
    moved_by           TEXT NOT NULL,
    moved_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE recovery_requests (
    request_id    UUID PRIMARY KEY,
    person_id     UUID NOT NULL REFERENCES participants (participant_id),
    account       TEXT NOT NULL,
    new_eth       TEXT NOT NULL,
    text          TEXT NOT NULL,                    -- what each contact signs (the contract's own recovery text)
    contacts      TEXT[] NOT NULL,                  -- the contacts' wallets on the chain when asked
    needed        INT NOT NULL,
    state         TEXT NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'started', 'finished', 'cancelled', 'expired')),
    ready_at      TIMESTAMPTZ,
    asked_by      UUID NOT NULL REFERENCES participants (participant_id),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX recovery_one_at_a_time ON recovery_requests (person_id) WHERE state IN ('open', 'started');

CREATE TABLE recovery_confirmations (
    request_id    UUID NOT NULL REFERENCES recovery_requests,
    contact_id    UUID NOT NULL REFERENCES participants (participant_id),
    signature     TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (request_id, contact_id)
);
