-- Offline schema 21 -> 22. Materialize ticket activity before enabling indexed paging.
CREATE TEMP TABLE ticket_activity_v22_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO ticket_activity_v22_guard SELECT application_id=0x4e524351 AND user_version=21
 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_activity_v22_guard;

CREATE TABLE ticket_activity (
 workspace BLOB NOT NULL, asset_id BLOB NOT NULL, last_activity_at INTEGER NOT NULL,
 PRIMARY KEY(workspace,asset_id),
 FOREIGN KEY(workspace,asset_id) REFERENCES assets(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;

INSERT INTO ticket_activity
 SELECT a.workspace,a.id,max(a.created_at,coalesce((SELECT e.created_at FROM ticket_entry_metadata e
 WHERE e.workspace=a.workspace AND e.ticket_id=a.id ORDER BY e.created_at DESC LIMIT 1),a.created_at))
 FROM assets a WHERE a.asset_type=13;
CREATE INDEX ticket_activity_order ON ticket_activity(workspace,last_activity_at DESC,asset_id DESC);

-- Use the same source as backfill and the fallback activity query.
-- On insert, existing children can occur during out-of-order offline import.
CREATE TRIGGER ticket_activity_create AFTER INSERT ON assets WHEN new.asset_type=13 BEGIN
 INSERT INTO ticket_activity VALUES(new.workspace,new.id,max(new.created_at,coalesce((SELECT e.created_at
 FROM ticket_entry_metadata e WHERE e.workspace=new.workspace AND e.ticket_id=new.id
 ORDER BY e.created_at DESC LIMIT 1),new.created_at)));
END;

-- An edit can restore metadata missing at backfill time. Ordinary re-projection
-- preserves created_at, so the strict comparison avoids rewriting the rank.
CREATE TRIGGER ticket_activity_append AFTER INSERT ON ticket_entry_metadata BEGIN
 UPDATE ticket_activity SET last_activity_at=new.created_at
 WHERE workspace=new.workspace AND asset_id=new.ticket_id AND last_activity_at<new.created_at;
END;

-- The entry's metadata is already gone after the foreign-key cascade. Seek
-- the next newest entry only when the removed timestamp matched the maximum.
CREATE TRIGGER ticket_activity_remove AFTER DELETE ON assets WHEN old.asset_type=14 AND old.parent_type=2 BEGIN
 UPDATE ticket_activity SET last_activity_at=(SELECT max(a.created_at,coalesce((SELECT e.created_at
 FROM ticket_entry_metadata e WHERE e.workspace=old.workspace AND e.ticket_id=old.parent_id
 ORDER BY e.created_at DESC LIMIT 1),a.created_at)) FROM assets a WHERE a.workspace=old.workspace AND a.id=old.parent_id)
 WHERE workspace=old.workspace AND asset_id=old.parent_id AND last_activity_at=old.created_at;
END;

-- Count the same rows as the unfiltered query, even while the other sort
-- projections are waiting for an offline rebuild.
CREATE TABLE ticket_workspace_counts (
 workspace BLOB PRIMARY KEY, total INTEGER NOT NULL CHECK(total>=0)
) STRICT, WITHOUT ROWID;
INSERT INTO ticket_workspace_counts SELECT workspace,count(*) FROM ticket_metadata GROUP BY workspace;
CREATE TRIGGER ticket_workspace_count_insert AFTER INSERT ON ticket_metadata BEGIN
 INSERT INTO ticket_workspace_counts VALUES(new.workspace,1)
 ON CONFLICT(workspace) DO UPDATE SET total=total+1;
END;
CREATE TRIGGER ticket_workspace_count_delete AFTER DELETE ON ticket_metadata BEGIN
 UPDATE ticket_workspace_counts SET total=total-1 WHERE workspace=old.workspace;
 DELETE FROM ticket_workspace_counts WHERE workspace=old.workspace AND total=0;
END;

PRAGMA user_version=22;
