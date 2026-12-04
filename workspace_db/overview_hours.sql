-- Offline schema 29 -> 30. Run inside the shard migration transaction.
CREATE TEMP TABLE overview_v30_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO overview_v30_guard SELECT application_id=0x4e524351 AND user_version=29
 FROM pragma_application_id,pragma_user_version;
DROP TABLE overview_v30_guard;

CREATE TABLE overview_counts (
 workspace BLOB, kind INTEGER, bucket INTEGER, n INTEGER NOT NULL CHECK(n>=0),
 PRIMARY KEY(workspace,kind,bucket)
) STRICT, WITHOUT ROWID;
CREATE INDEX overview_oldest ON slice_summaries(workspace,oldest) WHERE oldest>0;

-- Fixed buckets 0..4 measure size, 5..7 measure blockers. Age uses UTC
-- hours since the epoch, or -1 for slices without a positive timestamp.
CREATE VIEW overview_slice_buckets AS
 SELECT workspace,slice_id,
 CASE WHEN work=0 THEN 0 WHEN work<=5 THEN 1 WHEN work<=15 THEN 2 WHEN work<=30 THEN 3 ELSE 4 END AS size,
 CASE WHEN blocked=0 THEN 5 WHEN blocked<=2 THEN 6 ELSE 7 END AS blockers,
 CASE WHEN oldest>0 THEN oldest/3600000000000 ELSE -1 END AS hour
 FROM slice_summaries;

CREATE VIEW overview_backfill AS WITH open AS MATERIALIZED (
 SELECT b.* FROM slice_metadata m JOIN overview_slice_buckets b ON b.workspace=m.workspace AND b.slice_id=m.asset_id
 WHERE m.closed=0
)
 SELECT workspace,0,size,count(*) FROM open GROUP BY workspace,size
 UNION ALL SELECT workspace,0,blockers,count(*) FROM open GROUP BY workspace,blockers
 UNION ALL SELECT workspace,1,hour,count(*) FROM open GROUP BY workspace,hour;
INSERT INTO overview_counts SELECT * FROM overview_backfill;

CREATE VIEW overview_delta(workspace,kind,bucket,delta) AS SELECT NULL,NULL,NULL,NULL WHERE false;
CREATE TRIGGER overview_apply_delta INSTEAD OF INSERT ON overview_delta BEGIN
 INSERT INTO overview_counts VALUES(NEW.workspace,NEW.kind,NEW.bucket,max(NEW.delta,0))
 ON CONFLICT(workspace,kind,bucket) DO UPDATE SET n=n+NEW.delta;
 DELETE FROM overview_counts WHERE workspace=NEW.workspace AND kind=NEW.kind AND bucket=NEW.bucket AND n=0;
END;

-- Both sides of the join can appear or disappear first. Count only when
-- metadata and summary exist together and the slice is open.
CREATE VIEW overview_open_buckets AS
 SELECT b.* FROM overview_slice_buckets b JOIN slice_metadata m
 ON m.workspace=b.workspace AND m.asset_id=b.slice_id WHERE m.closed=0;

CREATE TRIGGER overview_metadata_insert AFTER INSERT ON slice_metadata WHEN NEW.closed=0 BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
 INSERT INTO overview_delta SELECT workspace,0,blockers,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
 INSERT INTO overview_delta SELECT workspace,1,hour,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
END;
CREATE TRIGGER overview_metadata_delete BEFORE DELETE ON slice_metadata WHEN OLD.closed=0 BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
 INSERT INTO overview_delta SELECT workspace,0,blockers,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
 INSERT INTO overview_delta SELECT workspace,1,hour,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
END;
CREATE TRIGGER overview_metadata_close BEFORE UPDATE OF closed ON slice_metadata WHEN OLD.closed=0 AND NEW.closed=1 BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
 INSERT INTO overview_delta SELECT workspace,0,blockers,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
 INSERT INTO overview_delta SELECT workspace,1,hour,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.asset_id;
END;
CREATE TRIGGER overview_metadata_reopen AFTER UPDATE OF closed ON slice_metadata WHEN OLD.closed=1 AND NEW.closed=0 BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
 INSERT INTO overview_delta SELECT workspace,0,blockers,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
 INSERT INTO overview_delta SELECT workspace,1,hour,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.asset_id;
END;

CREATE TRIGGER overview_summary_insert AFTER INSERT ON slice_summaries BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id;
 INSERT INTO overview_delta SELECT workspace,0,blockers,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id;
 INSERT INTO overview_delta SELECT workspace,1,hour,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id;
END;
CREATE TRIGGER overview_summary_delete BEFORE DELETE ON slice_summaries BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id;
 INSERT INTO overview_delta SELECT workspace,0,blockers,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id;
 INSERT INTO overview_delta SELECT workspace,1,hour,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id;
END;
CREATE TRIGGER overview_summary_before BEFORE UPDATE OF work,blocked,oldest ON slice_summaries
 WHEN OLD.work!=NEW.work OR OLD.blocked!=NEW.blocked OR OLD.oldest!=NEW.oldest BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id AND OLD.work!=NEW.work;
 INSERT INTO overview_delta SELECT workspace,0,blockers,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id AND OLD.blocked!=NEW.blocked;
 INSERT INTO overview_delta SELECT workspace,1,hour,-1 FROM overview_open_buckets WHERE workspace=OLD.workspace AND slice_id=OLD.slice_id
 AND (OLD.oldest>0,OLD.oldest/3600000000000)!=(NEW.oldest>0,NEW.oldest/3600000000000);
END;
CREATE TRIGGER overview_summary_after AFTER UPDATE OF work,blocked,oldest ON slice_summaries
 WHEN OLD.work!=NEW.work OR OLD.blocked!=NEW.blocked OR OLD.oldest!=NEW.oldest BEGIN
 INSERT INTO overview_delta SELECT workspace,0,size,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id AND OLD.work!=NEW.work;
 INSERT INTO overview_delta SELECT workspace,0,blockers,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id AND OLD.blocked!=NEW.blocked;
 INSERT INTO overview_delta SELECT workspace,1,hour,1 FROM overview_open_buckets WHERE workspace=NEW.workspace AND slice_id=NEW.slice_id
 AND (OLD.oldest>0,OLD.oldest/3600000000000)!=(NEW.oldest>0,NEW.oldest/3600000000000);
END;

PRAGMA user_version=30;
