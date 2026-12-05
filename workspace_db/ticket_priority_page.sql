-- Offline schema 36 -> 37. Seek pages within the four ticket priority ranks.
CREATE TEMP TABLE ticket_priority_page_v37_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO ticket_priority_page_v37_guard SELECT application_id=0x4e524351 AND user_version=36
 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_priority_page_v37_guard;

ALTER TABLE ticket_metadata ADD COLUMN priority_key INTEGER GENERATED ALWAYS AS
 (CASE CAST(priority AS TEXT) WHEN '' THEN 1 WHEN 'normal' THEN 1 WHEN 'high' THEN 2 WHEN 'urgent' THEN 3 ELSE 0 END) VIRTUAL;
CREATE INDEX ticket_priority_order ON ticket_metadata(workspace,priority_key,asset_id DESC);
CREATE INDEX ticket_priority_filtered_order ON ticket_metadata(workspace,status,assignee,priority_key,asset_id DESC);
PRAGMA user_version=37;
