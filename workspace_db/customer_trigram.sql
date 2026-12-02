-- Offline schema 19 -> 20. Index the existing customer projection in place.
CREATE TEMP TABLE customer_trigram_v20_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO customer_trigram_v20_guard SELECT application_id=0x4e524351 AND user_version=19
 FROM pragma_application_id,pragma_user_version;
DROP TABLE customer_trigram_v20_guard;

-- FTS rowids are signed integers; canonical workspace/asset IDs remain BLOBs.
CREATE TABLE customer_search_docs (
 docid INTEGER PRIMARY KEY, workspace BLOB NOT NULL, asset_id BLOB NOT NULL,
 UNIQUE(workspace,asset_id)
) STRICT;
CREATE VIRTUAL TABLE customer_trigrams USING fts5(search_text,tokenize='trigram case_sensitive 1',content='',columnsize=0);
INSERT INTO customer_search_docs(workspace,asset_id) SELECT workspace,asset_id FROM customer_metadata;
INSERT INTO customer_trigrams(rowid,search_text)
 SELECT d.docid,CAST(m.search_text AS TEXT) FROM customer_search_docs d JOIN customer_metadata m USING(workspace,asset_id);

-- Customer projection writes replace rows by delete/insert. Use the old text
-- to remove its postings without storing a second copy in FTS5.
CREATE TRIGGER customer_trigram_insert AFTER INSERT ON customer_metadata BEGIN
 INSERT INTO customer_search_docs(workspace,asset_id) VALUES(NEW.workspace,NEW.asset_id);
 INSERT INTO customer_trigrams(rowid,search_text) VALUES(last_insert_rowid(),CAST(NEW.search_text AS TEXT));
END;
CREATE TRIGGER customer_trigram_delete AFTER DELETE ON customer_metadata BEGIN
 INSERT INTO customer_trigrams(customer_trigrams,rowid,search_text)
 SELECT 'delete',docid,CAST(OLD.search_text AS TEXT) FROM customer_search_docs
 WHERE workspace=OLD.workspace AND asset_id=OLD.asset_id;
 DELETE FROM customer_search_docs WHERE workspace=OLD.workspace AND asset_id=OLD.asset_id;
END;
PRAGMA user_version=20;
