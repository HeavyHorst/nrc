-- Offline schema 41 -> 42. Project records are private; generic asset and graph
-- reads must not offer a second route around project membership.
CREATE TEMP TABLE customer_projects_v42_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO customer_projects_v42_guard SELECT application_id=0x4e524351 AND user_version=41
 FROM pragma_application_id,pragma_user_version;
DROP TABLE customer_projects_v42_guard;

CREATE TABLE customer_projects (
 workspace BLOB NOT NULL,
 id BLOB NOT NULL CHECK(length(id)=8),
 company_id BLOB NOT NULL CHECK(length(company_id)=8),
 title TEXT NOT NULL CHECK(length(CAST(title AS BLOB)) BETWEEN 1 AND 256),
 PRIMARY KEY(workspace,id),
 FOREIGN KEY(workspace,company_id) REFERENCES assets(workspace,id) ON DELETE RESTRICT
) STRICT, WITHOUT ROWID;
CREATE INDEX customer_projects_company ON customer_projects(workspace,company_id);

CREATE TABLE customer_project_members (
 workspace BLOB NOT NULL,
 project_id BLOB NOT NULL,
 account_id BLOB NOT NULL,
 PRIMARY KEY(workspace,project_id,account_id),
 FOREIGN KEY(workspace,project_id) REFERENCES customer_projects(workspace,id) ON DELETE CASCADE,
 FOREIGN KEY(workspace,account_id) REFERENCES portal_accounts(workspace,id)
) STRICT, WITHOUT ROWID;
CREATE INDEX customer_project_members_account ON customer_project_members(workspace,account_id,project_id);
CREATE INDEX customer_project_member_key ON customer_project_members(workspace,project_id,'portal:'||lower(hex(account_id)));

CREATE TABLE customer_project_people (
 id INTEGER PRIMARY KEY, workspace BLOB NOT NULL, subject BLOB NOT NULL, name BLOB NOT NULL,
 UNIQUE(workspace,subject), UNIQUE(workspace,id)
) STRICT;
CREATE TABLE customer_project_staff (
 workspace BLOB NOT NULL, project_id BLOB NOT NULL, person INTEGER NOT NULL,
 PRIMARY KEY(workspace,project_id,person),
 FOREIGN KEY(workspace,project_id) REFERENCES customer_projects(workspace,id) ON DELETE CASCADE,
 FOREIGN KEY(workspace,person) REFERENCES customer_project_people(workspace,id)
) STRICT, WITHOUT ROWID;
CREATE VIEW customer_project_choices AS
 SELECT m.workspace,m.project_id,'portal:'||lower(hex(a.id)) AS key,a.name FROM customer_project_members m
 JOIN customer_projects p ON (p.workspace,p.id)=(m.workspace,m.project_id)
 JOIN portal_accounts a ON (a.workspace,a.id,a.company_id)=(m.workspace,m.account_id,p.company_id) AND a.disabled=0
 UNION ALL SELECT s.workspace,s.project_id,'nrc:'||p.id,p.name FROM customer_project_staff s
 JOIN customer_project_people p ON (p.workspace,p.id)=(s.workspace,s.person);

CREATE TABLE customer_project_tasks (
 workspace BLOB NOT NULL,
 project_id BLOB NOT NULL,
 id BLOB NOT NULL CHECK(length(id)=8),
 revision INTEGER NOT NULL CHECK(revision>0),
 title TEXT NOT NULL CHECK(length(CAST(title AS BLOB)) BETWEEN 1 AND 256),
 description TEXT NOT NULL CHECK(length(CAST(description AS BLOB))<=4096),
 status INTEGER NOT NULL CHECK(status BETWEEN 0 AND 2),
 urgent INTEGER NOT NULL CHECK(urgent IN (0,1)),
 tags TEXT NOT NULL CHECK(json_valid(tags) AND json_type(tags)='array'),
 assignee TEXT NOT NULL, due_date TEXT NOT NULL,
 PRIMARY KEY(workspace,project_id,id),
 FOREIGN KEY(workspace,project_id) REFERENCES customer_projects(workspace,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
CREATE INDEX customer_project_urgent ON customer_project_tasks(workspace,project_id,id) WHERE urgent=1;
CREATE INDEX customer_project_assigned ON customer_project_tasks(workspace,assignee,project_id,id);
CREATE INDEX customer_project_deadlines ON customer_project_tasks(workspace,due_date,project_id,id) WHERE status<2 AND due_date!='';
CREATE TRIGGER customer_project_staff_removed AFTER DELETE ON customer_project_staff BEGIN
 UPDATE customer_project_tasks SET assignee='',revision=revision+1 WHERE workspace=OLD.workspace AND project_id=OLD.project_id AND assignee='nrc:'||OLD.person;
END;
CREATE TRIGGER customer_project_member_removed AFTER DELETE ON customer_project_members BEGIN
 UPDATE customer_project_tasks SET assignee='',revision=revision+1 WHERE workspace=OLD.workspace AND project_id=OLD.project_id AND assignee='portal:'||lower(hex(OLD.account_id));
END;
CREATE TRIGGER customer_project_account_changed AFTER UPDATE OF disabled,company_id ON portal_accounts
 WHEN NEW.disabled!=0 OR NEW.company_id!=OLD.company_id BEGIN
 UPDATE customer_project_tasks SET assignee='',revision=revision+1 WHERE workspace=OLD.workspace AND assignee='portal:'||lower(hex(OLD.id));
END;

CREATE TABLE customer_project_comments (
 workspace BLOB NOT NULL, project_id BLOB NOT NULL, task_id BLOB NOT NULL,
 id BLOB NOT NULL CHECK(length(id)=8), author TEXT NOT NULL, body TEXT NOT NULL, staff_subject BLOB NOT NULL DEFAULT x'',
 previous_other BLOB CHECK(previous_other IS NULL OR length(previous_other)=8),
 PRIMARY KEY(workspace,project_id,task_id,id),
 FOREIGN KEY(workspace,project_id,task_id) REFERENCES customer_project_tasks(workspace,project_id,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;

CREATE TABLE customer_project_links (
 workspace BLOB NOT NULL, project_id BLOB NOT NULL, task_id BLOB NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('ticket','review')), target_id BLOB NOT NULL CHECK(length(target_id)=8),
 PRIMARY KEY(workspace,project_id,task_id,kind,target_id),
 FOREIGN KEY(workspace,project_id,task_id) REFERENCES customer_project_tasks(workspace,project_id,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
CREATE INDEX customer_project_ticket_target ON customer_project_links(workspace,target_id) WHERE kind='ticket';

CREATE TABLE customer_project_files (
 workspace BLOB NOT NULL, project_id BLOB NOT NULL, task_id BLOB NOT NULL,
 file_id BLOB NOT NULL, filename BLOB NOT NULL, size INTEGER NOT NULL CHECK(size BETWEEN 0 AND 104857600),
 PRIMARY KEY(workspace,project_id,task_id,file_id),
 FOREIGN KEY(workspace,project_id,task_id) REFERENCES customer_project_tasks(workspace,project_id,id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;

PRAGMA user_version=42;
