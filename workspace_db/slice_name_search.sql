-- Offline schema 39 -> 40. Requires NRC's Unicode nrc_lower function.
CREATE TEMP TABLE slice_name_v40_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO slice_name_v40_guard SELECT application_id=0x4e524351 AND user_version=39
 FROM pragma_application_id,pragma_user_version;
DROP TABLE slice_name_v40_guard;

-- Never recycle a document ID after deletion: readers can still hold its cursor.
CREATE TABLE slice_name_docs (
 docid INTEGER PRIMARY KEY AUTOINCREMENT, workspace BLOB NOT NULL, asset_id BLOB NOT NULL,
 owner BLOB NOT NULL, group_id BLOB NOT NULL, closed INTEGER NOT NULL, name_lower BLOB NOT NULL,
 UNIQUE(workspace,asset_id)
) STRICT;
INSERT INTO slice_name_docs(workspace,asset_id,owner,group_id,closed,name_lower)
 SELECT workspace,asset_id,owner,group_id,closed,nrc_lower(name) FROM slice_metadata ORDER BY workspace,asset_id;
CREATE INDEX slice_docs_workspace ON slice_name_docs(workspace,docid DESC,name_lower,closed,asset_id);
CREATE INDEX slice_docs_owner ON slice_name_docs(workspace,owner,docid DESC,name_lower,closed,group_id,asset_id);
CREATE INDEX slice_docs_group ON slice_name_docs(workspace,group_id,docid DESC,name_lower,closed,owner,asset_id);
CREATE VIRTUAL TABLE slice_name_trigrams USING fts5(name,tokenize='trigram case_sensitive 1',content='',columnsize=0);
INSERT INTO slice_name_trigrams(rowid,name) SELECT docid,CAST(name_lower AS TEXT) FROM slice_name_docs;

CREATE TRIGGER slice_name_insert AFTER INSERT ON slice_metadata BEGIN
 INSERT INTO slice_name_docs(workspace,asset_id,owner,group_id,closed,name_lower)
 VALUES(NEW.workspace,NEW.asset_id,NEW.owner,NEW.group_id,NEW.closed,nrc_lower(NEW.name));
 INSERT INTO slice_name_trigrams(rowid,name) SELECT docid,CAST(name_lower AS TEXT)
  FROM slice_name_docs WHERE docid=last_insert_rowid();
END;
CREATE TRIGGER slice_name_delete AFTER DELETE ON slice_metadata BEGIN
 INSERT INTO slice_name_trigrams(slice_name_trigrams,rowid,name) SELECT 'delete',docid,CAST(name_lower AS TEXT)
  FROM slice_name_docs WHERE workspace=OLD.workspace AND asset_id=OLD.asset_id;
 DELETE FROM slice_name_docs WHERE workspace=OLD.workspace AND asset_id=OLD.asset_id;
END;
CREATE TRIGGER slice_name_rename AFTER UPDATE OF name ON slice_metadata WHEN NEW.name IS NOT OLD.name BEGIN
 INSERT INTO slice_name_trigrams(slice_name_trigrams,rowid,name) SELECT 'delete',docid,CAST(name_lower AS TEXT)
  FROM slice_name_docs WHERE workspace=OLD.workspace AND asset_id=OLD.asset_id;
 UPDATE slice_name_docs SET name_lower=nrc_lower(NEW.name) WHERE workspace=NEW.workspace AND asset_id=NEW.asset_id;
 INSERT INTO slice_name_trigrams(rowid,name) SELECT docid,CAST(name_lower AS TEXT)
  FROM slice_name_docs WHERE workspace=NEW.workspace AND asset_id=NEW.asset_id;
END;
CREATE TRIGGER slice_name_scope AFTER UPDATE OF owner,group_id,closed ON slice_metadata
 WHEN NEW.owner IS NOT OLD.owner OR NEW.group_id IS NOT OLD.group_id OR NEW.closed IS NOT OLD.closed BEGIN
 UPDATE slice_name_docs SET owner=NEW.owner,group_id=NEW.group_id,closed=NEW.closed
 WHERE workspace=NEW.workspace AND asset_id=NEW.asset_id;
END;
PRAGMA user_version=40;
