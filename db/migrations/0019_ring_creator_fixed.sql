-- The creator of a ring is fixed for as long as the ring exists (owner, 17 Dec 2026): nothing may change who created a
-- ring or delete the ring, and the creator stays an active member (otherwise nobody could verify its members).
CREATE FUNCTION rings_creator_fixed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'ring_creator_fixed: a ring is never deleted';
    END IF;
    IF NEW.ring IS DISTINCT FROM OLD.ring OR NEW.creator_id IS DISTINCT FROM OLD.creator_id
       OR NEW.created_at IS DISTINCT FROM OLD.created_at OR NEW.created_by IS DISTINCT FROM OLD.created_by THEN
        RAISE EXCEPTION 'ring_creator_fixed: the creator of a ring never changes';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER rings_creator_fixed BEFORE UPDATE OR DELETE ON rings FOR EACH ROW EXECUTE FUNCTION rings_creator_fixed();

CREATE FUNCTION ring_creator_stays_member() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM rings r WHERE r.ring = OLD.ring AND r.creator_id = OLD.participant_id) THEN
        IF TG_OP = 'DELETE' OR NEW.state <> 'active' OR NEW.participant_id <> OLD.participant_id OR NEW.ring <> OLD.ring THEN
            RAISE EXCEPTION 'ring_creator_fixed: the creator stays an active member of its ring';
        END IF;
    END IF;
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER ring_creator_stays_member BEFORE UPDATE OR DELETE ON ring_members FOR EACH ROW EXECUTE FUNCTION ring_creator_stays_member();
