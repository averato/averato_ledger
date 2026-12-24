-- 0005: names (decision D25, owner 23 Nov 2026: "full name, a nickname is not
-- enough -- we need transparency in Averato City"). The full name of a
-- company (its legal name) or a person, shown to those they deal with. Kept
-- in the Ledger's database only, never on the chain (R5).
BEGIN;
ALTER TABLE participants ADD COLUMN display_name TEXT;
COMMIT;
