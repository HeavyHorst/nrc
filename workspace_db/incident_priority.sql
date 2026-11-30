-- Explicit offline schema 14 -> 15. Keep active incidents before history.
CREATE TEMP TABLE nrc_incident_priority_v15_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_incident_priority_v15_guard SELECT application_id=0x4e524351 AND user_version=14
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_incident_priority_v15_guard;

ALTER TABLE assets ADD COLUMN incident_priority INTEGER GENERATED ALWAYS AS (
 CASE WHEN asset_type=16 THEN CASE WHEN json_extract(CAST(preview AS TEXT),'$.status')='firing' THEN 1 ELSE 0 END END
) VIRTUAL;
DROP INDEX incident_opened_page;
CREATE INDEX incident_opened_page ON assets(workspace,incident_priority DESC,incident_opened_at DESC,id DESC) WHERE asset_type=16;
PRAGMA user_version=15;
