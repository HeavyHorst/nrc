-- Offline schema 43 -> 44. Existing writes have no client operation ID.
CREATE TEMP TABLE operation_receipts_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO operation_receipts_guard SELECT application_id=0x4e524351 AND user_version=43
 FROM pragma_application_id,pragma_user_version;
DROP TABLE operation_receipts_guard;

-- A retry must find its original result even after the entity is deleted.
CREATE TABLE operation_receipts (
 workspace BLOB NOT NULL,
 principal BLOB NOT NULL,
 operation_id BLOB NOT NULL CHECK(length(operation_id)=16),
 fingerprint BLOB NOT NULL CHECK(length(fingerprint)=32),
 opcode INTEGER NOT NULL,
 result BLOB NOT NULL CHECK(length(result) BETWEEN 8 AND 2572),
 PRIMARY KEY(workspace,principal,operation_id)
) STRICT, WITHOUT ROWID;
PRAGMA user_version=44;
