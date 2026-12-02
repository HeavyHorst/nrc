-- Offline schema 20 -> 21. Cover priority-filtered follow-up counts and pages.
CREATE TEMP TABLE ticket_priority_due_v21_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO ticket_priority_due_v21_guard SELECT application_id=0x4e524351 AND user_version=20
 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_priority_due_v21_guard;

CREATE INDEX ticket_priority_due ON ticket_metadata(workspace, priority, follow_up_at, asset_id);
PRAGMA user_version=21;
