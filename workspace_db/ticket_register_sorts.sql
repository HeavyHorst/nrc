CREATE TEMP TABLE ticket_v17_guard(ok INTEGER CHECK(ok=1));
INSERT INTO ticket_v17_guard SELECT application_id=0x4e524351 AND user_version=16 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_v17_guard;
-- The existing ticket backfill gate now covers both sort projections.
INSERT OR IGNORE INTO ticket_company_backfill SELECT 1 WHERE EXISTS(SELECT 1 FROM ticket_metadata);
CREATE TABLE ticket_register_sort(
 workspace BLOB NOT NULL, asset_id BLOB NOT NULL, contact_ref BLOB NOT NULL,
 contact_fallback BLOB NOT NULL, contact_key BLOB, status_key BLOB NOT NULL, assignee_key BLOB NOT NULL,
 PRIMARY KEY(workspace,asset_id),
 FOREIGN KEY(workspace,asset_id) REFERENCES ticket_metadata(workspace,asset_id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
CREATE INDEX ticket_contact_asc ON ticket_register_sort(workspace,contact_key,asset_id DESC);
CREATE INDEX ticket_contact_desc ON ticket_register_sort(workspace,contact_key DESC,asset_id DESC);
CREATE INDEX ticket_status_asc ON ticket_register_sort(workspace,status_key,asset_id DESC);
CREATE INDEX ticket_status_desc ON ticket_register_sort(workspace,status_key DESC,asset_id DESC);
CREATE INDEX ticket_assignee_asc ON ticket_register_sort(workspace,assignee_key,asset_id DESC);
CREATE INDEX ticket_assignee_desc ON ticket_register_sort(workspace,assignee_key DESC,asset_id DESC);
CREATE INDEX ticket_contact_ref ON ticket_register_sort(workspace,contact_ref) WHERE contact_ref!=zeroblob(8);
CREATE INDEX ticket_contact_private ON ticket_register_sort(workspace) WHERE contact_key IS NULL;
CREATE TRIGGER ticket_contact_asset_insert AFTER INSERT ON assets BEGIN
 UPDATE ticket_register_sort SET contact_key=CASE WHEN NEW.asset_type=6 THEN NULL ELSE coalesce((SELECT nrc_ticket_link_title(NEW.preview)),contact_fallback) END
 WHERE workspace=NEW.workspace AND unlikely(contact_ref=NEW.id) AND contact_ref!=zeroblob(8);
END;
CREATE TRIGGER ticket_contact_asset_update AFTER UPDATE OF preview,asset_type ON assets
 WHEN OLD.preview IS NOT NEW.preview OR OLD.asset_type!=NEW.asset_type BEGIN
 UPDATE ticket_register_sort SET contact_key=CASE WHEN NEW.asset_type=6 THEN NULL ELSE coalesce((SELECT nrc_ticket_link_title(NEW.preview)),contact_fallback) END
 WHERE workspace=NEW.workspace AND unlikely(contact_ref=NEW.id) AND contact_ref!=zeroblob(8);
END;
CREATE TRIGGER ticket_contact_asset_delete AFTER DELETE ON assets BEGIN
 UPDATE ticket_register_sort SET contact_key=contact_fallback WHERE workspace=OLD.workspace AND unlikely(contact_ref=OLD.id) AND contact_ref!=zeroblob(8);
END;
PRAGMA user_version=17;
