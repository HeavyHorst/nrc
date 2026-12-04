-- Offline schema 28 -> 29. Requires NRC's nrc_lower function for the backfill.
CREATE TEMP TABLE ticket_title_page_v29_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO ticket_title_page_v29_guard SELECT application_id=0x4e524351 AND user_version=28
 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_title_page_v29_guard;

ALTER TABLE ticket_metadata ADD COLUMN title_key BLOB NOT NULL DEFAULT x'';
UPDATE ticket_metadata SET title_key=nrc_lower(title);
CREATE INDEX ticket_title_order ON ticket_metadata(workspace,title_key,asset_id DESC);
PRAGMA user_version=29;
