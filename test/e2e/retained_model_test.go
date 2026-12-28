package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

// run_retained_model.py installs the two abrupt exit points in a frozen checkout.
func TestRetainedModel(t *testing.T) {
	out := os.Getenv("NRC_RETAINED_TRACE")
	if out == "" {
		t.Skip("requires the retained model runner")
	}
	for scenario := 1; scenario <= 8; scenario++ {
		t.Run(fmt.Sprint(scenario), func(t *testing.T) {
			dir := t.TempDir()
			mark := func(name string) {
				if err := os.WriteFile(filepath.Join(dir, name), nil, 0600); err != nil {
					t.Fatal(err)
				}
			}
			wait := func(name string) {
				t.Helper()
				for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
					if _, err := os.Stat(filepath.Join(dir, name)); err == nil {
						return
					}
				}
				t.Fatalf("missing server marker %s", name)
			}
			env := map[string]string{"NRC_MESSAGE_RETENTION": "24h", "NRC_MESSAGE_DEDUP_WINDOW": "5m", "NRC_THREAD_COUNT": "1"}
			env["NRC_MODEL_IDENTITY"] = fmt.Sprintf("%d 0", scenario)
			if scenario <= 2 {
				env["NRC_MODEL_EXIT"] = fmt.Sprint(scenario)
			}
			server := startServerInWorkDirWithEnv(t, dir, env)
			defer func() {
				if t.Failed() {
					server.killAndWait(t)
				} else {
					server.stop(t)
				}
			}()
			events := [][]uint64{{0, uint64(scenario)}}
			record := func(row ...uint64) { events = append(events, row) }
			epoch := time.Now()
			now := func() uint64 { return uint64(time.Since(epoch)) }
			var calls [][]uint64
			// A refused attempt must not lengthen the interval of a later success.
			retried := make(map[uint64]uint64)
			finish := func(owner, start, cid uint64, reply ...uint64) {
				start = max(start, retried[cid])
				calls = append(calls, append([]uint64{owner, start, now(), cid}, reply...))
			}
			dial := func(user string) *websocket.Conn {
				c, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace("model-chat"), mustAuthHeader(t, user))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { c.Close() })
				mustSetReadDeadline(t, c, 15*time.Second)
				mustExpectServerReady(t, c)
				return c
			}
			send := func(c *websocket.Conn, op uint16, b []byte) {
				t.Helper()
				mustSetReadDeadline(t, c, 15*time.Second)
				if err := sendProtocolMessage(c, op, b); err != nil {
					t.Fatal(err)
				}
			}
			room := uint64(2)
			timestamps := map[uint64]int64{}
			stamp := func(seq uint64, ns int64) {
				if ns <= 0 || timestamps[seq] != 0 && timestamps[seq] != ns {
					t.Fatalf("sequence %d timestamp %d, previous %d", seq, ns, timestamps[seq])
				}
				timestamps[seq] = ns
			}
			subscribe := func(c *websocket.Conn) {
				b, err := p.EncodeSubscribeConvsV2(31, room)
				if err != nil {
					t.Fatal(err)
				}
				send(c, p.C_SubscribeConvsV2, b)
				ready, err := p.DecodeSubscriptionReady(mustReadUntilOpcode(t, c, p.S_SubscriptionReady, 32))
				if err != nil || len(ready.Entries) != 1 || ready.Entries[0].ConvID != room || ready.CorrelationID != 31 {
					t.Fatalf("subscribe: %+v %v", ready, err)
				}
			}
			payloads := make(map[uint32][]byte)
			post := func(c *websocket.Conn, id byte, cid uint32, body string) {
				b, err := p.EncodeSendMessageV2(room, p.ClientMessageID{id}, cid, p.ContentTypePlainText, body)
				if err != nil {
					t.Fatal(err)
				}
				payloads[cid] = b
				send(c, p.C_SendMessageV2, b)
			}
			var observer *websocket.Conn
			broadcasts := 0
			broadcast := func(c *websocket.Conn, v *p.MessagePage) {
				if c != observer || v.ConvID != room || len(v.Messages) != 1 || v.Messages[0].Sequence != 1 || v.Messages[0].ClientMessageID != (p.ClientMessageID{41}) || v.Messages[0].Content != "body-41" || v.Messages[0].Username != "alice" {
					t.Fatalf("unexpected broadcast: %+v", v)
				}
				stamp(1, v.Messages[0].Timestamp)
				broadcasts++
			}
			ack := func(c *websocket.Conn, cid uint32) {
				t.Helper()
				for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
					msg := mustReadProtocolMessage(t, c)
					if msg.Opcode == p.S_ErrorResponse {
						e, err := p.DecodeErrorResponse(msg.Data)
						if cid == 23 && err == nil && e.CorrelationID == cid && e.OriginOpcode == p.C_SendMessageV2 && e.ErrorMessage == "client message id conflicts with an earlier message" {
							record(9)
							return
						}
						if err != nil || e.CorrelationID != cid || e.OriginOpcode != p.C_SendMessageV2 || e.ErrorMessage != "retained_send_overloaded" {
							t.Fatalf("send %d: %+v %v", cid, e, err)
						}
						t.Logf("retry overloaded send %d", cid)
						time.Sleep(10 * time.Millisecond)
						retried[uint64(cid)] = now()
						send(c, p.C_SendMessageV2, payloads[cid])
						continue
					}
					if msg.Opcode == p.S_MessagePage {
						v, err := p.DecodeMessagePage(msg.Data)
						if err != nil || v.CorrelationID != 0 {
							t.Fatalf("unexpected page during ACK: %+v %v", v, err)
						}
						if scenario < 6 {
							broadcast(c, v)
						}
					}
					if msg.Opcode != p.S_AckSendMessage {
						continue
					}
					a, err := p.DecodeAckSendMessage(msg.Data)
					if err != nil || a.ClientReqID != cid || cid == 23 {
						t.Fatalf("ack: %+v %v", a, err)
					}
					stamp(a.AssignedSeq, a.Timestamp)
					if scenario == 3 && cid == 11 {
						if _, err := os.Stat(filepath.Join(dir, "synced")); err != nil {
							t.Fatal("ACK before sync completion")
						}
					}
					record(1, uint64(cid), a.AssignedSeq)
					return
				}
				t.Fatalf("missing ack %d", cid)
			}
			request := func(c *websocket.Conn, before uint64, cid uint32) {
				b, err := p.EncodeListMessagesBefore(room, before, 10, cid)
				if err != nil {
					t.Fatal(err)
				}
				send(c, p.C_ListMessagesBefore, b)
			}
			page := func(c *websocket.Conn, before uint64, cid uint32) []uint64 {
				for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
					msg := mustReadProtocolMessage(t, c)
					if msg.Opcode == p.S_AckSendMessage {
						t.Fatal("extra ACK before history")
					}
					if msg.Opcode == p.S_ErrorResponse {
						e, err := p.DecodeErrorResponse(msg.Data)
						if err != nil || e.OriginOpcode != p.C_ListMessagesBefore || e.CorrelationID != cid || (e.ErrorMessage != "message storage maintenance; retry" && e.ErrorMessage != "retained history capacity reached") {
							t.Fatalf("history: %+v %v", e, err)
						}
						time.Sleep(10 * time.Millisecond)
						retried[uint64(cid)] = now()
						request(c, before, cid)
						continue
					}
					if msg.Opcode != p.S_MessagePage {
						continue
					}
					v, err := p.DecodeMessagePage(msg.Data)
					if err != nil {
						t.Fatal(err)
					}
					if v.CorrelationID == 0 {
						broadcast(c, v)
						continue
					}
					var cursor uint64
					if n := len(v.Messages); n > 0 {
						cursor = v.Messages[n-1].Sequence
					}
					if v.ConvID != room || v.CorrelationID != cid || v.HasMore || v.Ascending || v.ContinuationCursor != cursor {
						t.Fatalf("page: %+v", v)
					}
					row := []uint64{2, before, v.HighWaterSeq}
					for _, m := range v.Messages {
						stamp(m.Sequence, m.Timestamp)
						id := m.ClientMessageID[0]
						user := "alice"
						if (scenario == 6 || scenario == 7) && id == 2 {
							user = "bob"
						}
						if m.ClientMessageID != (p.ClientMessageID{id}) || m.ConvID != room || m.Username != user || m.Content != fmt.Sprint("body-", id) || m.ContentType != p.ContentTypePlainText {
							t.Fatalf("message: %+v", m)
						}
						row = append(row, m.Sequence, uint64(id))
					}
					return row
				}
				t.Fatal("missing history")
				return nil
			}
			history := func(c *websocket.Conn) { request(c, 0, 51); record(page(c, 0, 51)...) }
			// Drain only after the process exits. Never reuse a reading across restarts,
			// even if a retry uses the same client ID and sequence.
			var sites []map[string][]uint64
			collect := func() {
				files, err := filepath.Glob(filepath.Join(dir, "site-*"))
				if err != nil {
					t.Fatal(err)
				}
				generation := map[string][]uint64{}
				for _, file := range files {
					data, err := os.ReadFile(file)
					if err != nil {
						t.Fatal(err)
					}
					key := strings.TrimPrefix(filepath.Base(file), "site-")
					for _, field := range strings.Fields(string(data)) {
						value, err := strconv.ParseUint(field, 10, 64)
						if err != nil {
							t.Fatal(err)
						}
						generation[key] = append(generation[key], value)
					}
					if err := os.Remove(file); err != nil {
						t.Fatal(err)
					}
				}
				sites = append(sites, generation)
			}
			restart := func() {
				server.killAndWait(t)
				collect()
				delete(env, "NRC_MODEL_EXIT")
				env["NRC_MODEL_IDENTITY"] = fmt.Sprintf("%d %d", scenario, len(sites))
				env["NRC_THREAD_COUNT"] = "2"
				server = startServerInWorkDirWithEnv(t, dir, env)
				record(3)
			}
			alice := dial("alice")
			if scenario >= 6 {
				bob := dial("bob")
				device := dial("alice")
				start := func() {
					send(alice, p.C_StartDM, p.EncodeStartDMWithCorrelation("bob", 61))
					v, err := p.DecodeDMStarted(mustReadUntilOpcode(t, alice, p.S_DMStarted, 32))
					if err != nil || v.Username != "bob" || v.Online != (room == 2) || v.CorrelationID != 61 || v.ConvID&p.DMConvFlag == 0 || room != 2 && v.ConvID != room {
						t.Fatalf("pair: %+v %v", v, err)
					}
					room = v.ConvID
					record(6)
				}
				start()
				mustReadUntilOpcode(t, bob, p.S_DMStarted, 32)
				subscribe(alice)
				subscribe(bob)
				subscribe(device)
				post(alice, 1, 11, "body-1")
				ack(alice, 11)
				writer := bob
				if scenario == 8 {
					writer = dial("alice")
					subscribe(writer)
				}
				if scenario != 7 {
					mark("hold-peer")
				}
				writeStart := now()
				post(writer, 2, 12, "body-2")
				if scenario != 7 {
					wait("admitted")
					record(12)
				} else {
					ack(bob, 12)
					wait("sealed-1")
				}
				readStart := now()
				request(device, 0, 52)
				wait("reading")
				record(13)
				leaveStart := now()
				send(alice, p.C_LeaveDM, p.EncodeLeaveDMWithCorrelation(room, 62))
				left, err := p.DecodeDMLeft(mustReadUntilOpcode(t, alice, p.S_DMLeft, 32))
				if err != nil || left.ConvID != room || left.CorrelationID != 62 {
					t.Fatalf("leave: %+v %v", left, err)
				}
				record(7)
				if scenario != 7 {
					finish(1, leaveStart, 62, uint64(left.CorrelationID))
					ack(writer, 12)
					finish(2, writeStart, 12, 2, events[len(events)-1][2])
				}
				denied := func(c *websocket.Conn, op uint16, cid uint32) {
					t.Helper()
					for {
						msg := mustReadProtocolMessage(t, c)
						switch msg.Opcode {
						case p.S_ErrorResponse:
							e, err := p.DecodeErrorResponse(msg.Data)
							if err != nil || e.CorrelationID != cid || e.OriginOpcode != op || e.ErrorMessage != "DM access denied" {
								t.Fatalf("denial: %+v %v", e, err)
							}
							return
						case p.S_MessagePage:
							v, err := p.DecodeMessagePage(msg.Data)
							if err != nil || v.CorrelationID != 0 || cid != 52 || len(v.Messages) != 1 || v.Messages[0].Sequence > 1 && scenario != 7 {
								t.Fatalf("unexpected delivery: %+v %v", v, err)
							}
						case p.S_AckSendMessage, p.S_SubscriptionReady:
							t.Fatalf("unexpected reply %d", msg.Opcode)
						}
					}
				}
				checkLeft := func(c *websocket.Conn) {
					request(c, 0, 51)
					denied(c, p.C_ListMessagesBefore, 51)
					post(c, 3, 17, "body-3")
					denied(c, p.C_SendMessageV2, 17)
					b, err := p.EncodeSubscribeConvsV2(31, room)
					if err != nil {
						t.Fatal(err)
					}
					send(c, p.C_SubscribeConvsV2, b)
					denied(c, p.C_SubscribeConvsV2, 31)
				}
				denied(device, p.C_ListMessagesBefore, 52)
				if scenario != 7 {
					finish(3, readStart, 52, 0) // DM access denied
				}
				checkLeft(device)
				checkLeft(alice)
				if scenario == 8 {
					checkLeft(writer)
				}
				record(14)
				restart()
				alice = dial("alice")
				listStart := now()
				send(alice, p.C_ListDMs, p.EncodeListDMsWithCorrelation(63))
				list, err := p.DecodeDMList(mustReadUntilOpcode(t, alice, p.S_DMList, 32))
				if err != nil || list.CorrelationID != 63 {
					t.Fatalf("list: %+v %v", list, err)
				}
				record(8, uint64(len(list.Entries)))
				if scenario != 7 {
					finish(4, listStart, 63, uint64(len(list.Entries)))
				}
				checkLeft(alice)
				bob = dial("bob")
				listStart = now()
				send(bob, p.C_ListDMs, p.EncodeListDMsWithCorrelation(64))
				other, err := p.DecodeDMList(mustReadUntilOpcode(t, bob, p.S_DMList, 32))
				if err != nil || other.CorrelationID != 64 || len(other.Entries) != 1 || other.Entries[0].ConvID != room || other.Entries[0].Username != "alice" {
					t.Fatalf("peer list: %+v %v", other, err)
				}
				record(15, uint64(len(other.Entries)))
				if scenario != 7 {
					finish(5, listStart, 64, uint64(len(other.Entries)))
					subscribe(bob)
					peerRead := now()
					request(bob, 0, 54)
					finish(5, peerRead, 54, page(bob, 0, 54)[1:]...)
				}
				bob.Close()
				// A second restart makes the offline rejoin independent of presence timing.
				restart()
				alice = dial("alice")
				start()
				subscribe(alice)
				history(alice)
			} else {
				subscribe(alice)
				if scenario == 3 {
					mark("hold-sync")
				}
				var follower *websocket.Conn
				if scenario == 4 {
					follower = dial("alice")
					subscribe(follower)
					observer = follower
					mark("hold-primary")
				}
				post(alice, 41, 11, "body-41")
				if scenario == 3 {
					wait("sync-due")
					record(16)
					timer := time.AfterFunc(250*time.Millisecond, func() { _ = os.Remove(filepath.Join(dir, "hold-sync")) })
					defer timer.Stop()
				}
				if scenario == 4 {
					wait("staged")
					post(follower, 41, 15, "body-41")
					wait("follower")
					record(17)
					ack(follower, 15)
				}
				if scenario <= 2 {
					for {
						_, data, err := alice.ReadMessage()
						if os.IsTimeout(err) {
							t.Fatal(err)
						}
						if err != nil {
							break
						}
						m, err := p.ReadMessage(data)
						if err != nil || m.Opcode == p.S_AckSendMessage {
							t.Fatal("unexpected frame before crash")
						}
					}
					err := server.waitForShutdown()
					if err == nil || server.cmd.ProcessState.ExitCode() != 80+scenario {
						t.Fatalf("wrong cut: %v %s", err, server.logs.String())
					}
					record(4, uint64(server.cmd.ProcessState.ExitCode()))
				} else {
					ack(alice, 11)
				}
				if scenario == 4 {
					history(follower)
					if broadcasts != 1 {
						t.Fatalf("pending follower received %d broadcasts", broadcasts)
					}
					broadcasts = 0
					history(alice)
				}
				if scenario == 5 {
					for i := 2; i <= 3; i++ {
						post(alice, byte(i), uint32(10+i), fmt.Sprint("body-", i))
						ack(alice, uint32(10+i))
						wait(fmt.Sprintf("sealed-%d", i-1))
					}
					reader := dial("alice")
					subscribe(reader)
					mark("rotate")
					readStart := now()
					request(reader, 3, 52)
					wait("reading")
					record(13)
					writeStart := now()
					post(alice, 4, 14, "body-4")
					wait("blocked-roll")
					record(18)
					record(page(reader, 3, 52)...)
					finish(1, readStart, 52, events[len(events)-1][1:]...)
					ack(alice, 14)
					finish(2, writeStart, 14, 4, events[len(events)-1][2])
					wait("sealed-3")
					record(5)
				}
				restart()
				alice = dial("alice")
				subscribe(alice)
				begin := now()
				history(alice)
				if scenario == 5 {
					finish(3, begin, 51, events[len(events)-1][1:]...)
				}
				observer = dial("observer")
				subscribe(observer)
				if scenario == 4 {
					other := dial("alice")
					subscribe(other)
					post(other, 41, 22, "body-41")
					post(alice, 41, 21, "body-41")
					ack(other, 22)
					history(other)
				} else {
					post(alice, 41, 21, "body-41")
				}
				ack(alice, 21)
				post(alice, 41, 23, "different")
				ack(alice, 23)
				history(alice)
				// Drain a separate subscriber through a correlated page after the conflict.
				history(observer)
				record(19, uint64(broadcasts))
				if scenario == 5 {
					post(alice, 55, 19, "body-55")
					ack(alice, 19)
					wait("sealed-4")
					readStart := now()
					request(alice, 0, 53)
					wait("pinned-expiry")
					expireStart := now()
					mark("expire")
					wait("blocked-retain")
					record(20)
					record(page(alice, 0, 53)...)
					finish(3, readStart, 53, events[len(events)-1][1:]...)
					wait("retained")
					finish(4, expireStart, 0, 4) // marker emitted only after four segments were removed
					record(21)
					server.stop(t)
					env["NRC_MESSAGE_RETENTION"] = "5m"
					restart()
					alice = dial("alice")
					subscribe(alice)
					request(alice, 0, 51)
					short := page(alice, 0, 51)
					wait("site-config-51")
					record(10)
					record(short...)
					env["NRC_MESSAGE_RETENTION"] = "24h"
					server.stop(t)
					restart()
					alice = dial("alice")
					subscribe(alice)
					begin = now()
					history(alice)
					finish(5, begin, 51, events[len(events)-1][1:]...)
				}
			}
			server.stop(t)
			collect()
			observations, err := json.Marshal(sites)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("sites%d.json", scenario)), observations, 0600); err != nil {
				t.Fatal(err)
			}
			if len(calls) > 0 {
				data, err := json.Marshal(calls)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("retained%d.json", scenario)), data, 0600); err != nil {
					t.Fatal(err)
				}
			}
			data, err := json.Marshal(events)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("chat%d.json", scenario)), data, 0600); err != nil {
				t.Fatal(err)
			}
		})
	}
}
