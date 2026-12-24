-- A closed vote's seal is final only when the chain has finalized the block that anchors it and the root on chain is
-- still the one computed from the ballots (the messenger session's point, 17 Dec 2026): until then the record shows
-- its seal as pending, a missing seal is written again, and a seal dropped by a reorganisation is written again.
ALTER TABLE vote_proposals ADD COLUMN anchor_height BIGINT;
ALTER TABLE vote_proposals ADD COLUMN anchor_final BOOLEAN NOT NULL DEFAULT false;
