-- Offline schema 25 -> 26. Cover the Blocked facet's exact count and priority keys.
CREATE TEMP TABLE task_blocked_page_v26_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO task_blocked_page_v26_guard SELECT application_id=0x4e524351 AND user_version=25
 FROM pragma_application_id,pragma_user_version;
DROP TABLE task_blocked_page_v26_guard;

CREATE INDEX tasks_blocked_page ON tasks(workspace,priority DESC,id,status,blocked_by)
 WHERE status BETWEEN 0 AND 3 AND blocked_by!=x'0000000000000000';
PRAGMA user_version=26;
