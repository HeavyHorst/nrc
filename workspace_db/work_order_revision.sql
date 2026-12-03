-- Offline schema 26 -> 27. Missing per-workspace revisions read as zero,
-- so existing task rows do not need a backfill.
CREATE TEMP TABLE work_order_revision_v27_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO work_order_revision_v27_guard SELECT application_id=0x4e524351 AND user_version=26
 FROM pragma_application_id,pragma_user_version;
DROP TABLE work_order_revision_v27_guard;

CREATE TABLE work_order_revision (
    workspace BLOB PRIMARY KEY,
    revision INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

CREATE TRIGGER work_order_task_insert AFTER INSERT ON tasks BEGIN
    INSERT INTO work_order_revision VALUES(new.workspace, 1)
    ON CONFLICT(workspace) DO UPDATE SET revision=revision+1;
END;

CREATE TRIGGER work_order_task_delete AFTER DELETE ON tasks BEGIN
    INSERT INTO work_order_revision VALUES(old.workspace, 1)
    ON CONFLICT(workspace) DO UPDATE SET revision=revision+1;
END;

-- Include all task fields consumed by selection, ranking or prerequisite lookup.
CREATE TRIGGER work_order_task_update
AFTER UPDATE OF workspace,id,status,priority,due_at,blocked_by,assignee,project,color ON tasks
WHEN old.workspace!=new.workspace OR old.id!=new.id OR old.status!=new.status
  OR old.priority!=new.priority OR old.due_at!=new.due_at OR old.blocked_by!=new.blocked_by
  OR old.assignee!=new.assignee OR old.project!=new.project OR old.color!=new.color
BEGIN
    INSERT INTO work_order_revision VALUES(new.workspace, 1)
    ON CONFLICT(workspace) DO UPDATE SET revision=revision+1;
    INSERT INTO work_order_revision SELECT old.workspace, 1 WHERE old.workspace!=new.workspace
    ON CONFLICT(workspace) DO UPDATE SET revision=revision+1;
END;

PRAGMA user_version=27;
