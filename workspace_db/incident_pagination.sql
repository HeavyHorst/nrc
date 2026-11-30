-- Explicit offline schema 13 -> 14. Index canonical opening time, not the
-- mutable updated_at changed by recovery, acknowledgment or assignment.
CREATE TEMP TABLE nrc_incident_page_v14_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_incident_page_v14_guard SELECT application_id=0x4e524351 AND user_version=13
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_incident_page_v14_guard;

ALTER TABLE assets ADD COLUMN incident_opened_at INTEGER GENERATED ALWAYS AS (
 CASE WHEN asset_type=16 THEN CAST(json_extract(CAST(preview AS TEXT),'$.opened_at') AS INTEGER) END
) VIRTUAL;
CREATE INDEX incident_opened_page ON assets(workspace,incident_opened_at DESC,id DESC) WHERE asset_type=16;
PRAGMA user_version=14;
