-- Operator attestations (al_attest): which participant asked the Ledger, as an
-- issuer, to attest which operator key. Kept to let them revoke it; verifiers
-- never ask the Ledger: they check the signed attestation and the Ledger's
-- revocation feed, from any mirror.
CREATE TABLE operator_attestations (
    statement_sha  TEXT PRIMARY KEY,
    participant_id UUID NOT NULL REFERENCES participants(participant_id),
    operator_id    TEXT NOT NULL,
    statement      TEXT NOT NULL,
    issued_at      TIMESTAMPTZ NOT NULL,
    not_after      TIMESTAMPTZ NOT NULL,
    revoked_at     TIMESTAMPTZ
);
CREATE INDEX operator_attestations_participant ON operator_attestations (participant_id);
