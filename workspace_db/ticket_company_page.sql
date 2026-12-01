-- Existing shards retain the legacy reader until projection-builder succeeds.
CREATE TEMP TABLE ticket_v16_guard(ok INTEGER CHECK(ok=1));
INSERT INTO ticket_v16_guard SELECT application_id=0x4e524351 AND user_version=15 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_v16_guard;
CREATE TABLE ticket_company_backfill(required INTEGER PRIMARY KEY CHECK(required=1));
INSERT INTO ticket_company_backfill SELECT 1 WHERE EXISTS(SELECT 1 FROM ticket_metadata);
CREATE TABLE ticket_company_sort(
 workspace BLOB NOT NULL, asset_id BLOB NOT NULL, company_ref BLOB NOT NULL,
 fallback BLOB NOT NULL, sort_key BLOB,
 PRIMARY KEY(workspace,asset_id),
 FOREIGN KEY(workspace,asset_id) REFERENCES ticket_metadata(workspace,asset_id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
CREATE INDEX ticket_company_asc ON ticket_company_sort(workspace,sort_key,asset_id DESC);
CREATE INDEX ticket_company_desc ON ticket_company_sort(workspace,sort_key DESC,asset_id DESC);
CREATE INDEX ticket_company_ref ON ticket_company_sort(workspace,company_ref) WHERE company_ref!=zeroblob(8);
-- Legacy tickets can point at reminders. Their titles may be actor-dependent.
CREATE INDEX ticket_company_private ON ticket_company_sort(workspace) WHERE sort_key IS NULL;
CREATE TABLE ticket_company_totals(workspace BLOB PRIMARY KEY, total INTEGER NOT NULL CHECK(total>=0)) STRICT, WITHOUT ROWID;
CREATE TRIGGER ticket_company_count_insert AFTER INSERT ON ticket_company_sort BEGIN
 INSERT INTO ticket_company_totals VALUES(NEW.workspace,1) ON CONFLICT(workspace) DO UPDATE SET total=total+1;
END;
CREATE TRIGGER ticket_company_count_delete AFTER DELETE ON ticket_company_sort BEGIN
 UPDATE ticket_company_totals SET total=total-1 WHERE workspace=OLD.workspace;
 DELETE FROM ticket_company_totals WHERE workspace=OLD.workspace AND total=0;
END;
-- Without statistics the planner prefers the workspace prefix of the PK.
-- Almost every asset has no incoming company links; seek by the full reference.
CREATE TRIGGER ticket_company_asset_insert AFTER INSERT ON assets BEGIN
 UPDATE ticket_company_sort SET sort_key=CASE WHEN NEW.asset_type=6 THEN NULL ELSE coalesce((SELECT nrc_ticket_link_title(NEW.preview)),fallback) END
 WHERE workspace=NEW.workspace AND unlikely(company_ref=NEW.id) AND company_ref!=zeroblob(8);
END;
CREATE TRIGGER ticket_company_asset_update AFTER UPDATE OF preview,asset_type ON assets
 WHEN OLD.preview IS NOT NEW.preview OR OLD.asset_type!=NEW.asset_type BEGIN
 UPDATE ticket_company_sort SET sort_key=CASE WHEN NEW.asset_type=6 THEN NULL ELSE coalesce((SELECT nrc_ticket_link_title(NEW.preview)),fallback) END
 WHERE workspace=NEW.workspace AND unlikely(company_ref=NEW.id) AND company_ref!=zeroblob(8);
END;
CREATE TRIGGER ticket_company_asset_delete AFTER DELETE ON assets BEGIN
 UPDATE ticket_company_sort SET sort_key=fallback WHERE workspace=OLD.workspace AND unlikely(company_ref=OLD.id) AND company_ref!=zeroblob(8);
END;
PRAGMA user_version=16;
