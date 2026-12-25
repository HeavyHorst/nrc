package main

import (
	"fmt"

	"github.com/heavyhorst/nrc/cli/pkg/conn"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	protocol "github.com/heavyhorst/nrc/protocol-go"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

var version = "dev"

var rootCmd = &cobra.Command{
	Use:   "nrc",
	Short: "nrc CLI",
	Long:  "nrc CLI\n\nA command-line interface for nrc real-time collaboration.",
	PersistentPreRun: func(cmd *cobra.Command, args []string) {
		h, _ := cmd.Flags().GetBool("human")
		j, _ := cmd.Flags().GetBool("json")
		p, _ := cmd.Flags().GetBool("pretty")
		f, _ := cmd.Flags().GetString("fields")
		if err := output.Configure(h && !j, p, f); err != nil {
			output.Error("invalid_argument", err.Error(), false)
		}
		if f != "" && cmd.Annotations != nil && cmd.Annotations["mutation"] == "true" {
			output.Error("invalid_argument", "--fields is not supported for mutation commands", false)
		}
		if cmd.Flags().Changed("operation-id") {
			commandOperationID(cmd) // Validate before connecting or uploading.
		}
	},
	SilenceUsage:  true,
	SilenceErrors: true,
}

func commandOperationID(cmd *cobra.Command) [16]byte {
	var supplied *string
	if cmd.Flags().Changed("operation-id") {
		value, _ := cmd.Flags().GetString("operation-id")
		supplied = &value
	}
	id, err := conn.OperationID(supplied)
	if err != nil {
		conn.FatalInvalid("--operation-id: %v", err)
	}
	return id
}

const operationIDHelp = "32 hex digits (not all zero); reuse only for an identical write"

// sendMutation returns nil when the command has already printed its receipt.
func sendMutation(cmd *cobra.Command, s *conn.Session, msg *protocol.Message) *protocol.Message {
	return sendMutationAt(cmd, s, msg, nil)
}

func sendMutationAt(cmd *cobra.Command, s *conn.Session, msg *protocol.Message, stamp *int64) *protocol.Message {
	id := commandOperationID(cmd)
	var resp *protocol.Message
	var err error
	if recoverable(cmd) {
		resp = startPending(cmd, s, msg, id, stamp)
	} else if stamp == nil {
		resp, err = s.SendWithOperationID(msg, id)
	} else {
		resp, err = s.SendGuardedOperation(msg, id, *stamp)
	}
	if err != nil {
		// A new invocation would rebuild these writes from a different snapshot
		// or upload new files. Only a byte-identical retry can recover a receipt.
		if stamp != nil && (msg.Opcode == protocol.C_UpdateTask || cmd.Parent().Name() == "note") {
			failure := conn.Classify(err)
			if failure.Code == "connection_failed" || failure.Code == "unexpected_response" {
				output.Error(failure.Code, fmt.Sprintf("Write unconfirmed. Inspect the record and attachments before retrying: %v", err), false)
			}
		}
		conn.Fatal("Error: %v", err)
	}
	if reportReplay(resp, cmd.Parent().Name()) {
		return nil
	}
	return resp
}

func reportReplay(resp *protocol.Message, resource string) bool {
	if resp.Opcode != protocol.S_OperationReplay {
		return false
	}
	r, _ := protocol.DecodeOperationReplay(resp.Data) // Validated by Session.
	output.Mutation("committed", resource, r.EntityID, fmt.Sprintf("Already committed: %d", r.EntityID), nil, map[string]bool{"replayed": true})
	return true
}

func useJSONOutput(cmd *cobra.Command) bool {
	jsonOutput, _ := cmd.Flags().GetBool("json")
	if jsonOutput {
		return true
	}
	humanOutput, _ := cmd.Flags().GetBool("human")
	return !humanOutput
}

var versionCmd = &cobra.Command{
	Use:   "version",
	Short: "Show version",
	Run: func(cmd *cobra.Command, args []string) {
		if useJSONOutput(cmd) {
			output.OutputJSON(map[string]any{"version": version})
		} else {
			fmt.Println("nrc", version)
		}
	},
}

func capabilities() map[string]any {
	var walk func(*cobra.Command) map[string]any
	walk = func(c *cobra.Command) map[string]any {
		entry := map[string]any{"name": c.Name(), "usage": c.Use, "commands": []any{}, "flags": []any{}, "mutation": c.Annotations != nil && c.Annotations["mutation"] == "true"}
		flags := []any{}
		_ = c.InheritedFlags()
		c.Flags().VisitAll(func(f *pflag.Flag) {
			if !f.Hidden {
				flags = append(flags, map[string]any{"name": f.Name, "usage": f.Usage, "type": f.Value.Type(), "default": f.DefValue, "required": f.Annotations[cobra.BashCompOneRequiredFlag] != nil, "repeatable": f.Value.Type() == "stringSlice" || f.Value.Type() == "stringArray", "comma_separated": f.Value.Type() == "stringSlice"})
			}
		})
		entry["flags"] = flags
		children := []any{}
		for _, child := range c.Commands() {
			if !child.Hidden && child.Name() != "help" {
				children = append(children, walk(child))
			}
		}
		entry["commands"] = children
		return entry
	}
	contract := map[string]any{"default": "json", "success": "one JSON document per command", "errors": map[string]any{"stream": "stderr", "shape": map[string]any{"error": map[string]any{"code": "string", "message": "string", "retryable": "boolean"}}}, "human_precedence": "--json overrides --human", "pretty": "indents JSON documents; JSONL remains compact", "fields": "comma-separated DTO resource projection; conflicts with --human and mutations", "chat_watch": "compact JSONL events"}
	return map[string]any{"cli_version": version, "output_contract_version": "1", "output_contract": contract, "command_tree": walk(rootCmd)}
}

var capabilitiesCmd = &cobra.Command{Use: "capabilities", Short: "Describe the machine-facing CLI contract", Args: cobra.NoArgs, Run: func(cmd *cobra.Command, args []string) { output.OutputJSON(capabilities()) }}

func init() {
	rootCmd.PersistentFlags().Bool("human", false, "Output in human-readable form")
	rootCmd.PersistentFlags().Bool("json", false, "Output as JSON (compatibility alias)")
	_ = rootCmd.PersistentFlags().MarkHidden("json")
	rootCmd.PersistentFlags().Bool("pretty", false, "Indent JSON output (not JSONL streams)")
	rootCmd.PersistentFlags().String("fields", "", "Comma-separated resource fields to select")
	rootCmd.AddCommand(versionCmd, capabilitiesCmd)
	for _, command := range []*cobra.Command{taskCreateCmd, taskAttachCmd, taskUpdateCmd, noteCreateCmd, noteUpdateCmd, noteAttachCmd, noteReplaceAttachmentCmd, noteRemoveAttachmentCmd, notePatchCmd, noteRevertCmd} {
		command.Flags().Bool("recoverable", false, recoveryHelp)
	}
	batchApplyCmd.Flags().String("operation-id", "", operationIDHelp+" (--atomic only)")
	assetUpdateCmd.Flags().Bool("replace", false, "With --if-updated-at, replace instead of patching; clears attachments and any omitted payload")
	for _, command := range []*cobra.Command{taskUpdateCmd, taskMoveCmd, taskAttachCmd, taskDeleteCmd, assetUpdateCmd, assetDeleteCmd} {
		command.Flags().String("if-updated-at", "", "Require this exact updated_at (positive decimal int64)")
	}
	for _, command := range []*cobra.Command{
		taskCreateCmd, taskUpdateCmd, taskMoveCmd, taskDeleteCmd, taskAttachCmd,
		assetCreateCmd, assetUpdateCmd, assetDeleteCmd, edgeCreateCmd, edgeDeleteCmd,
		noteCreateCmd, noteUpdateCmd, noteDeleteCmd, noteAttachCmd, notePatchCmd, noteRevertCmd,
		noteReplaceAttachmentCmd, noteRemoveAttachmentCmd,
		reminderCreateCmd, reminderUpdateCmd, reminderDeleteCmd, agendaSetCmd,
		appointmentCreateCmd, appointmentUpdateCmd, appointmentDeleteCmd,
		sliceCreateCmd, sliceUpdateCmd, sliceDeleteCmd, sliceCloseCmd, sliceReopenCmd,
	} {
		command.Flags().String("operation-id", "", operationIDHelp)
		command.Annotations = map[string]string{"mutation": "true"}
	}
	for _, command := range []*cobra.Command{
		batchApplyCmd, dmStartCmd, dmLeaveCmd, chatSendCmd, configSetCmd, noteDownloadAttachmentCmd,
	} {
		command.Annotations = map[string]string{"mutation": "true"}
	}
}
