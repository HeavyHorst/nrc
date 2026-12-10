-- Offline schema 42 -> 43. Backfill before enabling incremental maintenance.
CREATE TEMP TABLE project_inspector_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO project_inspector_guard SELECT application_id=0x4e524351 AND user_version=42
 FROM pragma_application_id,pragma_user_version;
DROP TABLE project_inspector_guard;

CREATE TABLE customer_project_counts (
 workspace BLOB NOT NULL, project_id BLOB NOT NULL,
 open_count INTEGER NOT NULL CHECK(open_count>=0), active_count INTEGER NOT NULL CHECK(active_count>=0), done_count INTEGER NOT NULL CHECK(done_count>=0),
 PRIMARY KEY(workspace,project_id), FOREIGN KEY(workspace,project_id) REFERENCES customer_projects(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
INSERT INTO customer_project_counts SELECT workspace,project_id,sum(status=0),sum(status=1),sum(status=2)
 FROM customer_project_tasks GROUP BY workspace,project_id;
CREATE TRIGGER project_count_add AFTER INSERT ON customer_project_tasks BEGIN
 INSERT INTO customer_project_counts VALUES(NEW.workspace,NEW.project_id,NEW.status=0,NEW.status=1,NEW.status=2)
 ON CONFLICT(workspace,project_id) DO UPDATE SET open_count=open_count+excluded.open_count,
 active_count=active_count+excluded.active_count,done_count=done_count+excluded.done_count;
END;
CREATE TRIGGER project_count_remove AFTER DELETE ON customer_project_tasks BEGIN
 UPDATE customer_project_counts SET open_count=open_count-(OLD.status=0),active_count=active_count-(OLD.status=1),done_count=done_count-(OLD.status=2)
 WHERE (workspace,project_id)=(OLD.workspace,OLD.project_id);
END;
CREATE TRIGGER project_count_change AFTER UPDATE OF status ON customer_project_tasks WHEN NEW.status!=OLD.status BEGIN
 UPDATE customer_project_counts SET open_count=open_count+(NEW.status=0)-(OLD.status=0),active_count=active_count+(NEW.status=1)-(OLD.status=1),done_count=done_count+(NEW.status=2)-(OLD.status=2)
 WHERE (workspace,project_id)=(NEW.workspace,NEW.project_id);
END;

CREATE TABLE customer_project_targets (
 workspace BLOB NOT NULL, project_id BLOB NOT NULL, kind TEXT NOT NULL CHECK(kind IN ('ticket','review')),
 target_id BLOB NOT NULL CHECK(length(target_id)=8), direct INTEGER NOT NULL CHECK(direct IN (0,1)), task_count INTEGER NOT NULL CHECK(task_count>=0),
 PRIMARY KEY(workspace,project_id,kind,target_id), FOREIGN KEY(workspace,project_id) REFERENCES customer_projects(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
INSERT INTO customer_project_targets SELECT workspace,project_id,kind,target_id,0,count(*) FROM customer_project_links GROUP BY workspace,project_id,kind,target_id;
CREATE INDEX project_target_ticket_delete ON customer_project_targets(workspace,target_id) WHERE kind='ticket';
CREATE TRIGGER project_target_add AFTER INSERT ON customer_project_links BEGIN
 INSERT INTO customer_project_targets VALUES(NEW.workspace,NEW.project_id,NEW.kind,NEW.target_id,0,1)
 ON CONFLICT(workspace,project_id,kind,target_id) DO UPDATE SET task_count=task_count+1;
END;
CREATE TRIGGER project_target_remove AFTER DELETE ON customer_project_links BEGIN
 UPDATE customer_project_targets SET task_count=task_count-1 WHERE (workspace,project_id,kind,target_id)=(OLD.workspace,OLD.project_id,OLD.kind,OLD.target_id);
 DELETE FROM customer_project_targets WHERE (workspace,project_id,kind,target_id)=(OLD.workspace,OLD.project_id,OLD.kind,OLD.target_id) AND task_count=0 AND direct=0;
END;
-- A deleted group retains only its issued ID, so a stale client can never
-- assign a task to a different group after deletion and recreation.
CREATE TABLE customer_project_groups (
 workspace BLOB NOT NULL, project_id BLOB NOT NULL, id BLOB NOT NULL CHECK(length(id)=8),
 title TEXT CHECK(length(CAST(title AS BLOB)) BETWEEN 1 AND 256),
 open_count INTEGER NOT NULL DEFAULT 0 CHECK(open_count>=0), active_count INTEGER NOT NULL DEFAULT 0 CHECK(active_count>=0), done_count INTEGER NOT NULL DEFAULT 0 CHECK(done_count>=0),
 PRIMARY KEY(workspace,project_id,id), FOREIGN KEY(workspace,project_id) REFERENCES customer_projects(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
CREATE INDEX project_group_page ON customer_project_groups(workspace,project_id,id) WHERE title IS NOT NULL;
ALTER TABLE customer_project_tasks ADD COLUMN group_id BLOB NOT NULL DEFAULT x'0000000000000000' CHECK(length(group_id)=8);
CREATE INDEX project_group_tasks ON customer_project_tasks(workspace,project_id,group_id,id);
CREATE INDEX project_group_urgent ON customer_project_tasks(workspace,project_id,group_id,id) WHERE urgent=1;
CREATE TRIGGER project_group_count_add AFTER INSERT ON customer_project_tasks WHEN NEW.group_id!=zeroblob(8) BEGIN
 UPDATE customer_project_groups SET open_count=open_count+(NEW.status=0), active_count=active_count+(NEW.status=1),done_count=done_count+(NEW.status=2)
 WHERE (workspace,project_id,id)=(NEW.workspace,NEW.project_id,NEW.group_id);
END;
CREATE TRIGGER project_group_count_remove AFTER DELETE ON customer_project_tasks WHEN OLD.group_id!=zeroblob(8) BEGIN
 UPDATE customer_project_groups SET open_count=open_count-(OLD.status=0), active_count=active_count-(OLD.status=1),done_count=done_count-(OLD.status=2)
 WHERE (workspace,project_id,id)=(OLD.workspace,OLD.project_id,OLD.group_id);
END;
CREATE TRIGGER project_group_count_change AFTER UPDATE OF status,group_id ON customer_project_tasks WHEN NEW.status!=OLD.status OR NEW.group_id!=OLD.group_id BEGIN
 UPDATE customer_project_groups SET open_count=open_count-(OLD.status=0), active_count=active_count-(OLD.status=1),done_count=done_count-(OLD.status=2)
 WHERE (workspace,project_id,id)=(OLD.workspace,OLD.project_id,OLD.group_id);
 UPDATE customer_project_groups SET open_count=open_count+(NEW.status=0), active_count=active_count+(NEW.status=1),done_count=done_count+(NEW.status=2)
 WHERE (workspace,project_id,id)=(NEW.workspace,NEW.project_id,NEW.group_id);
END;
PRAGMA user_version=43;
