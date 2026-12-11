package main

import (
	"fmt"
	"strings"

	"github.com/heavyhorst/nrc/cli/pkg/conn"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	protocol "github.com/heavyhorst/nrc/protocol-go"
	"github.com/spf13/cobra"
)

func readTechnicalHistory(s *conn.Session, kind byte, entity, before uint64, limit int) (*protocol.HistoryPage, error) {
	q := protocol.ListHistoryRequest{Kind: kind, EntityID: entity, Before: before, Limit: limit, CorrelationID: historyCorrelation}
	body, err := protocol.EncodeListHistory(q)
	if err != nil {
		return nil, &conn.InvalidArgumentError{Err: err}
	}
	m, err := s.SendAndRecv(&protocol.Message{Opcode: protocol.C_ListHistory, Data: body})
	if err != nil {
		return nil, err
	}
	if m.Opcode != protocol.S_HistoryPage {
		return nil, fmt.Errorf("invalid technical history response opcode/length/correlation")
	}
	page, err := q.DecodePage(m.Data)
	if err != nil {
		return nil, err
	}
	if page.Error != "" {
		return nil, &conn.ServerError{Message: page.Error, OriginOpcode: protocol.C_ListHistory, CorrelationID: page.CorrelationID}
	}
	return page, nil
}

var historyCmd = &cobra.Command{Use: "history", Short: "Read canonical technical change history (not AI summaries)"}

func init() {
	list := &cobra.Command{
		Use: "list", Short: "Read one page of technical history, newest first", Args: cobra.NoArgs,
		Run: func(cmd *cobra.Command, args []string) {
			kindName, _ := cmd.Flags().GetString("kind")
			entityText, _ := cmd.Flags().GetString("id")
			beforeText, _ := cmd.Flags().GetString("before")
			limit, _ := cmd.Flags().GetInt("limit")
			kinds := map[string]byte{"all": 0, "task": 1, "asset": 2, "edge": 3}
			kind, ok := kinds[kindName]
			if !ok {
				conn.FatalInvalid("--kind must be all, task, asset or edge (notes are assets)")
				return
			}
			entity, err := historyDecimal(entityText, kind != 0)
			if err != nil {
				conn.Fail(err)
				return
			}
			before, err := historyDecimal(beforeText, false)
			if err != nil {
				conn.Fail(err)
				return
			}
			if (kind == 0 && entity != 0) || limit < 1 || limit > 100 {
				conn.FatalInvalid("--limit must be 1..100; --id requires --kind task, asset or edge")
				return
			}
			s, err := conn.Dial("")
			if err != nil {
				conn.Fail(err)
				return
			}
			defer s.Close()
			page, err := readTechnicalHistory(s, kind, entity, before, limit)
			if err != nil {
				conn.Fail(err)
				return
			}
			if useJSONOutput(cmd) {
				output.OutputJSON(page)
				return
			}
			for _, e := range page.Events {
				fmt.Printf("%s  %s  %s  %s:%s  %s  %s  fields=%s\n", e.ID, e.Timestamp, e.ActorName, e.EntityType, e.EntityID, e.EntityLabel, e.Action, strings.Join(e.Fields, ","))
			}
			fmt.Printf("Technical events: %d  nextBefore=%s (0=end)\n", len(page.Events), page.NextBefore)
		},
	}
	list.Flags().String("kind", "all", "Entity kind: all, task, asset (including notes), edge")
	list.Flags().String("id", "0", "Entity ID; required when kind is not all; related edge events are included")
	list.Flags().String("before", "0", "Exclusive descending event ID cursor; 0 starts at newest")
	list.Flags().Int("limit", 50, "Maximum events in one page (1..100)")
	historyCmd.AddCommand(list)
	rootCmd.AddCommand(historyCmd)
}
