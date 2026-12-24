-- A ring's two names (owner, 17 Dec 2026): a permanent number from the city (Averato Ring 1, "AR-1"; on a test chain
-- "ART-1"), never changed or reused, and a name chosen by its creator for the community it invites, which may change
-- (every earlier name kept). A ring is the community; its payment rings keep their token names (AVER, AVERa, AVERi).
ALTER TABLE rings ADD COLUMN number INT;
UPDATE rings SET number = 1 WHERE number IS NULL;
ALTER TABLE rings ALTER COLUMN number SET NOT NULL;
ALTER TABLE rings ADD CONSTRAINT rings_number_unique UNIQUE (number);
CREATE UNIQUE INDEX rings_name_unique ON rings (lower(name));
CREATE TABLE ring_names (
    ring      TEXT NOT NULL REFERENCES rings (ring),
    name      TEXT NOT NULL,
    set_by    TEXT NOT NULL,
    set_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
INSERT INTO ring_names (ring, name, set_by, set_at) SELECT ring, name, created_by, created_at FROM rings;
CREATE OR REPLACE FUNCTION rings_creator_fixed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'ring_creator_fixed: a ring is never deleted';
    END IF;
    IF NEW.ring IS DISTINCT FROM OLD.ring OR NEW.creator_id IS DISTINCT FROM OLD.creator_id
       OR NEW.created_at IS DISTINCT FROM OLD.created_at OR NEW.created_by IS DISTINCT FROM OLD.created_by THEN
        RAISE EXCEPTION 'ring_creator_fixed: the creator of a ring never changes';
    END IF;
    IF NEW.number IS DISTINCT FROM OLD.number THEN
        RAISE EXCEPTION 'ring_number_fixed: a ring''s number never changes';
    END IF;
    RETURN NEW;
END $$;
