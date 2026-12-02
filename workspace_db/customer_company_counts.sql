-- Offline schema 18 -> 19. Populate the company discriminator and totals before enabling maintenance.
CREATE TEMP TABLE customer_counts_v19_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO customer_counts_v19_guard SELECT application_id=0x4e524351 AND user_version=18
 FROM pragma_application_id,pragma_user_version;
DROP TABLE customer_counts_v19_guard;

ALTER TABLE customer_metadata ADD COLUMN is_company INTEGER NOT NULL DEFAULT 0 CHECK(is_company IN (0,1));
UPDATE customer_metadata AS m SET is_company=1 WHERE EXISTS (
 SELECT 1 FROM assets a WHERE a.workspace=m.workspace AND a.id=m.asset_id AND a.asset_type=8
);
CREATE INDEX customer_company_page ON customer_metadata(workspace,asset_id,archived) WHERE is_company=1;

CREATE TABLE customer_company_counts (
 workspace BLOB PRIMARY KEY,
 active INTEGER NOT NULL CHECK(active>=0),
 archived INTEGER NOT NULL CHECK(archived>=0)
) STRICT, WITHOUT ROWID;
INSERT INTO customer_company_counts
 SELECT workspace,sum(1-archived),sum(archived) FROM customer_metadata WHERE is_company=1 GROUP BY workspace;

-- The projection replaces rows by delete/insert; asset deletion cascades here too.
CREATE TRIGGER customer_company_count_insert AFTER INSERT ON customer_metadata WHEN NEW.is_company=1 BEGIN
 INSERT INTO customer_company_counts VALUES(NEW.workspace,1-NEW.archived,NEW.archived)
 ON CONFLICT(workspace) DO UPDATE SET active=active+excluded.active, archived=archived+excluded.archived;
END;
CREATE TRIGGER customer_company_count_delete AFTER DELETE ON customer_metadata WHEN OLD.is_company=1 BEGIN
 UPDATE customer_company_counts SET active=active-(1-OLD.archived), archived=archived-OLD.archived WHERE workspace=OLD.workspace;
 DELETE FROM customer_company_counts WHERE workspace=OLD.workspace AND active=0 AND archived=0;
END;
PRAGMA user_version=19;
