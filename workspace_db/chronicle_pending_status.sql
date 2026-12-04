-- Offline schema 31 -> 32. Cover the Chronicle status counters for open inputs.
CREATE TEMP TABLE nrc_chronicle_pending_v32_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO nrc_chronicle_pending_v32_guard SELECT application_id=0x4e524351 AND user_version=31
 FROM pragma_application_id,pragma_user_version;
DROP TABLE nrc_chronicle_pending_v32_guard;

CREATE INDEX chronicle_pending_status ON chronicle_inputs(workspace,note_id,expires_at,epoch,attempts,retry_at) WHERE state=0;
PRAGMA user_version=32;
