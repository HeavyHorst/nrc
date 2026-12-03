-- Offline schema 22 -> 23. Seek a run's answers in asset-ID order.
CREATE TEMP TABLE review_answers_run_order_v23_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO review_answers_run_order_v23_guard SELECT application_id=0x4e524351 AND user_version=22
 FROM pragma_application_id,pragma_user_version;
DROP TABLE review_answers_run_order_v23_guard;

CREATE INDEX review_answers_run_order ON review_answers(workspace,run_id,asset_id);
PRAGMA user_version=23;
