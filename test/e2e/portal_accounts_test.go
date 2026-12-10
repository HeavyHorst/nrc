package e2e

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

func TestPortalAccountImportAndLiveSuspension(t *testing.T) {
	const workspace = "portal-account-acceptance"
	serviceKey := strings.Repeat("61", 32)
	adminKey := strings.Repeat("73", 32)
	server := startServerInWorkDirWithEnv(t, t.TempDir(), map[string]string{
		"NRC_THREAD_COUNT": "2", "NRC_PORTAL_ACCOUNT_SERVICE_KEY": serviceKey,
		"NRC_PORTAL_ACCOUNT_ADMIN_KEY":      adminKey,
		"NRC_PORTAL_ACCOUNT_ADMIN_SUBJECTS": `{"portal-account-acceptance":["account-admin"]}`,
	})
	t.Cleanup(func() { server.stop(t) })
	connectAdmin := func(workspace string) *websocket.Conn {
		token, err := buildProxyStyleJWT("account-admin", time.Now(), workspace)
		if err != nil {
			t.Fatal(err)
		}
		key, _ := hex.DecodeString(adminKey)
		mac := hmac.New(sha256.New, key)
		mac.Write([]byte(token))
		header := http.Header{"X-NRC-Auth": {token}, "X-NRC-Portal-Admin-Proof": {hex.EncodeToString(mac.Sum(nil))}}
		c, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), header)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		mustSetReadDeadline(t, c, 15*time.Second)
		mustExpectServerReady(t, c)
		mustSubscribeWorkspaceData(t, c)
		return c
	}
	admin := connectAdmin(workspace)
	staff := workspaceDataClient(t, workspace, "account-staff", 1)
	other := connectAdmin(workspace + "-other")
	sharedSignerOnly := workspaceDataClient(t, workspace, "account-admin", 1)
	call := func(c *websocket.Conn, q p.PortalAccountRequest, want string) *p.PortalAccountResponse {
		t.Helper()
		wire, err := p.EncodePortalAccountRequest(q, 617)
		if err != nil {
			t.Fatal(err)
		}
		if err := c.WriteMessage(websocket.BinaryMessage, wire); err != nil {
			t.Fatal(err)
		}
		mustSetReadDeadline(t, c, 15*time.Second)
		r, err := p.DecodePortalAccountResponse(mustReadUntilOpcode(t, c, p.S_PortalAccount, 64))
		if err != nil {
			t.Fatal(err)
		}
		if r.Status != want || r.CorrelationID != 617 {
			t.Fatalf("%s: got %q, want %q", q.Op, r.Status, want)
		}
		return r
	}
	call(staff, p.PortalAccountRequest{Op: "list"}, "forbidden")
	call(other, p.PortalAccountRequest{Op: "list"}, "forbidden")
	call(sharedSignerOnly, p.PortalAccountRequest{Op: "list"}, "forbidden")
	createAssetAndRead(t, admin, 0, p.AssetTypeTicket, 0, 0, `{"version":1,"title":"Older mail request","requester":"anna@example.test","requester_name":"Anna","company_id":"","contact_id":"","assignee":"","status":"open","channel":"email"}`)
	bertTicket := createAssetAndRead(t, admin, 0, p.AssetTypeTicket, 0, 0, `{"version":1,"title":"Unrelated mail request","requester":"bert@example.test","requester_name":"Bert","company_id":"","contact_id":"","assignee":"","status":"open","channel":"email"}`)
	form := p.ReviewForm{Version: 1, Title: "Assigned review", Build: "42", Points: []p.ReviewPoint{{ID: "1", Question: "Does it work?"}}}
	created := reviewCall(t, staff, p.ReviewRequest{Op: "create", Form: form}, "ok")
	reviewCall(t, staff, p.ReviewRequest{Op: "release", FormID: created.FormID, IfRevision: created.Revision}, "ok")
	run := reviewCall(t, staff, p.ReviewRequest{Op: "run_create", FormID: created.FormID, Label: "Existing assignment", Kind: "customer"}, "ok").Run.ID
	reviewCall(t, staff, p.ReviewRequest{Op: "participant_add", RunID: run, Source: "portal", Identity: "anna@example.test", Name: "Anna"}, "ok")
	const fileID = "att_0123456789abcdef0123456789abcdef"
	const contents = "Projektdatei mit Umlaut: Prüfung"
	// Only the private blob listener is a fixture. The portal posts a real multipart
	// upload, persists its acknowledgement in NRC and authorizes each download.
	blobs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("workspace") != workspace || r.Header.Get("Authorization") != "Bearer "+metricsBotSecret {
			http.Error(w, "unauthorized", 401)
			return
		}
		switch {
		case r.Method == "POST" && r.URL.Path == "/upload":
			f, h, err := r.FormFile("file")
			if err != nil {
				http.Error(w, "invalid upload", 400)
				return
			}
			defer f.Close()
			data, err := io.ReadAll(f)
			if err != nil || string(data) != contents || h.Filename != "Vorlage.txt" {
				http.Error(w, "wrong bytes", 400)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"fileId": fileID, "size": len(data), "filename": h.Filename, "mimeType": "text/plain"})
		case r.Method == "GET" && r.URL.Path == "/files/"+fileID:
			io.WriteString(w, contents)
		default:
			http.NotFound(w, r)
		}
	}))
	defer blobs.Close()
	t.Setenv("NRC_E2E_PROJECT_FILES_URL", blobs.URL)
	portal, _, file := startReviewPortal(t, workspace, serviceKey)
	client := portal.Client()
	reviewLogin(t, portal, client, "anna", 401)
	legacy, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	var accounts []p.PortalAccount
	if err := json.Unmarshal(legacy, &accounts); err != nil || len(accounts) != 2 {
		t.Fatal("invalid provisioning fixture")
	}
	company := createAssetAndRead(t, staff, 0, p.AssetTypeCustomerCompany, 0, 0, `{"version":1,"name":"Pilot"}`)
	var memberships []p.Edge
	for i := range accounts {
		contact := createAssetAndRead(t, staff, 0, p.AssetTypeCustomerContact, 0, 0, fmt.Sprintf(`{"version":1,"title":%q}`, accounts[i].Name))
		memberships = append(memberships, createEdgeAndRead(t, staff, 0, contact.AssetID, company.AssetID, p.RelationMemberOf))
		accounts[i].CompanyID = strconv.FormatUint(company.AssetID, 10)
		accounts[i].ContactID = strconv.FormatUint(contact.AssetID, 10)
	}
	staleBinding := append([]p.PortalAccount(nil), accounts...)
	staleBinding[1].CompanyID = "99999"
	invalid := call(admin, p.PortalAccountRequest{Op: "import", Accounts: staleBinding}, "invalid")
	if invalid.ImportRow != 2 || invalid.ImportReason != "invalid_company_contact_binding" {
		t.Fatal("stale binding did not identify the affected import row")
	}
	q := p.PortalAccountRequest{Op: "import", Accounts: accounts, DryRun: true}
	call(admin, q, "ok")
	if rows := call(admin, p.PortalAccountRequest{Op: "list"}, "ok").Accounts; len(rows) != 0 {
		t.Fatal("dry run wrote accounts")
	}
	q.DryRun = false
	call(admin, q, "ok")
	call(admin, q, "ok")
	var anna, bert p.PortalAccount
	for _, a := range call(admin, p.PortalAccountRequest{Op: "list"}, "ok").Accounts {
		if a.PasswordHash != "" {
			t.Fatal("account listing exposed a hash")
		}
		if a.Login == "anna" {
			anna = a
		} else if a.Login == "bert" {
			bert = a
		}
	}
	if anna.ID == "" {
		t.Fatal("imported account missing")
	}
	bot, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), http.Header{
		"X-NRC-User-Type": {"bot"}, "X-NRC-Bot-Secret": {metricsBotSecret}, "X-NRC-Bot-Nickname": {"nrc-tickets"},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer bot.Close()
	mustSetReadDeadline(t, bot, 15*time.Second)
	mustExpectServerReady(t, bot)
	call(bot, p.PortalAccountRequest{Op: "login", Login: "anna"}, "forbidden")
	lookup := call(bot, p.PortalAccountRequest{Op: "login", Login: "anna", ServiceKey: serviceKey}, "ok")
	if lookup.Account == nil || lookup.Account.PasswordHash != accounts[0].PasswordHash || lookup.Account.Requester != anna.Requester {
		t.Fatal("portal login lookup did not preserve account credentials")
	}
	if html := reviewHTTP(t, portal, client, "anna", "GET", "/", nil, 200); !strings.Contains(html, "Older mail request") || strings.Contains(html, "Unrelated mail request") {
		t.Fatal("incorrect visibility of preexisting email tickets")
	}
	if html := reviewHTTP(t, portal, client, "anna", "GET", "/abnahmen", nil, 200); !strings.Contains(html, "Existing assignment") {
		t.Fatal("lost existing review assignment")
	}
	proof := p.PortalWriteProof{ID: anna.ID, Revision: anna.Revision, ServiceKey: serviceKey}
	answer := p.ReviewRequest{Op: "answer", RunID: run, Source: "portal", Identity: anna.Requester, Name: anna.Name, PointID: "1", Result: "yes", PortalProof: &proof}
	reviewCall(t, bot, answer, "ok")
	ticket := p.Asset{AssetType: p.AssetTypeTicket, Payload: "local test only", Preview: `{"version":1,"title":"Account write fence control","requester":"anna@example.test","requester_name":"Anna","company_id":"","contact_id":"","assignee":"","status":"open"}`}
	writeTicket := func(proof p.PortalWriteProof, want uint16) []byte {
		t.Helper()
		body, err := p.EncodePortalTicketCreate(ticket, anna.Requester, proof, 618)
		if err != nil {
			t.Fatal(err)
		}
		if err := sendProtocolMessage(bot, p.C_CreateAsset, body); err != nil {
			t.Fatal(err)
		}
		mustSetReadDeadline(t, bot, 15*time.Second)
		return mustReadUntilOpcode(t, bot, want, 64)
	}
	writeTicket(proof, p.S_AssetCreated)
	session := reviewLogin(t, portal, client, "anna", 303)
	projectCallOn := func(conn *websocket.Conn, q p.CustomerProjectRequest) *p.CustomerProjectResponse {
		t.Helper()
		wire, err := p.EncodeCustomerProjectRequest(q, 563)
		if err != nil {
			t.Fatal(err)
		}
		if err = conn.WriteMessage(websocket.BinaryMessage, wire); err != nil {
			t.Fatal(err)
		}
		mustSetReadDeadline(t, conn, 15*time.Second)
		res, err := p.DecodeCustomerProjectResponse(mustReadUntilOpcode(t, conn, p.S_CustomerProject, 64))
		if err != nil || res.Status != "ok" {
			t.Fatalf("project %s: %+v %v", q.Op, res, err)
		}
		return res
	}
	projectCall := func(q p.CustomerProjectRequest) *p.CustomerProjectResponse { return projectCallOn(staff, q) }
	pid := projectCall(p.CustomerProjectRequest{Op: "create", CompanyID: anna.CompanyID, Title: "Gemeinsames Projekt"}).ID
	path := "/projekte/" + pid
	reviewRequestHTTP(t, portal, client, session, "GET", path, nil, 404)
	projectCall(p.CustomerProjectRequest{Op: "grant", ProjectID: pid, AccountID: anna.ID})
	reviewHTTP(t, portal, client, "bert", "GET", path, nil, 404)
	groupForm := url.Values{"group_action": {"create"}, "title": {"Datenmigration"}}
	reviewHTTP(t, portal, client, "bert", "POST", path, groupForm, 404)
	reviewRequestHTTP(t, portal, client, session, "POST", path, groupForm, 303)
	groups := projectCall(p.CustomerProjectRequest{Op: "groups", ProjectID: pid}).Groups
	if len(groups) != 1 || groups[0].Title != "Datenmigration" {
		t.Fatalf("portal-created groups: %+v", groups)
	}
	formTask := url.Values{"title": {"Entwurf prüfen"}, "tags": {"Import, Freigabe"}, "urgent": {"1"}, "group_id": {groups[0].ID}}
	eligible := projectCall(p.CustomerProjectRequest{Op: "assignees", ProjectID: pid}).People
	staffOptions := projectCall(p.CustomerProjectRequest{Op: "directory", ProjectID: pid}).People
	if len(eligible) != 1 || len(staffOptions) != 1 {
		t.Fatalf("unexpected roster: %+v, %+v", eligible, staffOptions)
	}
	formTask.Set("assignee", staffOptions[0].Key)
	reviewRequestHTTP(t, portal, client, session, "POST", path, formTask, 400)
	projectCall(p.CustomerProjectRequest{Op: "staff_add", ProjectID: pid, Assignee: staffOptions[0].Key})
	options, _ := reviewRequestHTTP(t, portal, client, session, "GET", path+"?auswahl=assignees", nil, 200)
	if !strings.Contains(options, `"key":"`+staffOptions[0].Key+`"`) || !strings.Contains(options, `"key":"`+eligible[0].Key+`"`) {
		t.Fatal("missing project choices")
	}
	projectCall(p.CustomerProjectRequest{Op: "staff_remove", ProjectID: pid, Assignee: staffOptions[0].Key})
	reviewRequestHTTP(t, portal, client, session, "POST", path, formTask, 400)
	formTask.Set("assignee", eligible[0].Key)
	reviewRequestHTTP(t, portal, client, session, "POST", path, formTask, 303)
	board, _ := reviewRequestHTTP(t, portal, client, session, "GET", path+"?ansicht=board&dringend=1", nil, 200)
	if !strings.Contains(board, "Entwurf prüfen") || !strings.Contains(board, "Import") {
		t.Fatal("created task missing from portal board")
	}
	taskID := projectCall(p.CustomerProjectRequest{Op: "tasks", ProjectID: pid}).Tasks[0].ID
	projectCall(p.CustomerProjectRequest{Op: "link", ProjectID: pid, TaskID: taskID, Kind: "review", TargetID: run})
	ticketID := strconv.FormatUint(bertTicket.AssetID, 10)
	projectCall(p.CustomerProjectRequest{Op: "link", ProjectID: pid, TaskID: taskID, Kind: "ticket", TargetID: ticketID})
	var body bytes.Buffer
	writer := multipart.NewWriter(&body)
	part, err := writer.CreateFormFile("file", "Vorlage.txt")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = io.WriteString(part, contents); err != nil {
		t.Fatal(err)
	}
	if err = writer.Close(); err != nil {
		t.Fatal(err)
	}
	uploadReq, err := http.NewRequest("POST", portal.URL+path+"?aufgabe="+taskID+"&datei=neu", &body)
	if err != nil {
		t.Fatal(err)
	}
	uploadReq.Header.Set("Origin", portal.URL)
	uploadReq.Header.Set("Content-Type", writer.FormDataContentType())
	uploadReq.AddCookie(session)
	uploadClient := *client
	uploadClient.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	resp, err := uploadClient.Do(uploadReq)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 303 {
		t.Fatalf("project upload: HTTP %d", resp.StatusCode)
	}
	downloadPath := path + "?aufgabe=" + taskID + "&datei=" + fileID
	data, _ := reviewRequestHTTP(t, portal, client, session, "GET", downloadPath, nil, 200)
	if data != contents {
		t.Fatalf("download bytes: %q", data)
	}
	reviewRequestHTTP(t, portal, client, session, "POST", path, url.Values{"task_id": {taskID}, "comment": {"Die Vorlage ist bereit."}}, 303)
	detail, _ := reviewRequestHTTP(t, portal, client, session, "GET", path+"?aufgabe="+taskID, nil, 200)
	if !strings.Contains(detail, "Die Vorlage ist bereit.") || !strings.Contains(detail, "Vorlage.txt") || !strings.Contains(detail, "Abnahme #"+run) {
		t.Fatalf("unexpected task detail: %s", detail)
	}
	if strings.Contains(detail, "Ticket #"+ticketID) {
		t.Fatal("Anna can see Bert's ticket link")
	}
	for i := 2; i <= 20; i++ {
		projectCall(p.CustomerProjectRequest{Op: "comment_add", ProjectID: pid, TaskID: taskID, Description: fmt.Sprintf("Kommentar %d", i)})
	}
	commentReq, err := http.NewRequest("POST", portal.URL+path, strings.NewReader(url.Values{"task_id": {taskID}, "comment": {"Kommentar einundzwanzig"}}.Encode()))
	if err != nil {
		t.Fatal(err)
	}
	commentReq.AddCookie(session)
	commentReq.Header.Set("Origin", portal.URL)
	commentReq.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	posted, err := uploadClient.Do(commentReq)
	if err != nil {
		t.Fatal(err)
	}
	posted.Body.Close()
	if posted.StatusCode != 303 {
		t.Fatalf("comment POST: %d", posted.StatusCode)
	}
	location, err := posted.Location()
	if err != nil {
		t.Fatal(err)
	}
	landing, _ := reviewRequestHTTP(t, portal, client, session, "GET", location.RequestURI(), nil, 200)
	if location.Fragment != "kommentar-21" || !strings.Contains(landing, `id="`+location.Fragment+`"`) || !strings.Contains(landing, "Kommentar einundzwanzig") {
		t.Fatal("newly posted comment or its anchor is missing from redirect destination")
	}
	projectCall(p.CustomerProjectRequest{Op: "grant", ProjectID: pid, AccountID: bert.ID})
	bertDetail := reviewHTTP(t, portal, client, "bert", "GET", path+"?aufgabe="+taskID, nil, 200)
	if !strings.Contains(bertDetail, "Die Vorlage ist bereit.") || !strings.Contains(bertDetail, "Ticket #"+ticketID) || strings.Contains(bertDetail, "Abnahme #"+run) {
		t.Fatal("project access should share comments but preserve ticket and review permissions")
	}
	var teamTickets []string
	for _, contact := range []string{bert.ContactID, ""} {
		preview := fmt.Sprintf(`{"version":1,"title":"Team request","requester":%q,"requester_name":"Bert","company_id":%q,"contact_id":%q,"assignee":"","status":"open"}`, bert.Requester, bert.CompanyID, contact)
		a := createAssetAndRead(t, staff, 0, p.AssetTypeTicket, 0, 0, preview)
		id := strconv.FormatUint(a.AssetID, 10)
		projectCall(p.CustomerProjectRequest{Op: "link", ProjectID: pid, TaskID: taskID, Kind: "ticket", TargetID: id})
		teamTickets = append(teamTickets, id)
	}
	checkTeam := func(visible bool) {
		t.Helper()
		links := projectCallOn(bot, p.CustomerProjectRequest{Op: "links", ProjectID: pid, TaskID: taskID, AccountID: anna.ID, AccountRevision: anna.Revision, ServiceKey: serviceKey, Requester: anna.Requester}).Links
		returned := map[string]bool{}
		for _, link := range links {
			if link.Kind == "ticket" {
				returned[link.ID] = true
			}
		}
		if returned[ticketID] {
			t.Fatal("links API exposed an unrelated ticket")
		}
		html, _ := reviewRequestHTTP(t, portal, client, session, "GET", path+"?aufgabe="+taskID, nil, 200)
		for _, id := range teamTickets {
			status := http.StatusNotFound
			if visible {
				status = http.StatusOK
			}
			reviewRequestHTTP(t, portal, client, session, "GET", "/tickets/"+id, nil, status)
			if returned[id] != visible || strings.Contains(html, `href="/tickets/`+id+`"`) != visible {
				t.Fatalf("project ticket link %s disagrees with its detail route (HTTP %d)", id, status)
			}
		}
	}
	checkTeam(false)
	group := fmt.Sprintf(`{"version":1,"title":"Pilot","ticket_groups":[{"id":"pilot","name":"Pilot","contact_ids":[%q,%q]}]}`, anna.ContactID, bert.ContactID)
	setGroups := func(preview string) {
		t.Helper()
		mustSetReadDeadline(t, staff, 15*time.Second)
		if err := sendProtocolMessage(staff, p.C_UpdateAsset, p.EncodeUpdateAsset(0, company.AssetID, preview, "")); err != nil {
			t.Fatal(err)
		}
		mustReadUntilOpcode(t, staff, p.S_AssetUpdated, 64)
	}
	setGroups(strings.TrimSuffix(group, "]}") + `,{"id":"broken"}]}`)
	checkTeam(false)
	setGroups(group)
	checkTeam(true)
	if err := sendProtocolMessage(staff, p.C_DeleteEdge, p.EncodeDeleteEdge(0, memberships[1].EdgeID)); err != nil {
		t.Fatal(err)
	}
	mustReadUntilOpcode(t, staff, p.S_EdgeDeleted, 64)
	checkTeam(false)
	createEdgeAndRead(t, staff, 0, memberships[1].SourceID, company.AssetID, p.RelationMemberOf)
	phase := projectCall(p.CustomerProjectRequest{Op: "group_create", ProjectID: pid, Title: "Abnahme & Start"}).ID
	for i := 1; i <= 50; i++ {
		login := fmt.Sprintf("person%02d", i)
		a := call(admin, p.PortalAccountRequest{Op: "create", Accounts: []p.PortalAccount{{Login: login, Requester: login + "@example.test", Name: fmt.Sprintf("Person %02d", i), CompanyID: anna.CompanyID, PasswordHash: accounts[0].PasswordHash}}}, "ok").Account
		projectCall(p.CustomerProjectRequest{Op: "grant", ProjectID: pid, AccountID: a.ID})
	}
	first := projectCall(p.CustomerProjectRequest{Op: "assignees", ProjectID: pid})
	second := projectCall(p.CustomerProjectRequest{Op: "assignees", ProjectID: pid, Cursor: first.Cursor})
	if len(first.People) != 50 || first.Cursor == "" || len(second.People) != 2 || second.People[1].Name != "Person 50" || second.Cursor != "" {
		t.Fatal("project assignees did not span both pages")
	}
	for i := 1; i <= 49; i++ {
		projectCall(p.CustomerProjectRequest{Op: "group_create", ProjectID: pid, Title: fmt.Sprintf("Teilprojekt %02d", i)})
	}
	for i := 0; i < 20; i++ {
		title := fmt.Sprintf("Testfall %02d prüfen", i+1)
		if i < 3 {
			title = []string{"Feldzuordnung bestätigen", "Testimport ausführen", "Altdaten exportieren"}[i]
		}
		g := phase
		if i < 3 {
			g = groups[0].ID
		}
		assignee := eligible[0].Key
		if i == 1 {
			assignee = ""
		} // Keep Testimport outside the personal filter.
		projectCall(p.CustomerProjectRequest{Op: "task_create", ProjectID: pid, GroupID: g, Title: title, DueDate: "2026-03-14", Assignee: assignee})
	}
	last := projectCall(p.CustomerProjectRequest{Op: "task_create", ProjectID: pid, GroupID: phase, Title: "Freigabe bestätigen", Assignee: eligible[0].Key}).ID
	projectCall(p.CustomerProjectRequest{Op: "task_update", ProjectID: pid, TaskID: last, IfRevision: "1", Title: "Freigabe bestätigen", Status: 2, Assignee: eligible[0].Key, DueDate: "2020-01-01"})
	mine, _ := reviewRequestHTTP(t, portal, client, session, "GET", path+"?filter=meine", nil, 200)
	if strings.Contains(mine, "Testimport ausführen") || !strings.Contains(mine, "Feldzuordnung bestätigen") {
		t.Fatal("personal list must exclude unassigned tasks")
	}
	personal := projectCall(p.CustomerProjectRequest{Op: "tasks", ProjectID: pid, Assignee: eligible[0].Key})
	mine, _ = reviewRequestHTTP(t, portal, client, session, "GET", path+"?filter=meine&nach="+personal.Cursor, nil, 200)
	if personal.Cursor == "" || !strings.Contains(mine, "Freigabe bestätigen") || strings.Contains(mine, "Überfällig") {
		t.Fatal("missing later assignment or overdue label on completed task")
	}
	for i := 1; i <= 21; i++ {
		projectCall(p.CustomerProjectRequest{Op: "comment_add", ProjectID: pid, TaskID: last, Description: fmt.Sprintf("Freigabehinweis %d", i)})
	}
	pageOne := projectCall(p.CustomerProjectRequest{Op: "tasks", ProjectID: pid})
	for _, after := range []string{"", pageOne.Cursor} {
		board, _ := reviewRequestHTTP(t, portal, client, session, "GET", path+"?ansicht=board&nach="+after, nil, 200)
		if pageOne.Cursor == "" || !strings.Contains(board, "Keine Aufgaben auf dieser Seite") || strings.Contains(board, "Freigabe bestätigen") != (after != "") {
			t.Fatal("wrong board page or unqualified empty column")
		}
	}
	// Quoting doubles the wire size: twenty legal comments do not fit one reply.
	for i := 22; i <= 40; i++ {
		projectCall(p.CustomerProjectRequest{Op: "comment_add", ProjectID: pid, TaskID: taskID, Description: fmt.Sprintf("Langtext %d: ", i) + strings.Repeat(`"`, 4000)})
	}
	shortPage := projectCall(p.CustomerProjectRequest{Op: "comments", ProjectID: pid, TaskID: taskID, Cursor: "20"})
	if shortPage.Cursor == "" || len(shortPage.Comments) >= 20 {
		t.Fatal("fixture did not shorten the comment page")
	}
	focused, _ := reviewRequestHTTP(t, portal, client, session, "GET", path+"?aufgabe="+taskID+"&beitrag=40", nil, 200)
	if !strings.Contains(focused, `id="kommentar-40"`) || !strings.Contains(focused, "Zur ersten Kommentarseite") {
		t.Fatal("focused comment or return link missing after byte-limited page")
	}
	projectBrowser(t, portal.URL+path, "", session.Value)
	// A successful create outside the optional browser suite must also lead to the new detail.
	request, err := http.NewRequest("POST", portal.URL+path, strings.NewReader("title=Neue+Freigabe"))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Origin", portal.URL)
	request.AddCookie(session)
	createdTask, err := uploadClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	createdTask.Body.Close()
	latest := projectCall(p.CustomerProjectRequest{Op: "tasks", ProjectID: pid, Cursor: last}).Tasks
	if len(latest) == 0 || latest[len(latest)-1].Title != "Neue Freigabe" {
		t.Fatalf("new task missing: %+v", latest)
	}
	last = latest[len(latest)-1].ID
	if createdTask.StatusCode != 303 || createdTask.Header.Get("Location") != path+"?aufgabe="+last {
		t.Fatalf("new task redirect: %d %s", createdTask.StatusCode, createdTask.Header.Get("Location"))
	}
	before := projectCall(p.CustomerProjectRequest{Op: "task_get", ProjectID: pid, TaskID: taskID}).Tasks[0]
	if before.GroupID != groups[0].ID {
		t.Fatalf("portal task group: %+v", before)
	}
	reviewRequestHTTP(t, portal, client, session, "POST", path, url.Values{"group_action": {"delete"}, "group_id": {groups[0].ID}}, 303)
	after := projectCall(p.CustomerProjectRequest{Op: "task_get", ProjectID: pid, TaskID: taskID}).Tasks[0]
	if (after.GroupID != "" && after.GroupID != "0") || after.Revision == before.Revision || after.Title != before.Title {
		t.Fatalf("dissolved group lost or failed to ungroup task: %+v", after)
	}
	projectCall(p.CustomerProjectRequest{Op: "revoke", ProjectID: pid, AccountID: anna.ID})
	reviewRequestHTTP(t, portal, client, session, "GET", downloadPath, nil, 404)
	reviewRequestHTTP(t, portal, client, session, "POST", path, formTask, 404)
	if tasks := projectCall(p.CustomerProjectRequest{Op: "tasks", ProjectID: pid, Cursor: last}).Tasks; len(tasks) != 0 {
		t.Fatalf("unexpected shared tasks after revocation: %+v", tasks)
	}
	stale := reviewLogin(t, portal, client, "anna", 303)
	reviewRequestHTTP(t, portal, client, session, "GET", "/", nil, 200)
	call(admin, p.PortalAccountRequest{Op: "disable", ID: anna.ID, IfRevision: anna.Revision}, "ok")
	reviewRequestHTTP(t, portal, client, session, "GET", "/", nil, 303)
	reviewLogin(t, portal, client, "anna", 401)
	answer.Result = "no"
	reviewCall(t, bot, answer, "forbidden")
	if errReply, err := p.DecodeErrorResponse(writeTicket(proof, p.S_ErrorResponse)); err != nil || errReply.OriginOpcode != p.C_CreateAsset || errReply.CorrelationID != 618 {
		t.Fatal("stale portal ticket write was not refused by the writer")
	}
	call(admin, q, "conflict")
	got := call(admin, p.PortalAccountRequest{Op: "get", ID: anna.ID}, "ok")
	if got.Account == nil || !got.Account.Disabled {
		t.Fatal("reimport reactivated the suspended account")
	}
	call(admin, p.PortalAccountRequest{Op: "enable", ID: anna.ID, IfRevision: got.Account.Revision}, "ok")
	reviewRequestHTTP(t, portal, client, stale, "GET", "/", nil, 303)
	reviewHTTP(t, portal, client, "anna", "GET", "/", nil, 200)
	reviewCall(t, bot, answer, "forbidden") // Re-enabling does not revive an old authorization.
	fresh := reviewLogin(t, portal, client, "anna", 303)
	current := call(admin, p.PortalAccountRequest{Op: "get", ID: anna.ID}, "ok").Account
	// A separately salted hash of the same fixture password still revokes the session.
	call(admin, p.PortalAccountRequest{Op: "reset_password", ID: anna.ID, IfRevision: current.Revision, PasswordHash: accounts[1].PasswordHash}, "ok")
	reviewRequestHTTP(t, portal, client, fresh, "GET", "/abnahmen", nil, 303)
	reviewLogin(t, portal, client, "anna", 303)
}
