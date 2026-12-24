-- 0008: a platform service (GeoGame first) opens a person's AVER account
-- only with the person's proof that the wallet is theirs: a one-time
-- EIP-4361 text naming the person, signed by that wallet (al_citizen:link).
-- Sign-in texts and link texts are never interchangeable.
BEGIN;
ALTER TABLE citizen_challenges
    ADD COLUMN purpose      TEXT NOT NULL DEFAULT 'sign_in',
    ADD COLUMN display_name TEXT,
    ADD COLUMN external_id  TEXT,
    ADD COLUMN requested_by TEXT,
    ADD CONSTRAINT citizen_challenge_purpose CHECK (purpose IN ('sign_in', 'link'));
COMMIT;
