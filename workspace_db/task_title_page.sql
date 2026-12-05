-- Offline schema 35 -> 36. Both directions keep unsigned task-ID ties ascending.
CREATE TEMP TABLE nrc_task_title_page_v36_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_task_title_page_v36_guard SELECT application_id=0x4e524351 AND user_version=35
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_task_title_page_v36_guard;

CREATE INDEX tasks_title_asc ON tasks(workspace,title,id,status);
CREATE INDEX tasks_title_desc ON tasks(workspace,title DESC,id,status);
PRAGMA user_version=36;
