package e2e

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

func TestCustomerProjectTaskRevision(t *testing.T) {
	server := startServerInWorkDirWithEnv(t, t.TempDir(), map[string]string{"NRC_THREAD_COUNT": "1"})
	defer server.stop(t)
	staff := workspaceDataClient(t, "customer-project-test", "project-staff", 1)
	company := createAssetAndRead(t, staff, 0, p.AssetTypeCustomerCompany, 0, 0, `{"version":1,"name":"Pilot"}`)
	call := func(q p.CustomerProjectRequest, want string) *p.CustomerProjectResponse {
		t.Helper()
		mustSetReadDeadline(t, staff, 15*time.Second)
		wire, err := p.EncodeCustomerProjectRequest(q, 751)
		if err != nil {
			t.Fatal(err)
		}
		if err := sendProtocolMessage(staff, p.C_CustomerProject, wire[2:]); err != nil {
			t.Fatal(err)
		}
		r, err := p.DecodeCustomerProjectResponse(mustReadUntilOpcode(t, staff, p.S_CustomerProject, 24))
		if err != nil {
			t.Fatal(err)
		}
		if r.Status != want || r.CorrelationID != 751 {
			t.Fatalf("%s: %+v, want %s", q.Op, r, want)
		}
		return r
	}
	id := call(p.CustomerProjectRequest{Op: "create", CompanyID: strconv.FormatUint(company.AssetID, 10), Title: "Pilot"}, "ok").ID
	task := call(p.CustomerProjectRequest{Op: "task_create", ProjectID: id, Title: "Import", Urgent: true}, "ok").ID
	q := p.CustomerProjectRequest{Op: "task_update", ProjectID: id, TaskID: task, IfRevision: "1", Title: "Import approved", Status: 2}
	call(q, "ok")
	call(q, "conflict")
	rows := call(p.CustomerProjectRequest{Op: "tasks", ProjectID: id}, "ok").Tasks
	if len(rows) != 1 || rows[0].Revision != "2" || rows[0].Status != 2 || rows[0].Urgent || rows[0].Title != "Import approved" {
		t.Fatalf("unexpected task register: %+v", rows)
	}
	const workspace = "customer-project-test"
	target, err := url.Parse(strings.Replace(wsURLForWorkspace(workspace), "ws://", "http://", 1))
	if err != nil {
		t.Fatal(err)
	}
	target.Path = ""
	proxy := httputil.NewSingleHostReverseProxy(target)
	header := chronicleJWTHeader(t, "project-staff", workspace, "user", "")
	static := http.FileServer(http.Dir(filepath.Join(repoRootFromThisFile(t), "client")))
	frontend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			static.ServeHTTP(w, r)
			return
		}
		r.Header.Set("X-NRC-Auth", header["X-NRC-Auth"][0])
		proxy.ServeHTTP(w, r)
	}))
	defer frontend.Close()
	dir := t.TempDir()
	cli := filepath.Join(dir, "nrc")
	build := exec.Command("go", "build", "-o", cli, "./cmd/nrc")
	build.Dir = filepath.Join(repoRootFromThisFile(t), "cli")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build CLI: %v: %s", err, out)
	}
	cfgDir := filepath.Join(dir, ".config", "nrc")
	if err = os.MkdirAll(cfgDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(cfgDir, "config.yaml"), []byte("server: "+strings.Replace(frontend.URL, "http://", "ws://", 1)+"/\nworkspace_id: "+workspace+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cliTask := func(args ...string) p.CustomerProjectResponse {
		t.Helper()
		cmd := exec.Command(cli, append([]string{"project", "task"}, args...)...)
		cmd.Env = append(os.Environ(), "HOME="+dir)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("CLI %v: %v: %s", args, err, out)
		}
		var r p.CustomerProjectResponse
		if err = json.Unmarshal(out, &r); err != nil {
			t.Fatalf("CLI JSON: %s", out)
		}
		return r
	}
	people := call(p.CustomerProjectRequest{Op: "directory", ProjectID: id}, "ok").People
	if len(people) != 1 {
		t.Fatalf("staff directory: %+v", people)
	}
	person := people[0].Key
	assign := p.CustomerProjectRequest{Op: "task_update", ProjectID: id, TaskID: task, IfRevision: "2", Title: "Import approved", Assignee: person}
	call(assign, "invalid")
	call(p.CustomerProjectRequest{Op: "staff_add", ProjectID: id, Assignee: person}, "ok")
	cliTask("update", id, task, "--tags", "Import,Freigabe", "--urgent", "--due-date", "2028-02-29", "--assignee", person)
	cliTask("update", id, task, "--description", "Bereit")
	cliTask("comment", id, task, "Die Testdaten sind importiert.")
	comments := cliTask("comments", id, task).Comments
	if len(comments) != 1 || comments[0].Body != "Die Testdaten sind importiert." {
		t.Fatalf("CLI comments: %+v", comments)
	}
	filtered := cliTask("list", id, "--urgent-only").Tasks
	if len(filtered) != 1 || filtered[0].DueDate != "2028-02-29" || filtered[0].Assignee != person || filtered[0].Description != "Bereit" || strings.Join(filtered[0].Tags, ",") != "Import,Freigabe" || filtered[0].Title != "Import approved" || filtered[0].Status != 2 || !filtered[0].Urgent {
		t.Fatalf("CLI partial update lost task fields: %+v", filtered)
	}
	groupID := call(p.CustomerProjectRequest{Op: "group_create", ProjectID: id, Title: "Migration"}, "ok").ID
	other := call(p.CustomerProjectRequest{Op: "task_create", ProjectID: id, GroupID: groupID, Title: "Validate mapping"}, "ok").ID
	ticket := createAssetAndRead(t, staff, 0, p.AssetTypeTicket, 0, 0, `{"version":1,"title":"Mapping question","requester":"person@example.test","requester_name":"Person","company_id":"","contact_id":"","assignee":"Lena","status":"open","channel":"email"}`)
	targetID := strconv.FormatUint(ticket.AssetID, 10)
	for _, src := range []string{task, other} {
		call(p.CustomerProjectRequest{Op: "link", ProjectID: id, TaskID: src, Kind: "ticket", TargetID: targetID}, "ok")
	}
	projectLink := p.CustomerProjectRequest{Op: "project_link", ProjectID: id, Kind: "ticket", TargetID: targetID}
	call(projectLink, "ok")
	checkSources := func(direct bool) {
		t.Helper()
		links := call(p.CustomerProjectRequest{Op: "project_links", ProjectID: id, Kind: "ticket"}, "ok").Links
		if len(links) != 1 || links[0].ID != targetID || links[0].Direct != direct || links[0].TaskCount != 2 || links[0].Title != "Mapping question" || links[0].Assignee != "Lena" {
			t.Fatalf("shared ticket sources (direct=%t): %+v", direct, links)
		}
	}
	checkSources(true)
	projectLink.Op = "project_unlink"
	call(projectLink, "ok")
	checkSources(false)
	form := p.ReviewForm{Version: 1, Title: "Migration acceptance", Build: "42", Points: []p.ReviewPoint{{ID: "1", Question: "Import correct?"}}}
	created := reviewCall(t, staff, p.ReviewRequest{Op: "create", Form: form}, "ok")
	reviewCall(t, staff, p.ReviewRequest{Op: "release", FormID: created.FormID, IfRevision: created.Revision}, "ok")
	run := reviewCall(t, staff, p.ReviewRequest{Op: "run_create", FormID: created.FormID, Label: "Pilot acceptance", Kind: "customer"}, "ok").Run.ID
	call(p.CustomerProjectRequest{Op: "project_link", ProjectID: id, Kind: "review", TargetID: run}, "ok")
	reviews := call(p.CustomerProjectRequest{Op: "project_links", ProjectID: id, Kind: "review"}, "ok").Links
	if len(reviews) != 1 || reviews[0].ID != run || !reviews[0].Direct || reviews[0].TaskCount != 0 {
		t.Fatalf("direct review without task: %+v", reviews)
	}
	projectBrowser(t, frontend.URL, workspace, "")
	call(p.CustomerProjectRequest{Op: "unlink", ProjectID: id, TaskID: task, Kind: "ticket", TargetID: targetID}, "ok")
	call(p.CustomerProjectRequest{Op: "calendar", StartDay: "2028-02-30", EndDay: "2028-04-01"}, "invalid")
	call(p.CustomerProjectRequest{Op: "attention", Cursor: "x/1/1"}, "invalid")
	call(p.CustomerProjectRequest{Op: "staff_remove", ProjectID: id, Assignee: person}, "ok")
	cliTask("update", id, task, "--title", "Reassigned later")
	cleared := call(p.CustomerProjectRequest{Op: "task_get", ProjectID: id, TaskID: task}, "ok").Tasks[0]
	if cleared.Assignee != "" || cleared.Title != "Reassigned later" {
		t.Fatalf("withdrawn assignee: %+v", cleared)
	}
	mustSetReadDeadline(t, staff, 15*time.Second)
	// An explicit project prevents deletion of its owning company.
	if err := sendProtocolMessage(staff, p.C_DeleteAsset, p.EncodeDeleteAssetWithCorrelation(0, company.AssetID, 541)); err != nil {
		t.Fatal(err)
	}
	denied, err := p.DecodeErrorResponse(mustReadUntilOpcode(t, staff, p.S_ErrorResponse, 32))
	if err != nil || denied.CorrelationID != 541 || !strings.Contains(denied.ErrorMessage, "customer projects") {
		t.Fatalf("company deletion: %+v %v", denied, err)
	}
	// A deleted target must free one slot even when the task is at its link limit.
	var first uint64
	for i := 0; i <= 32; i++ {
		ticket := createAssetAndRead(t, staff, 0, p.AssetTypeTicket, 0, 0, `{"version":1,"title":"Linked ticket","requester":"person@example.test","requester_name":"Person","company_id":"","contact_id":"","assignee":"","status":"open","channel":"email"}`)
		link := p.CustomerProjectRequest{Op: "link", ProjectID: id, TaskID: task, Kind: "ticket", TargetID: strconv.FormatUint(ticket.AssetID, 10)}
		if i == 0 {
			first = ticket.AssetID
		}
		if i == 32 {
			call(link, "not_linked")
			if e := sendProtocolMessage(staff, p.C_DeleteAsset, p.EncodeDeleteAsset(0, first)); e != nil {
				t.Fatal(e)
			}
			mustReadUntilOpcode(t, staff, p.S_AssetDeleted, 32)
		}
		call(link, "ok")
	}
	// The human admin and a non-portal bot must get distinct, correlated replies.
	for _, role := range []string{"admin", "bot"} {
		peer, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), chronicleJWTHeader(t, "project-"+role, workspace, role, ""))
		if err != nil {
			t.Fatal(err)
		}
		defer peer.Close()
		mustSetReadDeadline(t, peer, 15*time.Second)
		mustExpectServerReady(t, peer)
		frame, err := p.EncodeCustomerProjectRequest(p.CustomerProjectRequest{Op: "list"}, 739)
		if err != nil {
			t.Fatal(err)
		}
		if err = peer.WriteMessage(websocket.BinaryMessage, frame); err != nil {
			t.Fatal(err)
		}
		if role == "admin" {
			r, e := p.DecodeCustomerProjectResponse(mustReadUntilOpcode(t, peer, p.S_CustomerProject, 32))
			if e != nil || r.Status != "ok" || r.CorrelationID != 739 || len(r.Projects) != 1 {
				t.Fatalf("admin project listing: %+v %v", r, e)
			}
		} else {
			r, e := p.DecodeErrorResponse(mustReadUntilOpcode(t, peer, p.S_ErrorResponse, 32))
			if e != nil || r.CorrelationID != 739 || r.OriginOpcode != p.C_CustomerProject {
				t.Fatalf("bot denial: %+v %v", r, e)
			}
		}
	}
	// Verify byte-limited continuations with valid text that expands on the wire.
	mustSetReadDeadline(t, staff, 30*time.Second)
	largeID := call(p.CustomerProjectRequest{Op: "create", CompanyID: strconv.FormatUint(company.AssetID, 10), Title: "Large pages"}, "ok").ID
	call(p.CustomerProjectRequest{Op: "staff_add", ProjectID: largeID, Assignee: person}, "ok")
	longText := strings.Repeat(`"`, 4096)
	for i := 0; i < 22; i++ {
		call(p.CustomerProjectRequest{Op: "task_create", ProjectID: largeID, Title: "Quoted text", Description: longText, Assignee: person, DueDate: "2028-02-29"}, "ok")
		call(p.CustomerProjectRequest{Op: "comment_add", ProjectID: largeID, TaskID: "1", Description: longText}, "ok")
	}
	for _, op := range []string{"tasks", "comments"} {
		q := p.CustomerProjectRequest{Op: op, ProjectID: largeID, TaskID: "1"}
		seen := 0
		for {
			r := call(q, "ok")
			ids := []string{}
			for _, task := range r.Tasks {
				if task.Description != longText {
					t.Fatal("truncated task")
				}
				ids = append(ids, task.ID)
			}
			for _, c := range r.Comments {
				if c.Body != longText {
					t.Fatal("truncated comment")
				}
				ids = append(ids, c.ID)
			}
			if len(ids) == 0 {
				t.Fatalf("empty %s page", op)
			}
			for _, id := range ids {
				seen++
				if id != strconv.Itoa(seen) {
					t.Fatalf("%s page: got ID %s, want %d", op, id, seen)
				}
			}
			if r.Cursor == "" {
				break
			}
			if r.Cursor != ids[len(ids)-1] {
				t.Fatal("invalid continuation")
			}
			q.Cursor = r.Cursor
		}
		if seen != 22 {
			t.Fatalf("%s: got %d rows", op, seen)
		}
	}
	for _, op := range []string{"attention", "calendar"} {
		q := p.CustomerProjectRequest{Op: op, StartDay: "2028-02-29", EndDay: "2028-03-01"}
		seen := 0
		for {
			res := call(q, "ok")
			for _, row := range res.Work {
				seen++
				if row.ProjectID != largeID || row.ID != strconv.Itoa(seen) || !row.Mine || row.LastComment != "" || row.DueDate != "2028-02-29" {
					t.Fatalf("%s row: %+v", op, row)
				}
			}
			if res.Cursor == "" {
				break
			}
			if seen != 20 {
				t.Fatalf("%s continuation at %d", op, seen)
			}
			q.Cursor = res.Cursor
		}
		if seen != 22 {
			t.Fatalf("%s: %d rows", op, seen)
		}
	}
}

func projectBrowser(t *testing.T, url, workspace, cookie string) {
	t.Helper()
	if os.Getenv("NRC_PROJECT_BROWSER") != "1" {
		return
	}
	cmd := exec.Command("node", "test/e2e/fixtures/project_browser.mjs")
	cmd.Dir = repoRootFromThisFile(t)
	cmd.Env = append(os.Environ(), "PROJECT_URL="+url, "PROJECT_WORKSPACE="+workspace, "PROJECT_COOKIE="+cookie)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("project browser: %v: %s", err, out)
	}
}
