package protocol

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
)

// CustomerProjectRequest uses decimal strings for all IDs and revisions.
// Only the authenticated portal service supplies Requester, AccountRevision and ServiceKey.
// A task_update replaces the editable fields of the task at IfRevision. To change
// one field, read the task with task_get, copy its revision and all editable
// fields into the request, then change the desired field. Omitted fields do not
// preserve stored values except GroupID: omitting it keeps the stored group,
// and "0" explicitly clears it. The CLI performs the read and merge for its callers.
type CustomerProjectRequest struct {
	GroupID         string   `json:"group_id,omitempty"`
	StartDay        string   `json:"start_day,omitempty"`
	EndDay          string   `json:"end_day,omitempty"`
	Assignee        string   `json:"assignee,omitempty"`
	DueDate         string   `json:"due_date,omitempty"`
	FileID          string   `json:"file_id,omitempty"`
	Filename        string   `json:"filename,omitempty"`
	Size            int64    `json:"size,omitempty"`
	Kind            string   `json:"kind,omitempty"`
	TargetID        string   `json:"target_id,omitempty"`
	Op              string   `json:"op"`
	ProjectID       string   `json:"project_id,omitempty"`
	CompanyID       string   `json:"company_id,omitempty"`
	TaskID          string   `json:"task_id,omitempty"`
	AccountID       string   `json:"account_id,omitempty"`
	Cursor          string   `json:"cursor,omitempty"`
	IfRevision      string   `json:"if_revision,omitempty"`
	Title           string   `json:"title,omitempty"`
	Description     string   `json:"description,omitempty"`
	Status          int      `json:"status,omitempty"`
	Urgent          bool     `json:"urgent,omitempty"`
	Tags            []string `json:"tags,omitempty"`
	UrgentOnly      bool     `json:"urgent_only,omitempty"`
	AccountRevision string   `json:"account_revision,omitempty"`
	Requester       string   `json:"requester,omitempty"`
	ServiceKey      string   `json:"service_key,omitempty"`
}

type CustomerProject struct {
	ID          string `json:"id"`
	CompanyID   string `json:"company_id"`
	Title       string `json:"title"`
	OpenCount   int64  `json:"open_count"`
	ActiveCount int64  `json:"active_count"`
	DoneCount   int64  `json:"done_count"`
}

type CustomerProjectTask struct {
	GroupID     string   `json:"group_id"`
	Assignee    string   `json:"assignee"`
	DueDate     string   `json:"due_date"`
	ID          string   `json:"id"`
	Revision    string   `json:"revision"`
	Title       string   `json:"title"`
	Description string   `json:"description"`
	Status      int      `json:"status"`
	Urgent      bool     `json:"urgent"`
	Tags        []string `json:"tags"`
}

type CustomerProjectPerson struct {
	Key  string `json:"key"`
	Name string `json:"name"`
}

type CustomerProjectResponse struct {
	Groups        []CustomerProjectGroup   `json:"groups,omitempty"`
	Work          []CustomerProjectWork    `json:"work,omitempty"`
	People        []CustomerProjectPerson  `json:"people,omitempty"`
	ProjectTitle  string                   `json:"project_title,omitempty"`
	Files         []CustomerProjectFile    `json:"files,omitempty"`
	Links         []CustomerProjectLink    `json:"links,omitempty"`
	Comments      []CustomerProjectComment `json:"comments,omitempty"`
	Status        string                   `json:"status"`
	ID            string                   `json:"id,omitempty"`
	Cursor        string                   `json:"cursor,omitempty"`
	Projects      []CustomerProject        `json:"projects,omitempty"`
	Tasks         []CustomerProjectTask    `json:"tasks,omitempty"`
	CorrelationID uint32                   `json:"-"`
}

type CustomerProjectComment struct {
	ID     string `json:"id"`
	Author string `json:"author"`
	Body   string `json:"body"`
}

type CustomerProjectGroup struct {
	ID          string `json:"id"`
	Title       string `json:"title"`
	OpenCount   int64  `json:"open_count"`
	ActiveCount int64  `json:"active_count"`
	DoneCount   int64  `json:"done_count"`
}

type CustomerProjectWork struct {
	ProjectID    string `json:"project_id"`
	ProjectTitle string `json:"project_title"`
	ID           string `json:"id"`
	Title        string `json:"title"`
	DueDate      string `json:"due_date"`
	Person       string `json:"person"`
	LastComment  string `json:"last_comment"`
	Urgent       bool   `json:"urgent"`
	Done         bool   `json:"done"`
	Mine         bool   `json:"mine"`
}

type CustomerProjectFile struct {
	FileID   string `json:"file_id"`
	Filename string `json:"filename"`
	Size     int64  `json:"size"`
}

type CustomerProjectLink struct {
	Assignee  string `json:"assignee,omitempty"`
	Kind      string `json:"kind"`
	ID        string `json:"id"`
	Title     string `json:"title"`
	Status    string `json:"status"`
	Direct    bool   `json:"direct"`
	TaskCount int64  `json:"task_count"`
}

func EncodeCustomerProjectRequest(q CustomerProjectRequest, correlation uint32) ([]byte, error) {
	var buf bytes.Buffer
	encoder := json.NewEncoder(&buf)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(q); err != nil {
		return nil, err
	}
	payload := bytes.TrimSuffix(buf.Bytes(), []byte{'\n'})
	if len(payload) > 16384 {
		return nil, errors.New("invalid customer project request size")
	}
	frame := binary.BigEndian.AppendUint16(nil, C_CustomerProject)
	frame = append(frame, payload...)
	return binary.BigEndian.AppendUint32(frame, correlation), nil
}

// DecodeCustomerProjectResponse accepts a response body without its opcode.
func DecodeCustomerProjectResponse(body []byte) (*CustomerProjectResponse, error) {
	var r CustomerProjectResponse
	if len(body) < 6 || json.Unmarshal(body[4:], &r) != nil || r.Status == "" {
		return nil, errors.New("invalid customer project response")
	}
	for _, t := range r.Tasks {
		if t.ID == "" || t.Revision == "" || t.Status < 0 || t.Status > 2 {
			return nil, errors.New("invalid customer project task")
		}
	}
	r.CorrelationID = binary.BigEndian.Uint32(body)
	return &r, nil
}
