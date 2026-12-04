-- Offline schema 34 -> 35. Cover task pages ordered by creation date.
CREATE TEMP TABLE nrc_task_created_page_v35_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_task_created_page_v35_guard SELECT application_id=0x4e524351 AND user_version=34
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_task_created_page_v35_guard;

CREATE INDEX tasks_created_asc ON tasks(workspace,created_at,id,status);
CREATE INDEX tasks_created_desc ON tasks(workspace,created_at DESC,id,status);
PRAGMA user_version=35;
