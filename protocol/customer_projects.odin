package protocol

import "core:encoding/endian"
import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"

MAX_CUSTOMER_PROJECT_REQUEST_BYTES :: 16384

Customer_Project_Request :: struct {
	group_id:                                                             string,
	start_day, end_day:                                                   string,
	assignee, due_date, file_id, filename:                                string,
	size:                                                                 i64,
	kind, target_id:                                                      string,
	op, project_id, company_id, account_id, task_id, cursor, if_revision: string,
	title, description, requester, account_revision, service_key:         string,
	status:                                                               int,
	urgent:                                                               bool,
	tags:                                                                 []string,
	urgent_only:                                                          bool,
}

Customer_Project_Row :: struct {
	id, company_id, title:                string,
	open_count, active_count, done_count: i64,
}
Customer_Project_Task :: struct {
	id, revision, title, description: string,
	status:                           int,
	urgent:                           bool,
	tags:                             []string,
	assignee, due_date:               string,
	group_id:                         string,
}
Customer_Project_Response :: struct {
	groups:             []struct {
		id, title:                            string,
		open_count, active_count, done_count: i64,
	},
	work:               []struct {
		project_id, project_title, id, title, due_date, person, last_comment: string,
		urgent, done, mine:                                                   bool,
	},
	people:             []struct {
		key, name: string,
	},
	project_title:      string,
	files:              []struct {
		file_id, filename: string,
		size:              i64,
	},
	links:              []struct {
		kind, id, title, status, assignee: string,
		direct:                  bool,
		task_count:              i64,
	},
	status, id, cursor: string,
	projects:           []Customer_Project_Row,
	tasks:              []Customer_Project_Task,
	comments:           []struct {
		id, author, body: string,
	},
}

// Returned strings and slices live in the caller's scoped arena.
parseCustomerProjectRequest :: proc(body: []byte, allocator := context.allocator) -> (q: Customer_Project_Request, correlation: u32, err: ProtocolParseError) {
	payload: []byte
	payload, correlation, err = parseChronicleEnvelope(body)
	if err != nil do return
	if len(payload) > MAX_CUSTOMER_PROJECT_REQUEST_BYTES do return {}, correlation, .ContentLengthExceedsMax
	if !utf8.valid_string(string(payload)) || strings.index_byte(string(payload), 0) >= 0 do return {}, correlation, .InvalidValue
	// Only a flat object with scalar values and a string array is needed.
	tok := json.make_tokenizer(string(payload), .JSON, true)
	depth := 0
	for {
		t, e := json.get_token(&tok)
		if t.kind == .EOF && e == .EOF do break
		if e != nil do return {}, correlation, .InvalidValue
		if depth == 0 && t.kind != .Open_Brace do return {}, correlation, .InvalidValue
		#partial switch t.kind {
		case .Open_Brace:
			if depth != 0 do return {}, correlation, .InvalidValue; depth += 1
		case .Open_Bracket:
			if depth != 1 do return {}, correlation, .InvalidValue; depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		}
	}
	if !json.is_valid(payload, .JSON, true) || json.unmarshal(payload, &q, allocator = allocator, spec = .JSON) != nil do return {}, correlation, .InvalidValue
	return
}

writeCustomerProjectResponseFrame :: proc(payload: []byte, correlation: u32, buf: []byte) -> int {
	if len(buf) < len(payload) + 6 do return 0
	endian.put_u16(buf, .Big, u16(Opcode.S_CustomerProject))
	endian.put_u32(buf[2:], .Big, correlation)
	copy(buf[6:], payload)
	return 6 + len(payload)
}
