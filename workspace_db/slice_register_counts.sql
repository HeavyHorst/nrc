-- Offline schema 23 -> 24. Backfill exact unfiltered register totals and issues.
CREATE TEMP TABLE slice_register_v24_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO slice_register_v24_guard SELECT application_id=0x4e524351 AND user_version=23
 FROM pragma_application_id,pragma_user_version;
DROP TABLE slice_register_v24_guard;

CREATE TABLE slice_register_totals (
 workspace BLOB, closed INTEGER, total INTEGER NOT NULL CHECK(total>=0),
 PRIMARY KEY(workspace,closed)
) STRICT, WITHOUT ROWID;
CREATE TABLE slice_register_issues (
 workspace BLOB, slice_id BLOB, closed INTEGER NOT NULL, issue INTEGER NOT NULL,
 PRIMARY KEY(workspace,slice_id)
) STRICT, WITHOUT ROWID;
CREATE INDEX slice_register_issue_scope ON slice_register_issues(workspace,issue,closed);

-- Issue 1 is a missing summary; issue 2 is a counter that cannot fit on the wire.
CREATE VIEW slice_register_detected_issues AS
 SELECT m.workspace,m.asset_id AS slice_id,m.closed,CASE WHEN s.slice_id IS NULL THEN 1 ELSE 2 END AS issue
 FROM slice_metadata m LEFT JOIN slice_summaries s ON s.workspace=m.workspace AND s.slice_id=m.asset_id
 WHERE s.slice_id IS NULL OR max(s.backlog,s.todo,s.in_progress,s.done,s.blocked,s.notes,s.files,s.tickets)>65535;

INSERT INTO slice_register_totals SELECT workspace,closed,count(*) FROM slice_metadata GROUP BY workspace,closed;
INSERT INTO slice_register_issues SELECT * FROM slice_register_detected_issues;

CREATE TRIGGER slice_register_metadata_insert AFTER INSERT ON slice_metadata BEGIN
 INSERT INTO slice_register_totals VALUES(NEW.workspace,NEW.closed,1)
 ON CONFLICT(workspace,closed) DO UPDATE SET total=total+1;
 INSERT INTO slice_register_issues SELECT * FROM slice_register_detected_issues
 WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
END;
CREATE TRIGGER slice_register_metadata_delete AFTER DELETE ON slice_metadata BEGIN
 UPDATE slice_register_totals SET total=total-1 WHERE workspace=OLD.workspace AND closed=OLD.closed;
 DELETE FROM slice_register_issues WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
END;
CREATE TRIGGER slice_register_metadata_close AFTER UPDATE OF closed ON slice_metadata WHEN OLD.closed!=NEW.closed BEGIN
 UPDATE slice_register_totals SET total=total-1 WHERE workspace=OLD.workspace AND closed=OLD.closed;
 INSERT INTO slice_register_totals VALUES(NEW.workspace,NEW.closed,1)
 ON CONFLICT(workspace,closed) DO UPDATE SET total=total+1;
 UPDATE slice_register_issues SET closed=NEW.closed WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
END;
CREATE TRIGGER slice_register_summary_insert AFTER INSERT ON slice_summaries BEGIN
 DELETE FROM slice_register_issues WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id;
 INSERT INTO slice_register_issues SELECT * FROM slice_register_detected_issues
 WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id;
END;
CREATE TRIGGER slice_register_summary_delete AFTER DELETE ON slice_summaries BEGIN
 DELETE FROM slice_register_issues WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id;
 INSERT INTO slice_register_issues SELECT * FROM slice_register_detected_issues
 WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id;
END;
CREATE TRIGGER slice_register_summary_overflow AFTER UPDATE OF backlog,todo,in_progress,done,blocked,notes,files,tickets
 ON slice_summaries WHEN (max(OLD.backlog,OLD.todo,OLD.in_progress,OLD.done,OLD.blocked,OLD.notes,OLD.files,OLD.tickets)>65535)
 != (max(NEW.backlog,NEW.todo,NEW.in_progress,NEW.done,NEW.blocked,NEW.notes,NEW.files,NEW.tickets)>65535) BEGIN
 DELETE FROM slice_register_issues WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id;
 INSERT INTO slice_register_issues SELECT * FROM slice_register_detected_issues
 WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id;
END;

PRAGMA user_version=24;
