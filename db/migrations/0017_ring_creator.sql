-- Who verifies the members of a ring (owner, 16 Dec 2026): the CREATOR of the ring. The platform is open source, so
-- anybody can start their own ring; each ring records its creator, who admits and verifies its members (from their own
-- wallet-signed session). A platform admin only records, once, who created a ring.
CREATE TABLE rings (
    ring            TEXT PRIMARY KEY,               -- 'AVER': the Consumer Ring of this deployment
    name            TEXT NOT NULL,
    creator_id      UUID NOT NULL REFERENCES participants (participant_id),
    created_by      TEXT NOT NULL,                  -- who recorded it
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
