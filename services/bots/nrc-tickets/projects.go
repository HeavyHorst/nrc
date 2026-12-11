package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"mime"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	p "github.com/heavyhorst/nrc/protocol-go"
)

type projectSource interface {
	customerProject(context.Context, p.CustomerProjectRequest) (*p.CustomerProjectResponse, error)
}

func (s nrcSource) customerProject(ctx context.Context, q p.CustomerProjectRequest) (*p.CustomerProjectResponse, error) {
	wire, err := p.EncodeCustomerProjectRequest(q, 1)
	if err != nil {
		return nil, err
	}
	body, err := s.request(ctx, p.C_CustomerProject, wire[2:], p.S_CustomerProject)
	if err != nil {
		return nil, err
	}
	result, err := p.DecodeCustomerProjectResponse(body)
	if err != nil || result.CorrelationID != 1 {
		return nil, errors.New("invalid customer project response")
	}
	return result, nil
}

//go:embed web/projects.html
var projectsHTML string

//go:embed web/project-choices.js
var projectChoicesJS []byte

type projectTaskForm struct {
	p.CustomerProjectTask
	People                                           []p.CustomerProjectPerson
	Groups                                           []p.CustomerProjectGroup
	Name, Today                                      string
	Picker                                           bool
	Origin                                           string
	Errors                                           map[string]string
	GroupsAfter, PeopleAfter, NextGroups, NextPeople string
}

var projectsPage = template.Must(template.New("projects").Funcs(template.FuncMap{"choicesURL": func() string { return assetURL("/project-choices.js", projectChoicesJS) }, "join": strings.Join, "initials": func(name string) string {
	parts := strings.Fields(name)
	if len(parts) == 0 {
		return ""
	}
	first, _ := utf8.DecodeRuneInString(parts[0])
	initials := string(first)
	if len(parts) > 1 {
		last, _ := utf8.DecodeRuneInString(parts[len(parts)-1])
		initials += string(last)
	}
	return strings.ToUpper(initials)
}, "date": func(day string) string {
	d, err := time.Parse(time.DateOnly, day)
	if err != nil {
		return day
	}
	return d.Format("02.01.2006")
}, "total": func(g p.CustomerProjectGroup) int64 { return g.OpenCount + g.ActiveCount + g.DoneCount }, "form": func(t p.CustomerProjectTask, page projectPage) projectTaskForm {
	return projectTaskForm{CustomerProjectTask: t, People: page.People, Groups: page.Groups, Name: page.Names[t.Assignee], Today: page.Today, Origin: page.Origin}
}}).Parse(projectsHTML))

type projectPage struct {
	Groups                             []p.CustomerProjectGroup
	GroupTasks                         map[string][]p.CustomerProjectTask
	NewTaskGroup                       string
	People                             []p.CustomerProjectPerson
	Title                              string
	Branding                           branding
	ProjectID, Cursor, View            string
	Projects                           []p.CustomerProject
	Columns                            [3][]p.CustomerProjectTask
	Tasks                              []p.CustomerProjectTask
	Labels                             [3]string
	Urgent                             bool
	Filter, Today                      string
	Names                              map[string]string
	TaskID                             string
	After                              string
	Manage                             bool
	GroupUnavailable                   bool
	GroupError, GroupDraft, GroupField string
	Origin, CommentDraft, CommentError string
	Draft                              *projectTaskForm
	Comments                           []p.CustomerProjectComment
	Links                              []p.CustomerProjectLink
	Files                              []p.CustomerProjectFile
}

// Only carry list controls, never an arbitrary return URL or a comment cursor.
func (v projectPage) ListURL() string {
	return (&url.URL{Path: "/projekte/" + v.ProjectID, RawQuery: v.Origin}).String()
}

func projectListQuery(values url.Values) string {
	list := url.Values{}
	if values.Get("ansicht") == "board" {
		list.Set("ansicht", "board")
	}
	if f := values.Get("filter"); f == "dringend" || f == "meine" {
		list.Set("filter", f)
	}
	if after := values.Get("nach"); after != "" && decimal(after) {
		list.Set("nach", after)
	}
	return list.Encode()
}

func projectTaskErrors(q p.CustomerProjectRequest) map[string]string {
	e := map[string]string{}
	if q.Title == "" || len(q.Title) > 256 {
		e["title"] = "Bitte einen Titel mit höchstens 256 Byte eingeben."
	}
	if len(q.Description) > 4096 {
		e["description"] = "Die Beschreibung darf höchstens 4096 Byte lang sein."
	}
	if len(q.Tags) > 12 {
		e["tags"] = "Bitte höchstens 12 Tags angeben."
		return e
	}
	for i, tag := range q.Tags {
		if len(tag) > 48 {
			e["tags"] = "Ein Tag darf höchstens 48 Byte lang sein."
			break
		}
		if slices.Contains(q.Tags[:i], tag) {
			e["tags"] = "Ein Tag ist mehrfach angegeben. Bitte nur einmal eintragen."
			break
		}
	}
	return e
}

func (s *portal) projects(w http.ResponseWriter, r *http.Request, who account) {
	source, ok := s.source.(projectSource)
	proof := s.writeProof(who)
	if !ok || proof == nil {
		http.NotFound(w, r)
		return
	}
	q := p.CustomerProjectRequest{Op: "list", AccountID: proof.ID, AccountRevision: proof.Revision, ServiceKey: proof.ServiceKey, Requester: who.Requester}
	v := projectPage{Branding: s.brand, Labels: [3]string{"Offen", "In Arbeit", "Erledigt"}}
	setOrigin := func(raw string) { values, _ := url.ParseQuery(raw); v.Origin = projectListQuery(values) }
	setOrigin(r.URL.Query().Get("liste"))
	if v.Branding.Brand == "" {
		v.Branding.Brand = "Ihr Kundenportal"
	}
	if r.URL.Path != "/projekte" {
		q.ProjectID = strings.TrimPrefix(r.URL.Path, "/projekte/")
		if id, err := strconv.ParseUint(q.ProjectID, 10, 64); err != nil || id == 0 {
			http.NotFound(w, r)
			return
		}
		v.ProjectID = q.ProjectID
		q.Op = "tasks"
	}
	if q.ProjectID != "" && r.URL.Query().Has("datei") {
		q.Op = "files"
		q.TaskID = r.URL.Query().Get("aufgabe")
		result, err := source.customerProject(r.Context(), q)
		if err != nil {
			s.unavailable(w)
			return
		}
		if result.Status != "ok" {
			http.NotFound(w, r)
			return
		}
		if s.files == nil {
			s.unavailable(w)
			return
		}
		switch r.Method {
		case http.MethodGet:
			for _, f := range result.Files {
				if f.FileID != r.URL.Query().Get("datei") || !fileIDPattern.MatchString(f.FileID) || !validFilename(f.Filename) {
					continue
				}
				resp, err := s.files.open(r.Context(), f.FileID)
				if err != nil {
					s.unavailable(w)
					return
				}
				defer resp.Body.Close()
				if resp.StatusCode != 200 || resp.ContentLength != f.Size {
					s.unavailable(w)
					return
				}
				w.Header().Set("Content-Type", "application/octet-stream")
				w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": f.Filename}))
				w.Header().Set("Content-Length", strconv.FormatInt(f.Size, 10))
				io.CopyN(w, resp.Body, f.Size)
				return
			}
			http.NotFound(w, r)
			return
		case http.MethodPost:
			if len(result.Files) >= 10 {
				http.Error(w, "Die Aufgabe hat bereits zehn Anhänge.", http.StatusConflict)
				return
			}
			r.Body = http.MaxBytesReader(w, r.Body, maxUploadBytes+(1<<16))
			if err := r.ParseMultipartForm(1 << 20); err != nil {
				http.Error(w, "Ungültiger Upload.", 400)
				return
			}
			defer r.MultipartForm.RemoveAll()
			files := r.MultipartForm.File["file"]
			if len(files) != 1 || len(r.MultipartForm.File) != 1 || len(r.MultipartForm.Value) != 0 || !validFilename(files[0].Filename) || files[0].Size > maxUploadBytes {
				http.Error(w, "Eine Datei, maximal 100 MiB; maximal zehn Anhänge je Aufgabe.", 400)
				return
			}
			f, err := s.files.upload(r.Context(), files[0])
			if err != nil {
				s.unavailable(w)
				return
			}
			q.Op, q.FileID, q.Filename, q.Size = "attach", f.FileId, f.Filename, int64(f.Size)
		default:
			w.WriteHeader(405)
			return
		}
	} else if r.Method == http.MethodPost {
		if q.ProjectID == "" {
			w.Header().Set("Allow", "GET")
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		// A browser-valid 4096-character textarea can exceed 32 KiB when URL-encoded.
		fields, valid := boundedFormFields(w, r, 64<<10, false, "task_id", "if_revision", "title", "description", "status", "urgent", "tags", "comment", "comment_after", "assignee", "due_date", "group_id", "group_action", "picker", "groups_after", "people_after", "manage_after", "liste")
		if !valid {
			return
		}
		q.Op = "task_create"
		setOrigin(fields.Get("liste"))
		q.TaskID, q.IfRevision = fields.Get("task_id"), fields.Get("if_revision")
		q.GroupID = fields.Get("group_id")
		if action := fields.Get("group_action"); action != "" {
			v.After = fields.Get("manage_after")
			if v.After != "" && !decimal(v.After) {
				http.Error(w, "Ungültige Gruppenseite.", 400)
				return
			}
			switch action {
			case "create", "rename", "delete":
				q.Op = "group_" + action
			default:
				http.Error(w, "Ungültige Gruppenaktion.", 400)
				return
			}
		} else if fields.Has("comment") {
			q.Op = "comment_add"
		} else if q.TaskID != "" {
			q.Op = "task_update"
			var err error
			if q.Status, err = strconv.Atoi(fields.Get("status")); err != nil {
				http.Error(w, "Ungültiger Status.", http.StatusBadRequest)
				return
			}
		}
		q.Title, q.Description, q.Urgent = strings.TrimSpace(fields.Get("title")), strings.ReplaceAll(fields.Get("description"), "\r\n", "\n"), fields.Get("urgent") == "1"
		q.Assignee, q.DueDate = strings.TrimSpace(fields.Get("assignee")), fields.Get("due_date")
		if (q.Op == "group_create" || q.Op == "group_rename") && (q.Title == "" || len(q.Title) > 256) {
			v.GroupError = "Bitte einen Gruppennamen mit höchstens 256 Byte eingeben."
			v.GroupDraft, v.GroupField, v.Manage = fields.Get("title"), q.GroupID, true
			q.Op, q.Cursor, q.Title, q.GroupID = "groups", v.After, "", ""
		}
		if q.Op == "comment_add" {
			after := fields.Get("comment_after")
			if !decimal(after) {
				http.Error(w, "Ungültige Kommentarseite.", http.StatusBadRequest)
				return
			}
			q.Description = strings.ReplaceAll(fields.Get("comment"), "\r\n", "\n")
			if strings.TrimSpace(q.Description) == "" || len(q.Description) > 4096 {
				v.CommentError = "Bitte einen Kommentar mit höchstens 4096 Byte eingeben."
				v.CommentDraft, v.TaskID = q.Description, q.TaskID
				q.Op, q.Description, q.Cursor = "task_get", "", after
			}
		}
		for _, tag := range strings.Split(fields.Get("tags"), ",") {
			if tag = strings.TrimSpace(tag); tag != "" {
				q.Tags = append(q.Tags, tag)
			}
		}
		action := fields.Get("picker")
		var fieldErrors map[string]string
		if action == "" && (q.Op == "task_create" || q.Op == "task_update") {
			fieldErrors = projectTaskErrors(q)
		}
		if len(fieldErrors) != 0 {
			action = "open"
		}
		if action != "" {
			kind, cursor, _ := strings.Cut(action, "/")
			draft := projectTaskForm{Picker: true, GroupsAfter: fields.Get("groups_after"), PeopleAfter: fields.Get("people_after"), CustomerProjectTask: p.CustomerProjectTask{ID: q.TaskID, Revision: q.IfRevision, Title: fields.Get("title"), Description: q.Description, Status: q.Status, Urgent: q.Urgent, Tags: q.Tags, Assignee: q.Assignee, DueDate: q.DueDate, GroupID: q.GroupID}}
			switch kind {
			case "groups":
				draft.GroupsAfter = cursor
			case "assignees":
				draft.PeopleAfter = cursor
			case "open":
			default:
				http.Error(w, "Ungültige Auswahl.", 400)
				return
			}
			for _, op := range []string{"groups", "assignees"} {
				read := p.CustomerProjectRequest{Op: op, ProjectID: q.ProjectID, AccountID: q.AccountID, AccountRevision: q.AccountRevision, Requester: q.Requester, ServiceKey: q.ServiceKey, Cursor: draft.GroupsAfter}
				if op == "assignees" {
					read.Cursor = draft.PeopleAfter
				}
				page, err := source.customerProject(r.Context(), read)
				if err != nil {
					s.unavailable(w)
					return
				}
				if page.Status != "ok" {
					http.NotFound(w, r)
					return
				}
				v.Title = page.ProjectTitle
				if op == "groups" {
					draft.Groups, draft.NextGroups = page.Groups, page.Cursor
				} else {
					draft.People, draft.NextPeople = page.People, page.Cursor
				}
			}
			if draft.GroupID != "" && draft.GroupID != "0" && !slices.ContainsFunc(draft.Groups, func(g p.CustomerProjectGroup) bool { return g.ID == draft.GroupID }) {
				draft.Groups = append(draft.Groups, p.CustomerProjectGroup{ID: draft.GroupID, Title: "Ausgewählte Gruppe #" + draft.GroupID})
			}
			if draft.Assignee != "" && !slices.ContainsFunc(draft.People, func(person p.CustomerProjectPerson) bool { return person.Key == draft.Assignee }) {
				draft.People = append(draft.People, p.CustomerProjectPerson{Key: draft.Assignee, Name: "Ausgewählte Person (" + draft.Assignee + ")"})
			}
			v.Draft = &draft
			draft.Origin, draft.Errors = v.Origin, fieldErrors
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			if len(fieldErrors) != 0 {
				w.WriteHeader(http.StatusUnprocessableEntity)
			}
			_ = projectsPage.Execute(w, v)
			return
		}
	} else {
		q.Cursor = r.URL.Query().Get("nach")
		v.After = q.Cursor
		if r.URL.Query().Get("ansicht") == "board" {
			v.View = "board"
		}
		if q.Op == "tasks" && !r.URL.Query().Has("aufgabe") && !r.URL.Query().Has("verwaltung") && !r.URL.Query().Has("auswahl") {
			switch {
			case r.URL.Query().Get("filter") == "meine":
				id, err := strconv.ParseUint(proof.ID, 10, 64)
				if err != nil {
					s.unavailable(w)
					return
				}
				q.Assignee = fmt.Sprintf("portal:%016x", id)
				v.Filter = "meine"
			case r.URL.Query().Get("filter") == "dringend" || r.URL.Query().Get("dringend") == "1":
				v.Filter, v.Urgent, q.UrgentOnly = "dringend", true, true
			}
			v.Origin = projectListQuery(url.Values{"ansicht": {v.View}, "filter": {v.Filter}, "nach": {v.After}})
		}
		if q.ProjectID != "" && r.URL.Query().Has("aufgabe") {
			q.TaskID = r.URL.Query().Get("aufgabe")
			v.TaskID = q.TaskID
			q.Op = "task_get"
		}
		if q.ProjectID != "" && r.URL.Query().Has("auswahl") {
			q.Op = r.URL.Query().Get("auswahl")
			if q.Op != "groups" && q.Op != "assignees" {
				http.NotFound(w, r)
				return
			}
		} else if q.Op == "tasks" && r.URL.Query().Has("verwaltung") {
			q.Op = "groups"
			v.Manage = true
		}
	}
	result, err := source.customerProject(r.Context(), q)
	if err != nil {
		s.unavailable(w)
		return
	}
	switch result.Status {
	case "ok":
	case "not_found", "forbidden":
		http.NotFound(w, r)
		return
	case "invalid":
		http.Error(w, "Ungültige Projektdaten.", http.StatusBadRequest)
		return
	case "conflict":
		http.Error(w, "Die Aufgabe wurde inzwischen geändert. Öffnen Sie das Projekt erneut.", http.StatusConflict)
		return
	case "file_limit_or_duplicate":
		http.Error(w, "Die Datei ist bereits angehängt oder die Aufgabe hat inzwischen zehn Anhänge. Laden Sie die Aufgabe erneut.", http.StatusConflict)
		return
	default:
		s.unavailable(w)
		return
	}
	if r.Method == http.MethodPost && v.CommentError == "" && v.GroupError == "" {
		target := r.URL.Path
		if q.Op == "task_create" {
			target += "?aufgabe=" + result.ID
		} else if strings.HasPrefix(q.Op, "group_") {
			target += "?verwaltung=1"
			after := v.After
			if q.Op == "group_create" {
				if id, err := strconv.ParseUint(result.ID, 10, 64); err == nil && id > 1 {
					after = strconv.FormatUint(id-1, 10)
				}
			}
			if after != "" {
				target += "&nach=" + after
			}
		} else if q.TaskID != "" {
			target += "?aufgabe=" + q.TaskID
		}
		if v.Origin != "" && !strings.HasPrefix(q.Op, "group_") {
			target += "&liste=" + url.QueryEscape(v.Origin)
		}
		if q.Op == "comment_add" {
			id, err := strconv.ParseUint(result.ID, 10, 64)
			if err != nil || id == 0 {
				s.unavailable(w)
				return
			}
			target += "&beitrag=" + result.ID + "#kommentar-" + result.ID
		}
		http.Redirect(w, r, target, http.StatusSeeOther)
		return
	}
	v.Projects, v.Cursor = result.Projects, result.Cursor
	if r.URL.Query().Has("auswahl") && v.ProjectID != "" {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(result)
		return
	}
	v.Groups, v.People = result.Groups, result.People
	if v.GroupError != "" && v.GroupField != "" {
		v.GroupUnavailable = !slices.ContainsFunc(v.Groups, func(g p.CustomerProjectGroup) bool { return g.ID == v.GroupField })
	}
	if v.ProjectID != "" {
		w.Header().Set("Content-Security-Policy", w.Header().Get("Content-Security-Policy")+"; connect-src 'self'")
		for _, g := range v.Groups {
			if g.ID == r.URL.Query().Get("neue_aufgabe") {
				v.NewTaskGroup = g.ID
			}
		}
	}
	v.Title = result.ProjectTitle
	v.Today = time.Now().In(ticketTimeZone).Format(time.DateOnly)
	v.Names = make(map[string]string, len(v.People))
	for _, person := range v.People {
		v.Names[person.Key] = person.Name
	}
	if v.TaskID != "" {
		q.Op = "comments"
		focus, _ := strconv.ParseUint(r.URL.Query().Get("beitrag"), 10, 64)
		if focus > 0 {
			// IDs are sequential within a task. Start on its ordinary 20-row page.
			q.Cursor = ""
			if start := (focus - 1) / 20 * 20; start > 0 {
				q.Cursor = strconv.FormatUint(start, 10)
			}
		}
		comments, err := source.customerProject(r.Context(), q)
		// Long comments can shorten a wire page. Follow its real continuation,
		// never scanning more than the twenty rows around the requested comment.
		for err == nil && comments.Status == "ok" && focus > 0 {
			next, _ := strconv.ParseUint(comments.Cursor, 10, 64)
			prev, _ := strconv.ParseUint(q.Cursor, 10, 64)
			if next <= prev || next >= focus {
				break
			}
			q.Cursor = comments.Cursor
			comments, err = source.customerProject(r.Context(), q)
		}
		if err != nil {
			s.unavailable(w)
			return
		}
		if comments.Status != "ok" {
			http.NotFound(w, r)
			return
		}
		v.Comments, v.Cursor = comments.Comments, comments.Cursor
		v.After, q.Cursor = q.Cursor, ""
		q.Op = "links"
		links, err := source.customerProject(r.Context(), q)
		if err != nil {
			s.unavailable(w)
			return
		}
		if links.Status != "ok" {
			http.NotFound(w, r)
			return
		}
		v.Links = links.Links
		q.Op = "files"
		files, err := source.customerProject(r.Context(), q)
		if err != nil {
			s.unavailable(w)
			return
		}
		if files.Status != "ok" {
			http.NotFound(w, r)
			return
		}
		v.Files = files.Files
	}
	v.GroupTasks = make(map[string][]p.CustomerProjectTask)
	for _, task := range result.Tasks {
		if task.Status < 0 || task.Status >= len(v.Columns) {
			s.unavailable(w)
			return
		}
		if !v.Urgent || task.Urgent {
			v.Tasks = append(v.Tasks, task)
			key := task.GroupID
			if key == "0" {
				key = ""
			}
			v.GroupTasks[key] = append(v.GroupTasks[key], task)
			v.Columns[task.Status] = append(v.Columns[task.Status], task)
		}
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if v.CommentError != "" || v.GroupError != "" {
		w.WriteHeader(http.StatusUnprocessableEntity)
	}
	_ = projectsPage.Execute(w, v)
}
