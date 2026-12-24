-- Voting in the Consumer Ring (owner, 14-16 Dec 2026; the governance document "Averato Democratic Governance and
-- Public Mandatory Voting" v0.1.1, ring level only; averato_payment_messenger docs/VOTING.md).
--   - Members: verified people with AVER, admitted by the platform with who checked their identity and how (one person,
--     one vote; companies and agents never vote).
--   - Proposals: opened by the platform's admins (for now); the voter register is fixed when a proposal opens.
--   - Ballots: signed by the person's own wallet; public only to the ring's members (never to operators, never readable
--     on the chain); corrections before closure keep their history.
--   - Non-voters are recorded and reminded only (no suspension or exclusion yet).
--   - After closure, only the root of the ballot record goes on the chain (VoteAnchor).
CREATE TABLE ring_members (
    ring            TEXT NOT NULL,                  -- 'AVER': the Consumer Ring
    participant_id  UUID NOT NULL REFERENCES participants (participant_id),
    state           TEXT NOT NULL DEFAULT 'active', -- active | suspended | left | removed
    verified_by     TEXT NOT NULL,                  -- who checked the person's identity
    verification    TEXT NOT NULL,                  -- how (method and reference)
    admitted_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (ring, participant_id)
);
CREATE TABLE vote_proposals (
    proposal_id     TEXT PRIMARY KEY,
    ring            TEXT NOT NULL,
    version         INT NOT NULL DEFAULT 1,
    title           TEXT NOT NULL,
    body            TEXT NOT NULL,
    options         JSONB NOT NULL,                 -- e.g. ["approve","reject","abstain"]; abstain always present
    rule            TEXT NOT NULL,                  -- majority | two_thirds (of valid non-abstaining ballots)
    ballots_visible TEXT NOT NULL,                  -- after_close | live (to the ring's members only)
    opens_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    closes_at       TIMESTAMPTZ NOT NULL,
    state           TEXT NOT NULL DEFAULT 'open',   -- open | closed
    created_by      TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    closed_at       TIMESTAMPTZ,
    result          JSONB,                          -- the tally, outcome and non-voters (members only)
    root            TEXT,                           -- the sealed record's Merkle root
    anchor_tx       TEXT                            -- its anchoring transaction, if the chain has a VoteAnchor
);
CREATE TABLE vote_register (                       -- who may vote on a proposal, fixed when it opens
    proposal_id     TEXT NOT NULL REFERENCES vote_proposals (proposal_id),
    participant_id  UUID NOT NULL REFERENCES participants (participant_id),
    member          TEXT NOT NULL,                  -- the member's public identifier inside the ring (its ak_)
    PRIMARY KEY (proposal_id, participant_id)
);
CREATE TABLE vote_ballots (
    ballot_id       BIGSERIAL PRIMARY KEY,
    proposal_id     TEXT NOT NULL REFERENCES vote_proposals (proposal_id),
    participant_id  UUID NOT NULL REFERENCES participants (participant_id),
    choice          TEXT NOT NULL,
    nonce           TEXT NOT NULL,
    text            TEXT NOT NULL,                  -- the exact text signed (the leaf of the sealed record)
    signature       TEXT NOT NULL,                  -- the person's wallet signature of the text
    cast_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    current         BOOLEAN NOT NULL DEFAULT true   -- false once corrected by a later ballot
);
CREATE INDEX vote_ballots_current ON vote_ballots (proposal_id, participant_id) WHERE current;
CREATE TABLE vote_ballot_texts (                   -- a ballot prepared for signing, used once
    nonce           TEXT PRIMARY KEY,
    proposal_id     TEXT NOT NULL,
    participant_id  UUID NOT NULL,
    choice          TEXT NOT NULL,
    text            TEXT NOT NULL,
    expires_at      TIMESTAMPTZ NOT NULL,
    used_at         TIMESTAMPTZ
);
