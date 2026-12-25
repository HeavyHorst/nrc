package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/heavyhorst/nrc/cli/pkg/conn"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	"github.com/heavyhorst/nrc/cli/pkg/upload"
	protocol "github.com/heavyhorst/nrc/protocol-go"
	"github.com/spf13/cobra"
)

const recoveryHelp = "Save this write before uploading or sending; resume explicitly with nrc recovery retry"

type recoveryKey struct{}

type pendingWrite struct {
	Scope     string
	ID        [16]byte
	Resource  string
	Request   protocol.Message
	Revision  int64
	Uploads   []upload.Pending
	Confirmed []upload.Pending
}

func recoverable(cmd *cobra.Command) bool {
	enabled, _ := cmd.Flags().GetBool("recoverable")
	return enabled
}

// Delay network I/O until the original snapshot and all file identities can be
// saved together. A retry never re-runs the command or fetches a new revision.
func commandFiles(cmd *cobra.Command, s *conn.Session, paths []string) ([]protocol.Attachment, error) {
	if !recoverable(cmd) {
		return upload.UploadFiles(paths, s.Config.GetProxyURL(), s.Config.WorkspaceID)
	}
	if len(paths) > upload.MaxAttachmentsCmd {
		return nil, fmt.Errorf("too many files")
	}
	files := make([]upload.Pending, len(paths))
	attachments := make([]protocol.Attachment, len(paths))
	for i, path := range paths {
		p, err := upload.Prepare(path)
		if err != nil {
			return nil, err
		}
		files[i], attachments[i] = p, p.Attachment
	}
	cmd.SetContext(context.WithValue(cmd.Context(), recoveryKey{}, files))
	return attachments, nil
}

func recoveryDir(s *conn.Session) (string, error) {
	principal := s.Client.RecoveryScope()
	if principal == "" {
		return "", fmt.Errorf("missing recovery identity on WebSocket upgrade; use an updated NRC proxy")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	scope, err := json.Marshal([]string{s.Config.Server, s.Config.WorkspaceID, s.Config.GetProxyURL(), principal})
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".config", "nrc", "recovery-v1", fmt.Sprintf("%x", sha256.Sum256(scope))), nil
}

func lockJournal(dir string) (*os.File, error) {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	if err = lockRecovery(f); err != nil {
		f.Close()
		return nil, fmt.Errorf("cannot lock recovery journal: %w", err)
	}
	// A killed process can leave an unpublished replacement behind.
	entries, err := os.ReadDir(dir)
	if err == nil {
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), ".saving-") {
				if err = os.Remove(filepath.Join(dir, e.Name())); err != nil {
					break
				}
			}
		}
	}
	if err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

func syncJournal(dir string) error {
	if runtime.GOOS == "windows" {
		return nil
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

func savePending(path string, p *pendingWrite) error {
	data, err := json.Marshal(p)
	if err != nil {
		return err
	}
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".saving-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	sum := sha256.Sum256(data)
	if _, err = f.Write(append(sum[:], data...)); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return err
	}
	return syncJournal(dir)
}

func readPending(path string) (*pendingWrite, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var p pendingWrite
	if len(data) <= 32 || sha256.Sum256(data[32:]) != [32]byte(data[:32]) || json.Unmarshal(data[32:], &p) != nil ||
		p.Scope != filepath.Base(filepath.Dir(path)) || fmt.Sprintf("%x.pending", p.ID) != filepath.Base(path) {
		return nil, fmt.Errorf("invalid recovery entry")
	}
	return &p, nil
}

func (p *pendingWrite) validate() error {
	b := p.Request.Data
	if len(b) < 16 || len(b) > protocol.MaxProtocolPayloadSize-2 || binary.BigEndian.Uint64(b) != protocol.WorkspaceDataConvID || p.ID == [16]byte{} {
		return fmt.Errorf("invalid recovery request")
	}
	switch p.Request.Opcode {
	case protocol.C_CreateTask:
		if p.Revision != 0 || !bytes.HasSuffix(b, p.ID[:]) {
			return fmt.Errorf("invalid task creation identity")
		}
	case protocol.C_CreateAsset:
		if p.Revision != 0 && (len(b) < 28 || binary.BigEndian.Uint16(b[8:]) != protocol.AssetTypeTicketEntry ||
			binary.BigEndian.Uint16(b[10:]) != protocol.ParentTypeAsset || binary.BigEndian.Uint64(b[len(b)-8:]) != uint64(p.Revision)) {
			return fmt.Errorf("unexpected creation guard")
		}
		_, err := protocol.EncodeOperation(p.Request.Opcode, b, p.ID)
		return err
	case protocol.C_UpdateTask, protocol.C_UpdateAsset:
		_, err := protocol.EncodeGuardedOperation(p.Request.Opcode, b, p.ID, p.Revision)
		return err
	default:
		return fmt.Errorf("unsupported recovery request")
	}
	return nil
}

func (p *pendingWrite) confirmed(resp *protocol.Message) (uint64, error) {
	var correlation uint32
	if p.Resource == "file" {
		correlation = 1
	}
	if resp.Opcode == protocol.S_OperationReplay {
		r, err := protocol.DecodeOperationReplay(resp.Data)
		if err == nil && r.Opcode == p.Request.Opcode && r.EntityID != 0 && r.CorrelationID == correlation {
			return r.EntityID, nil
		}
		return 0, fmt.Errorf("invalid replay")
	}
	b := p.Request.Data
	switch p.Request.Opcode {
	case protocol.C_CreateTask:
		r, err := protocol.DecodeTaskCreated(resp.Data)
		if resp.Opcode == protocol.S_TaskCreated && err == nil && r.Task.ID != 0 && r.Task.ConvID == protocol.WorkspaceDataConvID && r.CorrelationID == 0 {
			return r.Task.ID, nil
		}
	case protocol.C_UpdateTask:
		r, err := protocol.DecodeTaskUpdated(resp.Data)
		if resp.Opcode == protocol.S_TaskUpdated && err == nil && r.Task.ID == binary.BigEndian.Uint64(b[8:]) && r.Task.ConvID == protocol.WorkspaceDataConvID && r.CorrelationID == 0 {
			return r.Task.ID, nil
		}
	case protocol.C_CreateAsset:
		return assetCreateAckID(resp, binary.BigEndian.Uint16(b[8:]), protocol.WorkspaceDataConvID, correlation)
	case protocol.C_UpdateAsset:
		// Session.exchange checks the full asset, target and correlation.
		if resp.Opcode == protocol.S_AssetUpdated {
			return binary.BigEndian.Uint64(b[8:]), nil
		}
	}
	return 0, fmt.Errorf("write confirmation mismatch")
}

// A deleted target or a strictly newer revision cannot accept the original
// guard. The server can still return its receipt without restoring a dead blob.
func (p *pendingWrite) obsolete(s *conn.Session) (bool, error) {
	id := binary.BigEndian.Uint64(p.Request.Data[8:])
	switch p.Request.Opcode {
	case protocol.C_UpdateTask:
		r, err := s.SendAndRecv(&protocol.Message{Opcode: protocol.C_GetTask, Data: protocol.EncodeGetTask(0, id, 0)})
		if err != nil {
			return false, err
		}
		if r.Opcode != protocol.S_TaskFull {
			return false, fmt.Errorf("unexpected task response")
		}
		full, err := protocol.DecodeTaskFull(r.Data)
		if full == nil || full.ConvID != 0 || full.CorrelationID != 0 {
			return false, fmt.Errorf("invalid task response")
		}
		if err != nil {
			if full.Task == nil && full.ErrorMessage == "Task not found" {
				return true, nil
			}
			return false, err
		}
		return full.Task != nil && full.Task.ID == id && full.Task.ConvID == 0 && full.Task.UpdatedAt > p.Revision, nil
	case protocol.C_UpdateAsset, protocol.C_CreateAsset:
		if p.Request.Opcode == protocol.C_CreateAsset {
			if p.Revision == 0 {
				return false, nil
			}
			// Public replies guard the parent inside the create body.
			id = binary.BigEndian.Uint64(p.Request.Data[12:])
		}
		a, err := fetchAsset(s, id)
		var refusal *conn.ServerError
		if errors.As(err, &refusal) && refusal.OriginOpcode == protocol.C_GetAsset && refusal.CorrelationID == 0 && refusal.Message == "Asset not found" {
			return true, nil
		}
		return a.AssetID == id && a.ConvID == 0 && a.UpdatedAt > p.Revision, err
	}
	return false, nil
}

func (p *pendingWrite) restoreUploads(s *conn.Session) error {
	proxy := s.Config.GetProxyURL()
	for _, file := range p.Confirmed {
		ok, err := file.Available(proxy)
		if err != nil {
			return err
		}
		if ok {
			continue
		}
		if stale, err := p.obsolete(s); err != nil || stale {
			return err
		}
		if err := file.Publish(proxy, s.Config.WorkspaceID, s.Client.RecoveryScope()); err != nil {
			return fmt.Errorf("saved upload missing, restore original source: %w", err)
		}
	}
	return nil
}

func runPending(s *conn.Session, id [16]byte, fresh *pendingWrite, discard bool) (*protocol.Message, uint64, string, error) {
	dir, err := recoveryDir(s)
	if err != nil {
		return nil, 0, "", err
	}
	lock, err := lockJournal(dir)
	if err != nil {
		return nil, 0, "", err
	}
	defer lock.Close()
	path := filepath.Join(dir, fmt.Sprintf("%x.pending", id))
	if discard {
		if err = os.Remove(path); err != nil {
			return nil, 0, "", err
		}
		return nil, 0, "", syncJournal(dir)
	}
	p := fresh
	if p != nil {
		if _, err = os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
			return nil, 0, "", fmt.Errorf("cannot create journal entry; check recovery list before retrying")
		}
		p.Scope = filepath.Base(dir)
	} else {
		p, err = readPending(path)
		if errors.Is(err, os.ErrNotExist) {
			return nil, 0, "", fmt.Errorf("no pending operation in this recovery scope; check the account, workspace and whether a restore occurred")
		}
		if err != nil {
			return nil, 0, "", err
		}
	}
	if err = p.validate(); err != nil {
		return nil, 0, "", err
	}
	if fresh != nil {
		if err = savePending(path, p); err != nil {
			return nil, 0, "", err
		}
	} else if err = p.restoreUploads(s); err != nil {
		return nil, 0, "", err
	}
	for len(p.Uploads) > 0 {
		if err = p.Uploads[0].Publish(s.Config.GetProxyURL(), s.Config.WorkspaceID, s.Client.RecoveryScope()); err != nil {
			return nil, 0, "", err
		}
		p.Confirmed = append(p.Confirmed, p.Uploads[0])
		p.Uploads = p.Uploads[1:]
		if err = savePending(path, p); err != nil {
			return nil, 0, "", err
		}
	}
	var resp *protocol.Message
	if p.Revision != 0 && p.Request.Opcode != protocol.C_CreateAsset {
		resp, err = s.SendGuardedOperation(&p.Request, id, p.Revision)
	} else {
		resp, err = s.SendWithOperationID(&p.Request, id)
	}
	if err != nil {
		return nil, 0, "", err
	}
	entity, err := p.confirmed(resp)
	if err != nil {
		return nil, 0, "", err
	}
	if err = os.Remove(path); err == nil {
		err = syncJournal(dir)
	}
	if err != nil {
		return nil, 0, "", fmt.Errorf("write committed for %d; local cleanup failed: %w", entity, err)
	}
	return resp, entity, p.Resource, nil
}

func startPending(cmd *cobra.Command, s *conn.Session, msg *protocol.Message, id [16]byte, stamp *int64) *protocol.Message {
	files, _ := cmd.Context().Value(recoveryKey{}).([]upload.Pending)
	p := &pendingWrite{ID: id, Request: *msg, Resource: cmd.Parent().Name(), Uploads: files}
	if msg.Opcode == protocol.C_CreateAsset && len(msg.Data) >= 10 {
		p.Resource = assetTypeName(binary.BigEndian.Uint16(msg.Data[8:]))
	}
	if stamp != nil {
		p.Revision = *stamp
	}
	resp, _, _, err := runPending(s, id, p, false)
	if err != nil {
		output.Error("recovery_failed", fmt.Sprintf("Operation %x: %v; check nrc recovery list", id, err), false)
	}
	return resp
}

func listPending(s *conn.Session) error {
	dir, err := recoveryDir(s)
	if err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	rows := []map[string]any{}
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".pending") {
			continue
		}
		p, err := readPending(filepath.Join(dir, e.Name()))
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			rows = append(rows, map[string]any{"operation_id": strings.TrimSuffix(e.Name(), ".pending"), "error": "unreadable recovery entry"})
			continue
		}
		rows = append(rows, map[string]any{"operation_id": fmt.Sprintf("%x", p.ID), "resource": p.Resource, "opcode": p.Request.Opcode, "uploads_remaining": len(p.Uploads)})
	}
	output.OutputJSON(rows)
	return nil
}

func init() {
	group := &cobra.Command{Use: "recovery", Short: "Manage pending writes for this server, workspace and account"}
	rootCmd.AddCommand(group)
	for _, action := range []string{"list", "retry", "discard"} {
		c := &cobra.Command{Use: action, Args: cobra.NoArgs, Short: "List pending operations"}
		if action != "list" {
			c.Use += " <operation-id>"
			c.Args = cobra.ExactArgs(1)
			c.Annotations = map[string]string{"mutation": "true"}
			c.Short = "Retry the original write without refreshing its revision"
			if action == "discard" {
				c.Short = "Forget the local entry without undoing a server commit"
			}
		}
		c.Run = func(cmd *cobra.Command, args []string) {
			var id [16]byte
			var err error
			if action != "list" {
				id, err = conn.OperationID(&args[0])
				if err != nil {
					conn.FatalInvalid("%v", err)
				}
			}
			s, err := conn.Dial("")
			if err != nil {
				conn.Fail(err)
			}
			defer s.Close()
			if action == "list" {
				if err = listPending(s); err != nil {
					output.Error("recovery_failed", err.Error(), false)
				}
				return
			}
			resp, entity, resource, err := runPending(s, id, nil, action == "discard")
			if err != nil {
				output.Error("recovery_failed", err.Error(), false)
			}
			if action == "discard" {
				output.Mutation("discarded", "recovery", 0, "Local entry discarded", nil, map[string]string{"operation_id": fmt.Sprintf("%x", id)})
				return
			}
			// Task creation returns the original TaskCreated on both paths.
			details := map[string]any{"operation_id": fmt.Sprintf("%x", id)}
			if resp.Opcode != protocol.S_TaskCreated {
				details["replayed"] = resp.Opcode == protocol.S_OperationReplay
			}
			output.Mutation("committed", resource, entity, fmt.Sprintf("Committed: %d", entity), nil, details)
		}
		group.AddCommand(c)
	}
}
