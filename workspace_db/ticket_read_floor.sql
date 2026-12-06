-- Offline schema 37 -> 38. Keep the last reopening boundary, not personal markers.
CREATE TEMP TABLE ticket_read_floor_v38_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO ticket_read_floor_v38_guard SELECT application_id=0x4e524351 AND user_version=37
 FROM pragma_application_id,pragma_user_version;
DROP TABLE ticket_read_floor_v38_guard;

CREATE TABLE ticket_read_floor (
 workspace BLOB NOT NULL,
 asset_id BLOB NOT NULL,
 through BLOB NOT NULL CHECK(length(through)=8),
 PRIMARY KEY(workspace,asset_id),
 FOREIGN KEY(workspace,asset_id) REFERENCES assets(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
PRAGMA user_version=38;
