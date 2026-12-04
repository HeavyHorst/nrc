-- Offline schema 33 -> 34. Cover overdue counts and priority candidates.
CREATE TEMP TABLE nrc_task_overdue_v34_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_task_overdue_v34_guard SELECT application_id=0x4e524351 AND user_version=33
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_task_overdue_v34_guard;

CREATE INDEX tasks_overdue ON tasks(workspace,status,due_at,priority) WHERE due_at>0 AND +status BETWEEN 0 AND 2;
PRAGMA user_version=34;
