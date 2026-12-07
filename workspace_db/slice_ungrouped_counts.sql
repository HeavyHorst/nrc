-- Offline schema 38 -> 39. Backfill exact counts for ungrouped Slice pages.
CREATE TEMP TABLE slice_ungrouped_v39_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO slice_ungrouped_v39_guard SELECT application_id=0x4e524351 AND user_version=38
 FROM pragma_application_id,pragma_user_version;
DROP TABLE slice_ungrouped_v39_guard;

ALTER TABLE slice_register_totals ADD COLUMN ungrouped INTEGER NOT NULL DEFAULT 0 CHECK(ungrouped>=0);
UPDATE slice_register_totals AS t SET ungrouped=(SELECT count(*) FROM slice_metadata
 WHERE workspace=t.workspace AND group_id=zeroblob(8) AND closed=t.closed);

DROP TRIGGER slice_register_metadata_insert;
DROP TRIGGER slice_register_metadata_delete;
DROP TRIGGER slice_register_metadata_close;

CREATE TRIGGER slice_register_metadata_insert AFTER INSERT ON slice_metadata BEGIN
 INSERT INTO slice_register_totals(workspace,closed,total,ungrouped)
 VALUES(NEW.workspace,NEW.closed,1,NEW.group_id=zeroblob(8))
 ON CONFLICT(workspace,closed) DO UPDATE SET total=total+1,ungrouped=ungrouped+excluded.ungrouped;
 INSERT INTO slice_register_issues SELECT * FROM slice_register_detected_issues
 WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
END;
CREATE TRIGGER slice_register_metadata_delete AFTER DELETE ON slice_metadata BEGIN
 UPDATE slice_register_totals SET total=total-1,ungrouped=ungrouped-(OLD.group_id=zeroblob(8))
 WHERE workspace=OLD.workspace AND closed=OLD.closed;
 DELETE FROM slice_register_issues WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
END;
CREATE TRIGGER slice_register_metadata_close AFTER UPDATE OF closed ON slice_metadata WHEN OLD.closed!=NEW.closed BEGIN
 UPDATE slice_register_totals SET total=total-1,ungrouped=ungrouped-(OLD.group_id=zeroblob(8))
 WHERE workspace=OLD.workspace AND closed=OLD.closed;
 INSERT INTO slice_register_totals(workspace,closed,total,ungrouped)
 VALUES(NEW.workspace,NEW.closed,1,NEW.group_id=zeroblob(8))
 ON CONFLICT(workspace,closed) DO UPDATE SET total=total+1,ungrouped=ungrouped+excluded.ungrouped;
 UPDATE slice_register_issues SET closed=NEW.closed WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
END;
CREATE TRIGGER slice_register_metadata_group AFTER UPDATE OF group_id ON slice_metadata
 WHEN OLD.closed=NEW.closed AND (OLD.group_id=zeroblob(8))!=(NEW.group_id=zeroblob(8)) BEGIN
 UPDATE slice_register_totals SET ungrouped=ungrouped+(NEW.group_id=zeroblob(8))-(OLD.group_id=zeroblob(8))
 WHERE workspace=NEW.workspace AND closed=NEW.closed;
END;

PRAGMA user_version=39;
