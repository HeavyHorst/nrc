package main

import (
	"bytes"
	"context"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
)

type projectQuotaSource struct {
	source
	fileCount int
	attached  bool
}

type projectPageSource struct {
	source
	calls int
}

func (f *projectPageSource) customerProject(_ context.Context, q p.CustomerProjectRequest) (*p.CustomerProjectResponse, error) {
	f.calls++
	switch q.Op {
	case "tasks", "task_get":
		return &p.CustomerProjectResponse{Status: "ok", Groups: []p.CustomerProjectGroup{{ID: "51", Title: "Späte Gruppe", ActiveCount: 1}}, People: []p.CustomerProjectPerson{{Key: "nrc:61", Name: "Zoe"}}, Tasks: []p.CustomerProjectTask{{ID: "123", Title: "Abstimmen", GroupID: "51", Assignee: "nrc:61", Status: 1}}}, nil
	case "files", "comments", "links", "groups", "assignees":
		return &p.CustomerProjectResponse{Status: "ok"}, nil
	}
	return &p.CustomerProjectResponse{Status: "invalid"}, nil
}

func TestProjectViewsNeedNoDirectoryPages(t *testing.T) {
	for path, budget := range map[string]int{"/projekte/1": 1, "/projekte/1?ansicht=board": 1, "/projekte/1?filter=meine": 1, "/projekte/1?aufgabe=123": 4} {
		f := &projectPageSource{}
		s := portal{source: f, accounts: dbAccounts{key: "test"}}
		w := httptest.NewRecorder()
		s.projects(w, httptest.NewRequest("GET", path, nil), account{PortalID: "3", PortalRevision: "1"})
		if w.Code != 200 || f.calls > budget || !strings.Contains(w.Body.String(), "Späte Gruppe") || !strings.Contains(w.Body.String(), "Zoe") {
			t.Errorf("%s: status %d, %d backend calls, missing page labels or budget exceeded", path, w.Code, f.calls)
		}
	}
}

func TestProjectEditPreservesInvalidDraft(t *testing.T) {
	// 4096 characters pass maxlength, but their URL-encoded form exceeds 32 KiB.
	description := strings.Repeat("界", 4096)
	fields := url.Values{"task_id": {"123"}, "if_revision": {"7"}, "status": {"1"}, "title": {"Entwurf"}, "description": {description}, "tags": {strings.Repeat("a,", 12) + "b"}}
	r := httptest.NewRequest("POST", "/projekte/1", strings.NewReader(fields.Encode()))
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	w := httptest.NewRecorder()
	s := portal{source: &projectPageSource{}, accounts: dbAccounts{key: "test"}}
	s.projects(w, r, account{PortalID: "3", PortalRevision: "1"})
	if w.Code != http.StatusUnprocessableEntity {
		t.Fatalf("invalid draft: status %d", w.Code)
	}
	for _, want := range []string{description, "4096 Byte", "12 Tags", `name="task_id" value="123"`, `name="if_revision" value="7"`, "Speichern"} {
		if !strings.Contains(w.Body.String(), want) {
			t.Fatal("edit lost a field, revision or validation message")
		}
	}
}

func (f *projectQuotaSource) customerProject(_ context.Context, q p.CustomerProjectRequest) (*p.CustomerProjectResponse, error) {
	if q.Op == "files" {
		return &p.CustomerProjectResponse{Status: "ok", Files: make([]p.CustomerProjectFile, f.fileCount)}, nil
	}
	f.attached = q.Op == "attach" && q.FileID != ""
	return &p.CustomerProjectResponse{Status: "file_limit_or_duplicate"}, nil
}

func TestProjectAttachmentQuotaConflict(t *testing.T) {
	for _, tc := range []struct {
		name  string
		count int
	}{{"last slot taken during upload", 9}, {"already full", 10}} {
		t.Run(tc.name, func(t *testing.T) {
			source := &projectQuotaSource{fileCount: tc.count}
			s := &portal{source: source, accounts: dbAccounts{key: "test"}, files: testFiles(t)}
			var body bytes.Buffer
			form := multipart.NewWriter(&body)
			if _, err := form.CreateFormFile("file", "test.txt"); err != nil {
				t.Fatal(err)
			}
			if err := form.Close(); err != nil {
				t.Fatal(err)
			}
			r := httptest.NewRequest("POST", "/projekte/1?aufgabe=2&datei=neu", &body)
			r.Header.Set("Content-Type", form.FormDataContentType())
			w := httptest.NewRecorder()
			s.projects(w, r, account{PortalID: "3", PortalRevision: "1"})
			if w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), "zehn Anhänge") || source.attached != (tc.count < 10) {
				t.Fatalf("status=%d message=%q attach attempted=%t", w.Code, w.Body.String(), source.attached)
			}
		})
	}
}
