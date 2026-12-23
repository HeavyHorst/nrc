package e2e

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cespare/xxhash/v2"
	"github.com/gorilla/websocket"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

const (
	soakWorkers   = 2
	soakClients   = 4
	soakReads     = 3
	soakRSSBudget = 32 << 20
	soakSlowReads = 4 // workspace_db.CONNECTION_MAX_REQUESTS per socket
	soakBucket    = 100 * time.Microsecond
)

type soakWorker struct {
	workspace string
	observer  *websocket.Conn
	task      *protocol.Task
	last      *protocol.StatsResponse
	mixed     *mixedSoak
}

type mixedSoak struct {
	workspace      string
	records        recoveryModel
	note, document protocol.Asset
	edge           uint64
}

// Fixed buckets keep the harness memory independent of the requested duration.
type soakLatency struct {
	buckets [10001]int
	count   int
	peak    time.Duration
}

func (h *soakLatency) observe(elapsed time.Duration) {
	bucket := int((elapsed + soakBucket - 1) / soakBucket)
	h.buckets[min(bucket, len(h.buckets)-1)]++
	h.count++
	h.peak = max(h.peak, elapsed)
}

func (h *soakLatency) report(t *testing.T, label string) {
	bound := func(p int) time.Duration {
		rank := (h.count*p + 99) / 100
		for i, n := range h.buckets[:len(h.buckets)-1] {
			rank -= n
			if rank <= 0 {
				return time.Duration(i) * soakBucket
			}
		}
		return h.peak
	}
	t.Logf("%s (%d samples): p50/p95/p99 upper bounds %s/%s/%s, max %s", label, h.count, bound(50), bound(95), bound(99), h.peak)
}

// A short run belongs in the regular matrix. Extend the same workload without
// restarting the server or resetting the resource baseline between batches.
func TestServerResourceSoak(t *testing.T) {
	runResourceSoak(t, false)
}

func TestMixedServerResourceSoak(t *testing.T) {
	runResourceSoak(t, true)
}

func runResourceSoak(t *testing.T, mixed bool) {
	t.Helper()
	var duration time.Duration
	if raw, ok := os.LookupEnv("NRC_SOAK_DURATION"); ok {
		var err error
		duration, err = time.ParseDuration(raw)
		if err != nil || duration <= 0 {
			t.Fatalf("NRC_SOAK_DURATION must be a positive duration, got %q", raw)
		}
	}
	dir := t.TempDir()
	server := startServerInWorkDirWithEnv(t, dir, map[string]string{
		"NRC_THREAD_COUNT": fmt.Sprint(soakWorkers),
		"NRC_LOG_LEVEL":    "error",
	})
	defer server.stop(t)
	var workers [soakWorkers]soakWorker
	walFiles := make(map[string]int64)
	for i := range workers {
		w := &workers[i]
		w.workspace = mustFindE2EWorkspaceForThread(t, "soak", uint32(i), soakWorkers)
		observer, err := dialNamedFaultCampaignClient(serverPort, w.workspace, "observer")
		if err != nil {
			t.Fatal(err)
		}
		defer observer.Close()
		w.observer = observer
		w.task = createQueryTask(t, observer, protocol.WorkspaceDataConvID, w.workspace)
		mustSubscribeWorkspaceData(t, observer)
		if mixed {
			m := &mixedSoak{workspace: mustFindE2EWorkspaceForThread(t, "mixed", uint32(i), soakWorkers)}
			w.mixed = m
			c, err := dialFaultCampaignClient(serverPort, m.workspace)
			if err != nil {
				t.Fatal(err)
			}
			m.records.seedRecords(t, c, m.workspace)
			m.note = m.records.addAsset(t, c, protocol.AssetTypeNote, "initial", "initial")
			m.document = m.records.addAsset(t, c, protocol.AssetTypeDocument, m.workspace, strings.Repeat("x", 48<<10))
			c.Close()
			for _, workspace := range []string{w.workspace, m.workspace} {
				shard := fmt.Sprintf("shard_%03d", xxhash.Sum64String(workspace)%256)
				walFiles[filepath.Join(dir, "data", "sharded-00000000000000000001", shard, "workspace.sqlite3-wal")] = 0
			}
		}
	}
	// Let monitor maintenance open the writer handles for all 256 shards
	// before taking the process baseline. The first wave opens the readers.
	var queries, wave, drain soakLatency
	soakWave(t, workers[:], 0, &queries)
	queries = soakLatency{}
	pid := server.cmd.Process.Pid
	waitForSoakShards(t, pid)
	for i := range workers {
		workers[i].waitIdle(t, i, 0)
	}
	baseFD, baseRSS := soakResources(t, pid)
	// The service thread briefly opens /proc/self/statm for its own samples.
	// Don't let that extra descriptor mask a leak or fail a later checkpoint.
	secondFD, _ := soakResources(t, pid)
	baseFD = min(baseFD, secondFD)
	peakRSS := baseRSS
	var walPeak int64
	for path := range walFiles {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		walFiles[path] = info.Size()
	}
	start := time.Now()
	rounds := 0
	for rounds < 3 || time.Since(start) < duration {
		rounds++
		started := time.Now()
		soakWave(t, workers[:], rounds, &queries)
		closed := time.Now()
		wave.observe(closed.Sub(started))
		for i := range workers {
			workers[i].waitIdle(t, i, rounds)
		}
		drain.observe(time.Since(closed))
		for path, baseline := range walFiles {
			info, err := os.Stat(path)
			if err != nil {
				t.Fatal(err)
			}
			growth := info.Size() - baseline
			walPeak = max(walPeak, growth)
			if growth > 16<<20 {
				t.Fatalf("round %d: %s grew by %d bytes", rounds, path, growth)
			}
		}
		fds, rss := soakResources(t, pid)
		if fds > baseFD {
			time.Sleep(20 * time.Millisecond)
			fds, _ = soakResources(t, pid)
		}
		peakRSS = max(peakRSS, rss)
		// RSS includes SQLite caches and allocator high-water marks. Bound
		// growth against the original warm sample, not the previous round.
		if fds > baseFD || rss > baseRSS+soakRSSBudget {
			t.Fatalf("round %d: server FDs %d -> %d, RSS %d -> %d bytes", rounds, baseFD, fds, baseRSS, rss)
		}
	}
	clients := soakClients
	if mixed {
		clients += 3
		queries.report(t, "paged task query")
		t.Logf("%d note updates, membership changes and monitor runs each, %d chat/DM deliveries, %d delayed asset reads, max WAL growth %d KiB across %d active shards (per-file peak)", rounds*soakWorkers, rounds*soakWorkers*2, rounds*soakWorkers*soakSlowReads, walPeak/1024, len(walFiles))
	}
	wave.report(t, "wave")
	drain.report(t, "drain")
	t.Logf("%d rounds in %s, %d reconnects, %d verified task reads, %d moves, FD baseline %d, RSS baseline/peak %d/%d KiB",
		rounds, time.Since(start), rounds*soakWorkers*clients, rounds*soakWorkers*soakClients*soakReads, rounds*soakWorkers, baseFD, baseRSS/1024, peakRSS/1024)
}

// Mixed writes also increment the DB counters. Count distinct open shard WALs
// instead of inferring maintenance progress from the number of completed jobs.
func waitForSoakShards(t *testing.T, pid int) {
	t.Helper()
	root := fmt.Sprintf("/proc/%d/fd", pid)
	deadline := time.Now().Add(15 * time.Second)
	for {
		fds, err := os.ReadDir(root)
		if err != nil {
			t.Fatal(err)
		}
		wals := make(map[string]bool)
		for _, fd := range fds {
			target, err := os.Readlink(filepath.Join(root, fd.Name()))
			if os.IsNotExist(err) {
				continue
			}
			if err != nil {
				t.Fatal(err)
			}
			if filepath.Base(target) == "workspace.sqlite3-wal" {
				wals[target] = true
			}
		}
		if len(wals) == 256 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("warmup: %d of 256 shard WALs open", len(wals))
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func soakResources(t *testing.T, pid int) (int, int64) {
	t.Helper()
	root := fmt.Sprintf("/proc/%d/", pid)
	fds, err := os.ReadDir(root + "fd")
	if err != nil {
		t.Fatal(err)
	}
	stat, err := os.ReadFile(root + "statm")
	if err != nil {
		t.Fatal(err)
	}
	var virtual, resident int64
	if _, err := fmt.Sscan(string(stat), &virtual, &resident); err != nil || resident <= 0 {
		t.Fatalf("invalid server statm: %q", stat)
	}
	return len(fds), resident * int64(os.Getpagesize())
}

func soakWave(t *testing.T, workers []soakWorker, round int, queries *soakLatency) {
	t.Helper()
	var clients [soakWorkers][soakClients]*websocket.Conn
	var slow [soakWorkers]*websocket.Conn
	sendReads := func(c *websocket.Conn, taskID uint64) {
		t.Helper()
		for id := uint32(1); id <= soakReads; id++ {
			if err := sendFaultCampaignMessage(c, protocol.C_GetTask, protocol.EncodeGetTask(protocol.WorkspaceDataConvID, taskID, id)); err != nil {
				t.Fatal(err)
			}
		}
	}
	status := uint8(protocol.TaskStatusInProgress)
	if round%2 != 0 {
		status = protocol.TaskStatusTodo
	}
	for i, w := range workers {
		if m := w.mixed; m != nil {
			c, _, err := slowReaderDialer(t).Dial(wsURLForWorkspace(m.workspace), mustAuthHeader(t, "slow"))
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			slow[i] = c
			mustSetReadDeadline(t, c, 10*time.Second)
			mustExpectServerReady(t, c)
			for id := uint32(1); id <= soakSlowReads; id++ {
				if err := sendFaultCampaignMessage(c, protocol.C_GetAsset, protocol.EncodeGetAssetWithCorrelation(faultCampaignRoomID, m.document.AssetID, id)); err != nil {
					t.Fatal(err)
				}
			}
		}
		for j := range clients[i] {
			c, err := dialNamedFaultCampaignClient(serverPort, w.workspace, fmt.Sprintf("client-%d", j))
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			clients[i][j] = c
		}
		moveQueryTask(t, clients[i][0], protocol.WorkspaceDataConvID, w.task, status)
		mustSetReadDeadline(t, w.observer, 5*time.Second)
		moved, err := protocol.DecodeTaskMoved(mustReadUntilOpcode(t, w.observer, protocol.S_TaskMoved, 1))
		if err != nil || moved.TaskID != w.task.ID || moved.Status != status || moved.CorrelationID != 0 {
			t.Fatalf("round %d worker %d: unexpected broadcast %+v (%v)", round, i, moved, err)
		}
		// A 16 MiB port admits 15 full reads. With four slow reads, leave
		// room for maintenance and the mixed writer until earlier reads drain.
		for j, c := range clients[i] {
			if w.mixed == nil || j != soakClients-1 {
				sendReads(c, w.task.ID)
			}
		}
	}
	for i, w := range workers {
		if w.mixed != nil {
			w.mixed.exercise(t, round)
		}
		for j, c := range clients[i] {
			if w.mixed != nil && j == soakClients-1 {
				sendReads(c, w.task.ID)
			}
			for id := uint32(1); id <= soakReads; id++ {
				full, err := protocol.DecodeTaskFull(mustReadUntilOpcode(t, c, protocol.S_TaskFull, 1))
				if err != nil || !full.Success || full.CorrelationID != id || full.Task == nil || full.Task.ID != w.task.ID || full.Task.Title != w.workspace || full.Task.Status != status {
					t.Fatalf("round %d worker %d read %d: unexpected reply %+v (%v)", round, i, id, full, err)
				}
			}
			if w.mixed != nil {
				start := time.Now()
				page := listTaskQueryPage(t, c, faultCampaignRoomID, activeTaskStatusMask, 2, nil)
				queries.observe(time.Since(start))
				if len(page.Tasks) != 1 || page.HasMore || page.Tasks[0].ID != w.task.ID || page.Tasks[0].Status != status || page.Tasks[0].Title != w.workspace {
					t.Fatalf("worker %d: bad task page %+v", i, page)
				}
			}
			// Disconnect without consuming the last response.
			if err := sendFaultCampaignMessage(c, protocol.C_GetTask, protocol.EncodeGetTask(protocol.WorkspaceDataConvID, w.task.ID, soakReads+1)); err != nil {
				t.Fatal(err)
			}
		}
		if m := w.mixed; m != nil {
			for id := uint32(1); id <= soakSlowReads; id++ {
				msg := mustReadProtocolMessage(t, slow[i])
				if msg.Opcode != protocol.S_AssetFull {
					t.Fatalf("worker %d slow read %d: unexpected opcode %d: %.128q", i, id, msg.Opcode, msg.Data)
				}
				full, err := protocol.DecodeAssetFullResponse(msg.Data)
				if err != nil || full.CorrelationID != id || full.Asset.AssetID != m.document.AssetID || full.Asset.Preview != m.workspace || full.Asset.Payload != m.document.Payload {
					t.Fatalf("worker %d slow read %d: %v", i, id, err)
				}
			}
		}
	}
}

func (m *mixedSoak) exercise(t *testing.T, round int) {
	t.Helper()
	writer, err := dialFaultCampaignClient(serverPort, m.workspace)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	peer, err := dialNamedFaultCampaignClient(serverPort, m.workspace, "bob")
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	send := func(c *websocket.Conn, opcode uint16, data []byte) {
		t.Helper()
		if err := sendFaultCampaignMessage(c, opcode, data); err != nil {
			t.Fatal(err)
		}
	}
	// Keep the working set fixed while revisions and history advance.
	title := fmt.Sprintf("%s-%d", m.workspace, round)
	send(writer, protocol.C_UpdateAsset, protocol.EncodeUpdateAssetWithCorrelation(faultCampaignRoomID, m.note.AssetID, title, title, 42))
	send(peer, protocol.C_SubscribeConvs, protocol.EncodeSubscribeConvs(1))
	mustWaitForPresenceUpdate(t, peer, 12)
	updated, err := protocol.DecodeAssetUpdated(mustReadUntilOpcode(t, writer, protocol.S_AssetUpdated, 12))
	if err != nil || updated.CorrelationID != 42 {
		t.Fatalf("note update: %v", err)
	}
	if err := validateFaultCampaignAssetUpdate(m.note, updated.Asset, title, title); err != nil {
		t.Fatal(err)
	}
	m.note = updated.Asset
	if m.edge == 0 {
		edge := createSliceMemberEdge(t, writer, protocol.TargetTypeAsset, m.note.AssetID, m.records.slice)
		if err := validateFaultCampaignEdgeCreation(edge, m.note.AssetID, m.records.slice, protocol.RelationMemberOf); err != nil {
			t.Fatal(err)
		}
		m.edge = edge.EdgeID
	} else {
		send(writer, protocol.C_DeleteEdge, protocol.EncodeDeleteEdgeWithCorrelation(faultCampaignRoomID, m.edge, 43))
		deleted, err := protocol.DecodeEdgeDeleted(mustReadUntilOpcode(t, writer, protocol.S_EdgeDeleted, 12))
		if err != nil || deleted.EdgeID != m.edge || deleted.CorrelationID != 43 {
			t.Fatalf("edge deletion: %+v %v", deleted, err)
		}
		m.edge = 0
	}
	slice := sliceByID(t, listSlices(t, writer, protocol.SliceQuery{Limit: 2}, 44), m.records.slice)
	if slice.Notes != uint16(1-round%2) || slice.MemberCount() != uint32(slice.Notes) {
		t.Fatalf("round %d: stale membership %+v", round, slice)
	}
	m.records.applyObservation(t, writer, float64(round)+0.25)
	send(writer, protocol.C_SubscribeConvs, protocol.EncodeSubscribeConvs(1))
	mustWaitForPresenceUpdate(t, writer, 12)
	send(writer, protocol.C_StartDM, protocol.EncodeStartDMWithCorrelation("bob", 45))
	dm, err := protocol.DecodeDMStarted(mustReadUntilOpcode(t, writer, protocol.S_DMStarted, 12))
	if err != nil || dm.ConvID != m.records.dm || dm.CorrelationID != 45 {
		t.Fatalf("reopen DM: %+v %v", dm, err)
	}
	for i, conv := range []int64{1, int64(m.records.dm)} {
		id := uint32(2*round + i + 1)
		body := fmt.Sprintf("%s:%d", title, i)
		send(writer, protocol.C_SendMessage, protocol.EncodeSendMessage(conv, id, body, protocol.ContentTypePlainText))
		ack, err := protocol.DecodeAckSendMessage(mustReadUntilOpcode(t, writer, protocol.S_AckSendMessage, 12))
		if err != nil || ack.ClientReqID != id {
			t.Fatalf("chat ack: %+v %v", ack, err)
		}
		msg, err := protocol.DecodeChatMessage(mustReadUntilOpcode(t, peer, protocol.S_NewMessage, 12))
		if err != nil || msg.ConvID != conv || msg.Username != "outside-in-client" || msg.Content != body || uint64(msg.Sequence) != ack.AssignedSeq {
			t.Fatalf("delivery: %+v %v", msg, err)
		}
	}
}

func (w *soakWorker) waitIdle(t *testing.T, worker, round int) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	mustSetReadDeadline(t, w.observer, time.Until(deadline))
	for {
		ts := time.Now().UnixNano()
		if err := sendFaultCampaignMessage(w.observer, protocol.C_Stats, protocol.EncodeDatabaseStats(ts)); err != nil {
			t.Fatal(err)
		}
		s, err := protocol.DecodeStatsResponse(mustReadUntilOpcode(t, w.observer, protocol.S_StatsResponse, 1))
		if err != nil || s.Timestamp != ts || s.Database == nil || s.ThreadID != uint32(worker) || s.TotalThreads != soakWorkers {
			t.Fatalf("round %d worker %d: invalid stats %+v (%v)", round, worker, s, err)
		}
		// Wire order: protocol/database_stats.odin DB_Counter.
		c := s.Database.Counters
		if c[10] != 0 || c[11] != 0 || c[12] != 0 || c[13] != 0 || c[14] != 0 {
			t.Fatalf("round %d worker %d: DB rejection, error or busy: %v", round, worker, c)
		}
		writes, reads := c[20], c[21]
		creditsReturned := c[0] == 0 && c[1] == 0 && c[4] == 0 && c[5] == 0
		idle := creditsReturned && c[8] == writes && c[9] == reads && s.Connections == 1 &&
			s.SendQueueDepth == 0 && !s.SendBackpressure && s.IOSQOverflow == 0
		if w.last == nil {
			idle = idle && writes >= 2 && reads >= soakClients*soakReads
		} else {
			prev := w.last.Database
			if s.Database.Generation != prev.Generation || s.Database.Sequence <= prev.Sequence ||
				writes <= prev.Counters[20] || reads < prev.Counters[21]+soakClients*soakReads {
				t.Fatalf("round %d worker %d: missing DB progress: %v -> %v", round, worker, prev.Counters, c)
			}
			idle = idle && s.IOPending <= w.last.IOPending && s.BufferPoolPercent <= w.last.BufferPoolPercent
		}
		if idle {
			w.last = s
			return
		}
		if time.Until(deadline) < 50*time.Millisecond {
			t.Fatalf("round %d worker %d did not drain: connections=%d queue=%d IO=%d pool=%d%% DB=%v", round, worker, s.Connections, s.SendQueueDepth, s.IOPending, s.BufferPoolPercent, c)
		}
		time.Sleep(20 * time.Millisecond)
	}
}
