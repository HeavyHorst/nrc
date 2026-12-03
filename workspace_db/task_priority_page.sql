-- Offline schema 24 -> 25. Both directions keep unsigned task-ID ties ascending.
CREATE TEMP TABLE task_priority_page_v25_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO task_priority_page_v25_guard SELECT application_id=0x4e524351 AND user_version=24
 FROM pragma_application_id,pragma_user_version;
DROP TABLE task_priority_page_v25_guard;

CREATE INDEX tasks_priority_asc ON tasks(workspace,priority,id,status) WHERE status BETWEEN 0 AND 3;
CREATE INDEX tasks_priority_desc ON tasks(workspace,priority DESC,id,status) WHERE status BETWEEN 0 AND 3;
PRAGMA user_version=25;
