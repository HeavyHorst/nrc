package protocol

import (
	"encoding/json"
	"fmt"
	"reflect"
	"testing"
)

func checkOdinPage[T any](t *testing.T, opcode uint16, decode func([]byte) (*T, error), want T) {
	t.Helper()
	t.Run(fmt.Sprintf("%T", want), func(t *testing.T) {
		got, err := decode(odinWireBody(t, opcode))
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got, &want) {
			t.Errorf("decoded %#v; want %#v", got, &want)
		}
	})
}

func TestOdinWirePages(t *testing.T) {
	const conv = 0x0102030405060708
	checkOdinPage(t, S_OperationReplay, DecodeOperationReplay, OperationReplay{Opcode: 41, EntityID: 0xf123456789abcdef, CorrelationID: 0x89abcdef})
	checkOdinPage(t, S_TaskProjects, DecodeTaskProjects, TaskProjects{ConvID: 1<<53 + 17, Projects: []string{"Größe/0", "Z"}, HasMore: true, CorrelationID: 0xef010203})
	for i, tc := range []struct {
		op     uint16
		decode func([]byte) (*StringList, error)
	}{{S_TaskAssignees, DecodeTaskAssignees}, {S_SliceOwners, DecodeSliceOwners}, {S_TicketAssignees, DecodeTicketAssignees}, {S_CalendarPeople, DecodeCalendarPeople}} {
		checkOdinPage(t, tc.op, tc.decode, StringList{ConvID: 1<<53 + 17, Values: []string{fmt.Sprintf("Größe/%d", i+1), "Z"}, HasMore: i%2 == 1, CorrelationID: 0xef010204 + uint32(i)})
	}
	checkOdinPage(t, S_TransactionResult, DecodeTransactionResult, TransactionResult{CorrelationID: 0xa0123401, FailedOperation: 0xffff, Results: []TransactionOperationResult{{1, 0x1122334455667788}, {5, 751}, {2, 0}}})
	tasks := []*Task{
		{ID: 103, ConvID: conv, Title: "Gate", Status: 1, OrderIndex: 318, Assignee: "Mae", BlockedBy: 71, Attachments: []Attachment{}},
		{ID: 218, ConvID: conv, Title: "Verify café", Description: "second", Status: 2, Priority: 3, Color: 5, Project: "tools", DueAt: 9876543210, BlockedBy: 71, Attachments: []Attachment{}},
	}
	checkOdinPage(t, S_TaskQueryPage, DecodeTaskQueryPage, TaskQueryPage{ConvID: conv, Success: true, Tasks: tasks, HasMore: true, NextCursor: TaskQueryCursor{Number: -1543, Text: "Verify café", TaskID: 218}, TotalCount: 913, CorrelationID: 0xa0123402})
	checkOdinPage(t, S_TaskDependentsPage, DecodeTaskDependentsPage, TaskDependentsPage{ConvID: conv, TaskID: 71, Success: true, Tasks: tasks, NextTaskID: 218, CorrelationID: 0xa0123403})
	checkOdinPage(t, S_CalendarPage, DecodeCalendarPage, CalendarPage{Rows: []CalendarRow{
		{ID: 103, At: 1357, Blocked: true, Title: "Gate", Assignee: "Mae"},
		{Kind: 3, ID: 401, At: 2910, Title: "Review", Project: "release", ActualStartAt: 2800, EndAt: 3100, OccurrenceAt: 2550},
	}, HasMore: true, Cursor: CalendarCursor{At: 2910, Kind: 3, ID: 401}, CorrelationID: 0xa0123404})

	checkOdinPage(t, S_WorkspaceOverview, DecodeWorkspaceOverview, WorkspaceOverview{
		ConvID: conv, Success: true, SampledAt: 12345678901, StatusCounts: [4]uint32{101, 204, 309, 418}, AssignedTasks: 721, UnassignedTasks: 311, OpenSlices: 54,
		SizeBuckets: [5]uint32{13, 11, 9, 7, 14}, BlockedBuckets: [3]uint32{15, 16, 23}, AgeBuckets: [5]uint32{10, 8, 12, 18, 6}, CorrelationID: 0xa0123405,
	})

	edges := []Edge{
		{EdgeID: 751, ConvID: conv, SourceType: 2, SourceID: 103, TargetType: 1, TargetID: 401, Relation: 3, CreatedAt: 437, CreatedBy: "Li"},
		{EdgeID: 802, ConvID: conv, SourceType: 1, SourceID: 401, TargetType: 2, TargetID: 218, Relation: 1, CreatedAt: 519, CreatedBy: "Helen"},
	}
	checkOdinPage(t, S_EdgeListPage, DecodeEdgeListPage, EdgeListPageResponse{ConvID: conv, TargetType: 1, TargetID: 401, HasMore: true, NextEdgeID: 802, TotalCount: 39, Edges: edges, CorrelationID: 0xa0123406})
	checkOdinPage(t, S_CustomerSearchPage, DecodeCustomerSearchPage, CustomerSearchPageResponse{ConvID: conv, HasMore: true, NextCompanyID: 811, TotalCount: 67, Assets: []Asset{
		{AssetType: 8, AssetID: 401, ConvID: conv, Owner: "Mae", Preview: "Astor", CreatedAt: 153, UpdatedAt: 614, Attachments: []Attachment{}},
		{AssetType: 8, AssetID: 811, ConvID: conv, Owner: "Li", Preview: "Dune GmbH", PayloadRawLen: 345, Attachments: []Attachment{}},
	}, CorrelationID: 0xa0123407})

	t.Run("TicketPage", func(t *testing.T) {
		page, err := DecodeTicketPage(odinWireBody(t, S_TicketPage))
		if err != nil {
			t.Fatal(err)
		}
		var metadata struct {
			HasMore bool `json:"has_more"`
			Total   int  `json:"total_count"`
			Cursor  struct{ ID, Number, Text string }
		}
		if err := json.Unmarshal(page.Metadata, &metadata); err != nil {
			t.Fatal(err)
		}
		if !metadata.HasMore || metadata.Total != 17 || metadata.Cursor.ID != "933" || metadata.Cursor.Number != "-37" || metadata.Cursor.Text != "café" {
			t.Fatalf("unexpected ticket metadata: %+v", metadata)
		}
		wantAssets := []Asset{
			{AssetType: 13, AssetID: 911, ConvID: conv, ParentType: 2, ParentID: 401, Preview: "Fix", PayloadRawLen: 5, Payload: "first", Attachments: []Attachment{}},
			{AssetType: 14, AssetID: 933, ConvID: conv, ParentType: 2, ParentID: 911, Owner: "Joe", PayloadRawLen: 7, Payload: "updated", Attachments: []Attachment{}},
		}
		if page.CorrelationID != 0xa0123408 || !page.FullContent || !reflect.DeepEqual(page.Assets, wantAssets) {
			t.Fatalf("unexpected ticket page: %+v", page)
		}
	})

	checkOdinPage(t, S_GraphRankResult, DecodeGraphRankResult, GraphRankResult{ConvID: conv, Truncated: true, Entries: []GraphRankEntry{
		{Entity: GraphRankEntity{Type: 2, ID: 218}, Score: 0.8125, Paths: []GraphRankPath{{AnchorIndex: 3, Depth: 2, EdgeIDs: []uint64{751, 802}}}},
		{Entity: GraphRankEntity{Type: 1, ID: 401}, Score: 0.375, Paths: []GraphRankPath{{AnchorIndex: 3, Depth: 1, EdgeIDs: []uint64{751}}}},
	}, Edges: []Edge{
		{EdgeID: 751, ConvID: conv, SourceType: 2, SourceID: 103, TargetType: 1, TargetID: 401, Relation: 3},
		{EdgeID: 802, ConvID: conv, SourceType: 1, SourceID: 401, TargetType: 2, TargetID: 218, Relation: 1},
	}, CorrelationID: 0xa0123409})

}
