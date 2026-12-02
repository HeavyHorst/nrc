-- Offline schema 17 -> 18. Seed a work queue, not the rank intervals.
CREATE TEMP TABLE monitor_rank_v18_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO monitor_rank_v18_guard SELECT application_id=0x4e524351 AND user_version=17
 FROM pragma_application_id,pragma_user_version;
DROP TABLE monitor_rank_v18_guard;

CREATE TABLE monitor_rank_intervals (
 workspace BLOB NOT NULL, rank INTEGER NOT NULL CHECK(rank BETWEEN 0 AND 7),
 id BLOB NOT NULL, since INTEGER NOT NULL, until INTEGER CHECK(until>since),
 PRIMARY KEY(workspace,rank,id,since),
 FOREIGN KEY(workspace,id) REFERENCES assets(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
CREATE INDEX monitor_rank_owner ON monitor_rank_intervals(workspace,id);
CREATE INDEX monitor_rank_start ON monitor_rank_intervals(workspace,rank,since);

CREATE TABLE monitor_rank_backfill (
 workspace BLOB NOT NULL, id BLOB NOT NULL, PRIMARY KEY(workspace,id),
 FOREIGN KEY(workspace,id) REFERENCES assets(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
INSERT INTO monitor_rank_backfill SELECT workspace,id FROM assets WHERE asset_type=15;
PRAGMA user_version=18;
