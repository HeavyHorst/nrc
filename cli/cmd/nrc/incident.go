package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"text/tabwriter"

	"github.com/heavyhorst/nrc/cli/pkg/conn"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	p "github.com/heavyhorst/nrc/protocol-go"
	"github.com/spf13/cobra"
)

type incidentRecord struct {
	ID             uint64 `json:"id"`
	Revision       string `json:"revision,omitempty"`
	Title          string `json:"title"`
	MonitorID      string `json:"monitor_id"`
	InstanceID     string `json:"instance_id"`
	Episode        string `json:"episode"`
	Status         string `json:"status"`
	OpenedAt       string `json:"opened_at"`
	ClosedAt       string `json:"closed_at"`
	AcknowledgedBy string `json:"acknowledged_by"`
	AcknowledgedAt string `json:"acknowledged_at"`
	AssignedTo     string `json:"assigned_to"`
}

func incidentRecordFrom(a p.Asset) (incidentRecord, error) {
	var r incidentRecord
	err := json.Unmarshal([]byte(a.Preview), &r)
	r.ID, r.Revision = a.AssetID, strconv.FormatInt(a.UpdatedAt, 10)
	return r, err
}

func newIncidentCommand() *cobra.Command {
	c := &cobra.Command{Use: "incident", Short: "Inspect, acknowledge and assign automatically created incidents"}
	c.Long = "Incidents are created and recovered by monitoring. Acknowledgment records human awareness; assignment records responsibility. Neither changes the technical status."
	get := &cobra.Command{Use: "get <id>", Short: "Show an incident and its current revision", Args: cobra.ExactArgs(1)}
	get.Run = customerRun(func(cmd *cobra.Command, args []string, s *conn.Session) error {
		id, err := customerID(args[0])
		if err != nil {
			return err
		}
		a, err := customerAsset(s, id, p.AssetTypeIncident)
		if err != nil {
			return err
		}
		r, err := incidentRecordFrom(a)
		if err != nil {
			return err
		}
		if useJSONOutput(cmd) {
			output.OutputJSON(r)
		} else {
			b, err := json.MarshalIndent(r, "", "  ")
			if err != nil {
				return err
			}
			fmt.Println(string(b))
		}
		return nil
	})
	list := &cobra.Command{Use: "list", Short: "List incident history (firing first, then newest opening)", Args: cobra.NoArgs}
	list.Long = "List incident history, including closed incidents, or use --open for current episodes. Pages are live, not a snapshot. Lists do not include a total count or revisions; use incident get <id> for the current revision."
	list.Flags().Bool("open", false, "List only open incidents, ordered by instance ID")
	list.Flags().Int("limit", 50, "Page size, 1–250")
	list.Flags().String("cursor", "", "Resume from next_cursor with the same --open setting")
	list.Run = customerRun(func(cmd *cobra.Command, _ []string, s *conn.Session) error {
		limit, _ := cmd.Flags().GetInt("limit")
		open, _ := cmd.Flags().GetBool("open")
		cursor, _ := cmd.Flags().GetString("cursor")
		entries, next, err := listIncidentRecords(open, limit, cursor, s.SendAndRecv)
		if err != nil {
			return err
		}
		if useJSONOutput(cmd) {
			output.OutputJSON(map[string]any{"entries": entries, "has_more": next != "", "next_cursor": next})
		} else {
			w := tabwriter.NewWriter(os.Stdout, 0, 4, 2, ' ', 0)
			fmt.Fprintln(w, "ID\tSTATUS\tACKNOWLEDGED BY\tASSIGNED TO\tTITLE")
			for _, r := range entries {
				fmt.Fprintf(w, "%d\t%s\t%s\t%s\t%s\n", r.ID, r.Status, r.AcknowledgedBy, r.AssignedTo, r.Title)
			}
			w.Flush()
			if next != "" {
				fmt.Println("Next cursor:", next)
			}
		}
		return nil
	})
	c.AddCommand(get, list, incidentActionCommand(false), incidentActionCommand(true))
	return c
}

type incidentCursor struct {
	id       uint64
	opened   int64
	priority uint8
}

func parseIncidentCursor(raw string, open bool) (incidentCursor, error) {
	if raw == "" {
		return incidentCursor{}, nil
	}
	parts := strings.Split(raw, ":")
	id, idErr := strconv.ParseUint(parts[len(parts)-1], 10, 64)
	if idErr == nil && id != 0 {
		if open && len(parts) == 2 && parts[0] == "open" {
			return incidentCursor{id: id}, nil
		}
		if !open && len(parts) == 4 && parts[0] == "history" {
			priority, pErr := strconv.ParseUint(parts[1], 10, 1)
			opened, tErr := strconv.ParseUint(parts[2], 10, 63)
			if pErr == nil && tErr == nil && opened != 0 {
				return incidentCursor{id, int64(opened), uint8(priority)}, nil
			}
		}
	}
	return incidentCursor{}, &conn.InvalidArgumentError{Err: fmt.Errorf("invalid incident cursor or different --open setting")}
}

func listIncidentRecords(open bool, limit int, raw string, exchange func(*p.Message) (*p.Message, error)) ([]incidentRecord, string, error) {
	if limit < 1 || limit > 250 {
		return nil, "", &conn.InvalidArgumentError{Err: fmt.Errorf("--limit must be 1–250")}
	}
	cursor, err := parseIncidentCursor(raw, open)
	if err != nil {
		return nil, "", err
	}
	entries := make([]incidentRecord, 0, limit)
	for len(entries) < limit {
		size := uint8(min(limit-len(entries), p.MaxIncidentPageSize))
		var wire []byte
		request, response, decode := p.C_ListIncidents, p.S_IncidentPage, p.DecodeIncidentPage
		if open {
			request, response, decode = p.C_ListOpenIncidents, p.S_OpenIncidentPage, p.DecodeOpenIncidentPage
			wire, err = p.EncodeListOpenIncidents(p.ListOpenIncidentsRequest{CursorID: cursor.id, Limit: size})
		} else {
			wire, err = p.EncodeListIncidents(p.ListIncidentsRequest{CursorID: cursor.id, CursorOpenedAt: cursor.opened, CursorPriority: cursor.priority, Limit: size})
		}
		if err != nil {
			return nil, "", err
		}
		msg, err := exchange(&p.Message{Opcode: request, Data: wire[2:]})
		if err != nil {
			return nil, "", err
		}
		if msg.Opcode != response {
			return nil, "", fmt.Errorf("unexpected incident page response: %d", msg.Opcode)
		}
		page, err := decode(msg.Data)
		if err != nil {
			return nil, "", err
		}
		if page.CorrelationID != 0 || len(page.Rows) > int(size) {
			return nil, "", fmt.Errorf("incident page does not match request")
		}
		next := incidentCursor{page.CursorID, page.CursorOpenedAt, page.CursorPriority}
		if len(page.Rows) > 0 && cursor.id != 0 {
			advanced := next.id > cursor.id
			if !open {
				advanced = cmp.Or(cmp.Compare(next.priority, cursor.priority), cmp.Compare(next.opened, cursor.opened), cmp.Compare(next.id, cursor.id)) < 0
			}
			if !advanced {
				return nil, "", fmt.Errorf("incident page cursor did not advance")
			}
		}
		for _, row := range page.Rows {
			var r *incidentRecord
			if err := json.Unmarshal([]byte(row.Preview), &r); err != nil || r == nil {
				return nil, "", fmt.Errorf("invalid preview for incident %d", row.ID)
			}
			r.ID, r.Revision = row.ID, ""
			entries = append(entries, *r)
		}
		if !page.HasMore {
			return entries, "", nil
		}
		cursor = next
	}
	if open {
		return entries, fmt.Sprintf("open:%d", cursor.id), nil
	}
	return entries, fmt.Sprintf("history:%d:%d:%d", cursor.priority, cursor.opened, cursor.id), nil
}

func incidentActionCommand(assign bool) *cobra.Command {
	c := &cobra.Command{Use: "ack <id>", Short: "Acknowledge an incident without resolving it", Args: cobra.ExactArgs(1), Annotations: map[string]string{"mutation": "true"}}
	if assign {
		c.Use, c.Short, c.Args = "assign <id> [assignee]", "Assign responsibility, or clear it with --clear", cobra.RangeArgs(1, 2)
		c.Flags().Bool("clear", false, "Remove the assignment")
	}
	c.Run = customerRun(func(cmd *cobra.Command, args []string, s *conn.Session) error {
		id, err := customerID(args[0])
		if err != nil {
			return err
		}
		action, assignee := p.AcknowledgeIncident, ""
		if assign {
			clear, _ := cmd.Flags().GetBool("clear")
			if clear && len(args) != 1 || !clear && (len(args) != 2 || args[1] == "") {
				return &conn.InvalidArgumentError{Err: fmt.Errorf("provide an assignee or --clear, not both")}
			}
			action = p.AssignIncident
			if !clear {
				assignee = args[1]
			}
		}
		a, err := customerAsset(s, id, p.AssetTypeIncident)
		if err != nil {
			return err
		}
		wire, err := p.EncodeActOnIncident(p.ActOnIncident{IncidentID: id, Revision: a.UpdatedAt, Action: action, Assignee: assignee})
		if err != nil {
			return &conn.InvalidArgumentError{Err: err}
		}
		resp, err := s.SendAndRecv(&p.Message{Opcode: p.C_ActOnIncident, Data: wire[2:]})
		if err != nil {
			var serverError *conn.ServerError
			if errors.As(err, &serverError) {
				return err
			}
			// A fresh CLI invocation reads a new revision, so it is not a replay.
			return &conn.CommandError{Err: fmt.Errorf("incident action outcome unconfirmed; inspect the incident before retrying: %w", err)}
		}
		if resp.Opcode != p.S_IncidentActionApplied {
			return fmt.Errorf("unexpected incident action response: %d", resp.Opcode)
		}
		receipt, err := p.DecodeIncidentActionApplied(resp.Data)
		if err != nil {
			return err
		}
		if receipt.IncidentID != id || receipt.CorrelationID != 0 {
			return fmt.Errorf("incident action receipt does not match request")
		}
		if useJSONOutput(cmd) {
			output.OutputJSON(map[string]any{"id": id, "revision": strconv.FormatInt(receipt.Revision, 10), "replayed": receipt.Replayed})
		} else {
			fmt.Printf("Incident %d updated (revision %d); technical status unchanged.\n", id, receipt.Revision)
		}
		return nil
	})
	return c
}

func init() { rootCmd.AddCommand(newIncidentCommand()) }
