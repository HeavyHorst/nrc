-- Offline schema 40 -> 41. The per-document index remains the exact fallback.
CREATE TEMP TABLE ticket_rank_v41_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO ticket_rank_v41_guard SELECT application_id=0x4e524351 AND user_version=40
 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_rank_v41_guard;

ALTER TABLE ticket_search_docs ADD COLUMN index_bytes INTEGER NOT NULL DEFAULT 0;
UPDATE ticket_search_docs SET index_bytes=coalesce((SELECT length(CAST(c0 AS BLOB))+length(CAST(c1 AS BLOB))
 FROM ticket_trigrams_content WHERE id=docid),0);
CREATE INDEX ticket_search_docs_family ON ticket_search_docs(workspace,ticket_id,docid,index_bytes);
CREATE VIEW ticket_rank_documents AS
 SELECT d.workspace,d.ticket_id,d.asset_id,d.docid,c.c0 AS fields,c.c1 AS body
 FROM ticket_search_docs d CROSS JOIN ticket_trigrams_content c ON c.id=d.docid;
-- One 2^40-rowid band per workspace. Normal appends at a workspace's tail
-- must not consume a 64-point gap shared with another workspace.
CREATE TABLE ticket_rank_workspaces (
 slot INTEGER PRIMARY KEY CHECK(slot BETWEEN 1 AND 8388606), workspace BLOB NOT NULL UNIQUE
) STRICT;
CREATE TABLE ticket_search_rank (
 rank INTEGER PRIMARY KEY, workspace BLOB NOT NULL, asset_id BLOB NOT NULL, activity INTEGER NOT NULL,
 UNIQUE(workspace,asset_id)
) STRICT;
CREATE INDEX ticket_search_rank_order ON ticket_search_rank(workspace,activity,asset_id);
CREATE VIRTUAL TABLE ticket_rank_trigrams USING fts5(fields,body,tokenize='trigram case_sensitive 1',columnsize=0);
CREATE TABLE ticket_search_overflow (
 workspace BLOB NOT NULL, asset_id BLOB NOT NULL,
 PRIMARY KEY(workspace,asset_id)
) STRICT, WITHOUT ROWID;
CREATE TABLE ticket_rank_pending (
 workspace BLOB NOT NULL, asset_id BLOB NOT NULL, PRIMARY KEY(workspace,asset_id)
) STRICT, WITHOUT ROWID;

CREATE TRIGGER ticket_rank_doc_insert AFTER INSERT ON ticket_search_docs BEGIN
 INSERT INTO ticket_rank_pending VALUES(new.workspace,new.ticket_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER ticket_rank_doc_delete AFTER DELETE ON ticket_search_docs BEGIN
 INSERT INTO ticket_rank_pending VALUES(old.workspace,old.ticket_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER ticket_rank_activity_delete AFTER DELETE ON ticket_activity BEGIN
 INSERT INTO ticket_rank_pending VALUES(old.workspace,old.asset_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER ticket_rank_activity_update AFTER UPDATE OF last_activity_at ON ticket_activity
 WHEN old.last_activity_at<>new.last_activity_at BEGIN
 INSERT INTO ticket_rank_pending VALUES(new.workspace,new.asset_id) ON CONFLICT DO NOTHING;
END;

-- Drain after all canonical and per-document changes. Neighbors use the saved
-- activity keys, not live keys whose queued rank updates may not have run yet.
CREATE TRIGGER ticket_rank_refresh BEFORE DELETE ON ticket_rank_pending BEGIN
 DELETE FROM ticket_rank_trigrams WHERE rowid=(SELECT rank FROM ticket_search_rank
  WHERE workspace=old.workspace AND asset_id=old.asset_id);
 DELETE FROM ticket_search_rank WHERE workspace=old.workspace AND asset_id=old.asset_id;
 DELETE FROM ticket_search_overflow WHERE workspace=old.workspace AND asset_id=old.asset_id;

 INSERT INTO ticket_search_overflow
 SELECT old.workspace,old.asset_id FROM (
  SELECT count(*) AS docs,coalesce(sum(index_bytes),0) AS bytes
  FROM (SELECT index_bytes FROM ticket_search_docs WHERE workspace=old.workspace AND ticket_id=old.asset_id LIMIT 33)
 ) WHERE (docs>32 OR bytes>32768) AND EXISTS(SELECT 1 FROM ticket_activity
  WHERE workspace=old.workspace AND asset_id=old.asset_id);

 INSERT INTO ticket_rank_workspaces(workspace) SELECT old.workspace
 WHERE EXISTS(SELECT 1 FROM ticket_activity WHERE workspace=old.workspace AND asset_id=old.asset_id)
 ON CONFLICT(workspace) DO NOTHING;
 INSERT INTO ticket_search_rank(rank,workspace,asset_id,activity)
 SELECT chosen,old.workspace,old.asset_id,activity FROM (
  WITH k AS MATERIALIZED (SELECT p.last_activity_at AS activity,w.slot FROM ticket_activity p
   CROSS JOIN ticket_rank_workspaces w ON w.workspace=p.workspace
   WHERE p.workspace=old.workspace AND p.asset_id=old.asset_id
    AND NOT EXISTS(SELECT 1 FROM ticket_search_overflow WHERE workspace=old.workspace AND asset_id=old.asset_id)),
  bounds AS MATERIALIZED (SELECT activity,slot,
   (SELECT rank FROM ticket_search_rank WHERE workspace=old.workspace AND (activity,asset_id)>(k.activity,old.asset_id)
    ORDER BY activity,asset_id LIMIT 1) AS hi,
   (SELECT rank FROM ticket_search_rank WHERE workspace=old.workspace AND (activity,asset_id)<(k.activity,old.asset_id)
    ORDER BY activity DESC,asset_id DESC LIMIT 1) AS lo FROM k)
  SELECT activity,CASE WHEN lo IS NULL AND hi IS NULL THEN (slot<<40)+(1<<39)
   WHEN lo IS NULL AND hi-64>(slot<<40) THEN hi-64
   WHEN hi IS NULL AND lo+64<((slot+1)<<40) THEN lo+64
   WHEN hi-lo>1 THEN lo+(hi-lo)/2 END AS chosen FROM bounds
 ) WHERE chosen IS NOT NULL;

 INSERT INTO ticket_rank_trigrams(rowid,fields,body)
 SELECT rank,
  coalesce((SELECT fields FROM ticket_rank_documents WHERE workspace=old.workspace AND asset_id=old.asset_id),''),
  coalesce((SELECT group_concat(body,char(57344)) FROM ticket_rank_documents
   WHERE workspace=old.workspace AND ticket_id=old.asset_id),'')
 FROM ticket_search_rank WHERE workspace=old.workspace AND asset_id=old.asset_id;

 -- When adjacent ranks are exhausted, keep the family outside ranked FTS.
 INSERT OR IGNORE INTO ticket_search_overflow
 SELECT old.workspace,old.asset_id
 WHERE EXISTS(SELECT 1 FROM ticket_activity WHERE workspace=old.workspace AND asset_id=old.asset_id)
  AND NOT EXISTS(SELECT 1 FROM ticket_search_rank WHERE workspace=old.workspace AND asset_id=old.asset_id);
END;

-- Bulk backfill uses fixed gaps even when all persisted activity times tie.
INSERT INTO ticket_rank_workspaces(workspace) SELECT DISTINCT workspace FROM ticket_activity ORDER BY workspace;
INSERT INTO ticket_search_rank(rank,workspace,asset_id,activity)
 SELECT (w.slot<<40)+(1<<39)+64*row_number() OVER (PARTITION BY p.workspace ORDER BY p.last_activity_at,p.asset_id),p.workspace,p.asset_id,p.last_activity_at
 FROM ticket_activity p CROSS JOIN ticket_rank_workspaces w ON w.workspace=p.workspace;
INSERT INTO ticket_search_overflow
 SELECT p.workspace,p.asset_id
 FROM ticket_activity p CROSS JOIN ticket_search_docs d ON d.workspace=p.workspace AND d.ticket_id=p.asset_id
 GROUP BY p.workspace,p.asset_id HAVING count(*)>32 OR sum(d.index_bytes)>32768;
DELETE FROM ticket_search_rank WHERE (workspace,asset_id) IN (SELECT workspace,asset_id FROM ticket_search_overflow);
INSERT INTO ticket_rank_trigrams(rowid,fields,body)
 SELECT r.rank,coalesce((SELECT fields FROM ticket_rank_documents WHERE workspace=r.workspace AND asset_id=r.asset_id),''),
  coalesce((SELECT group_concat(body,char(57344)) FROM ticket_rank_documents WHERE workspace=r.workspace AND ticket_id=r.asset_id),'')
 FROM ticket_search_rank r ORDER BY r.rank;
INSERT INTO ticket_rank_trigrams(ticket_rank_trigrams) VALUES('optimize');
PRAGMA user_version=41;
