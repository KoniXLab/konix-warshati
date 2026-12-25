-- 025: vehicle photos, unlimited 1..inf (dear, 21 Dec 2026).
--
-- Decision: app.attachments already supports owner_type='vehicle' with
-- register_attachment + ui.attachments, so vehicle photos extend it
-- instead of a new table. UI contract: ui.vehicle_photos view +
-- api.add_vehicle_photo / api.delete_vehicle_photo.
-- attachments.sha256 is NOT NULL; the UI saves the file first and passes
-- only its path, so add_vehicle_photo stores sha256(path || id) as a
-- placeholder digest (documented, not a content hash).
-- No FK from attachments to vehicles, so a trigger removes a vehicle's
-- photo rows on hard delete of the vehicle (cascade equivalent).
-- attachments already has version + zz_touch_version from 024.

BEGIN;

CREATE OR REPLACE FUNCTION api.add_vehicle_photo(p_vehicle uuid, p_path text,
    p_caption text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_id uuid := gen_random_uuid();
BEGIN
    IF p_path IS NULL OR btrim(p_path) = '' THEN
        RAISE EXCEPTION 'GM_PHOTO_PATH: photo path is empty';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM app.vehicles
                   WHERE id = p_vehicle AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'GM_NOT_FOUND: vehicle';
    END IF;
    INSERT INTO app.attachments(id, owner_type, owner_id, file_path, sha256,
                                description)
    VALUES (v_id, 'vehicle', p_vehicle, p_path,
            encode(sha256(convert_to(p_path || v_id::text, 'UTF8')), 'hex'),
            p_caption);
    PERFORM api.log_event('vehicle.photo_added', 'vehicle', p_vehicle,
        jsonb_build_object('attachment_id', v_id, 'path', p_path));
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.delete_vehicle_photo(p_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_vehicle uuid;
BEGIN
    UPDATE app.attachments SET deleted_at = now()
     WHERE id = p_id AND owner_type = 'vehicle' AND deleted_at IS NULL
    RETURNING owner_id INTO v_vehicle;
    IF v_vehicle IS NULL THEN
        RAISE EXCEPTION 'GM_NOT_FOUND: vehicle photo';
    END IF;
    PERFORM api.log_event('vehicle.photo_deleted', 'vehicle', v_vehicle,
        jsonb_build_object('attachment_id', p_id));
    RETURN true;
END $$;

CREATE OR REPLACE VIEW ui.vehicle_photos AS
SELECT a.id, a.owner_id AS vehicle_id, a.file_path AS path,
       a.description AS caption, a.created_at
FROM app.attachments a
WHERE a.owner_type = 'vehicle' AND a.deleted_at IS NULL
ORDER BY a.created_at, a.id;

CREATE OR REPLACE FUNCTION app.delete_vehicle_photos()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM app.attachments
     WHERE owner_type = 'vehicle' AND owner_id = OLD.id;
    RETURN OLD;
END $$;

DROP TRIGGER IF EXISTS vehicle_photos_cascade ON app.vehicles;
CREATE TRIGGER vehicle_photos_cascade
    BEFORE DELETE ON app.vehicles
    FOR EACH ROW EXECUTE FUNCTION app.delete_vehicle_photos();

GRANT SELECT ON ui.vehicle_photos TO garage_ui;
GRANT EXECUTE ON FUNCTION api.add_vehicle_photo(uuid, text, text) TO garage_ui;
GRANT EXECUTE ON FUNCTION api.delete_vehicle_photo(uuid) TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 25)
 WHERE id = 1;

COMMIT;
