-- Offline schema 27 -> 28. Cover descending priority pages and backfill exact totals.
CREATE TEMP TABLE task_color_page_v28_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO task_color_page_v28_guard SELECT application_id=0x4e524351 AND user_version=27
 FROM pragma_application_id,pragma_user_version;
DROP TABLE task_color_page_v28_guard;

CREATE INDEX tasks_color_priority_desc ON tasks(workspace,color,priority DESC,id,status);

CREATE TABLE workspace_task_color_counts (
    workspace BLOB NOT NULL, color INTEGER NOT NULL, status INTEGER NOT NULL,
    total INTEGER NOT NULL CHECK(total >= 0), PRIMARY KEY(workspace,color,status)
) STRICT, WITHOUT ROWID;

INSERT INTO workspace_task_color_counts
 SELECT workspace,color,status,count(*) FROM tasks GROUP BY workspace,color,status;

CREATE TRIGGER task_color_count_insert AFTER INSERT ON tasks BEGIN
    INSERT INTO workspace_task_color_counts VALUES(new.workspace,new.color,new.status,1)
    ON CONFLICT(workspace,color,status) DO UPDATE SET total=total+1;
END;

CREATE TRIGGER task_color_count_delete AFTER DELETE ON tasks BEGIN
    UPDATE workspace_task_color_counts SET total=total-1 WHERE workspace=old.workspace AND color=old.color AND status=old.status;
    DELETE FROM workspace_task_color_counts WHERE workspace=old.workspace AND color=old.color AND status=old.status AND total=0;
END;

CREATE TRIGGER task_color_count_update AFTER UPDATE OF workspace,color,status ON tasks
WHEN old.workspace!=new.workspace OR old.color!=new.color OR old.status!=new.status BEGIN
    UPDATE workspace_task_color_counts SET total=total-1 WHERE workspace=old.workspace AND color=old.color AND status=old.status;
    DELETE FROM workspace_task_color_counts WHERE workspace=old.workspace AND color=old.color AND status=old.status AND total=0;
    INSERT INTO workspace_task_color_counts VALUES(new.workspace,new.color,new.status,1)
    ON CONFLICT(workspace,color,status) DO UPDATE SET total=total+1;
END;

PRAGMA user_version=28;
