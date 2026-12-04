-- Offline schema 32 -> 33. Undated tasks sort last and ID ties stay ascending.
CREATE TEMP TABLE nrc_task_due_v33_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_task_due_v33_guard SELECT application_id=0x4e524351 AND user_version=32
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_task_due_v33_guard;

CREATE INDEX tasks_due_page_asc ON tasks(workspace,(due_at=0),due_at,id,status);
CREATE INDEX tasks_due_page_desc ON tasks(workspace,(due_at=0),due_at DESC,id,status);
PRAGMA user_version=33;
