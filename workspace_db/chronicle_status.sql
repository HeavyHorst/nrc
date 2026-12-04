-- Offline schema 30 -> 31. Count acknowledged inputs without scanning history.
CREATE TEMP TABLE nrc_chronicle_status_v31_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_chronicle_status_v31_guard SELECT application_id=0x4e524351 AND user_version=30
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_chronicle_status_v31_guard;

CREATE INDEX chronicle_ack_note ON chronicle_inputs(workspace,note_id) WHERE state=2;
PRAGMA user_version=31;
