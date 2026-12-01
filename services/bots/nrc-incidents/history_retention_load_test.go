package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	p "github.com/heavyhorst/nrc/protocol-go"
)

// Opt in with a checkpointed, offline copy of a large history database. The
// source is read only; all writes and deletes happen in t.TempDir(). Maintenance
// runs once per simulated minute while two real HTTP clients read continuously.
func TestHistoryRetentionUnderLoad(t *testing.T) {
	source := os.Getenv("NRC_HISTORY_RETENTION_LOAD_DB")
	if source == "" {
		t.Skip("set NRC_HISTORY_RETENTION_LOAD_DB to a checkpointed history copy")
	}
	in, err := os.Open(source)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	path := filepath.Join(t.TempDir(), "history.duckdb")
	out, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	_, copyErr := io.Copy(out, in)
	closeErr := out.Close()
	if copyErr != nil {
		t.Fatal(copyErr)
	}
	if closeErr != nil {
		t.Fatal(closeErr)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	db, err := openHistory(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { db.Close() }()
	var workspace string
	var latest int64
	if err := db.QueryRow("SELECT workspace,max(observed_at) FROM runs GROUP BY workspace ORDER BY count(*) DESC LIMIT 1").Scan(&workspace, &latest); err != nil {
		t.Fatal(err)
	}
	base := time.Unix(0, latest).UTC().Truncate(time.Hour).Add(time.Hour)
	closed := base.Add(-time.Hour)
	const probe uint64 = 9999999
	const rounds, perMinute = 20, 4 * 93
	const total = rounds * perMinute
	for i, offset := range []time.Duration{0, 17 * time.Minute} {
		at := closed.Add(offset)
		s := historySnapshot{Workspace: workspace, MonitorSnapshotPage: p.MonitorSnapshotPage{
			MonitorState: p.MonitorState{MonitorID: probe, Revision: 7, Sequence: uint64(i + 1)}, SnapshotID: uint64(i + 1), At: at.UnixNano(), Horizon: int64(time.Hour),
			Instances: []p.MonitorAvailability{{ID: 1, Identity: "probe", State: uint8(i), ValidUntil: base.UnixNano()}},
		}}
		if err := writeAvailability(ctx, db, s); err != nil {
			t.Fatal(err)
		}
	}
	var seedRuns, seedSnapshots int64
	if err := db.QueryRow("SELECT (SELECT count(*) FROM runs),(SELECT count(*) FROM uptime_snapshots)").Scan(&seedRuns, &seedSnapshots); err != nil {
		t.Fatal(err)
	}
	var memoryLimit string
	var threads int
	if err := db.QueryRow("SELECT current_setting('memory_limit'),current_setting('threads')").Scan(&memoryLimit, &threads); err != nil {
		t.Fatal(err)
	}
	t.Logf("seed runs=%d snapshots=%d; DuckDB memory_limit=%s threads=%d", seedRuns, seedSnapshots, memoryLimit, threads)
	h := newHistoryWriter()
	h.db.Store(db)
	ids := []uint64{probe, 900000}
	var batchIDs []string
	monitors, err := db.Query("SELECT DISTINCT monitor_id FROM runs WHERE workspace=? ORDER BY monitor_id LIMIT 15", workspace)
	if err != nil {
		t.Fatal(err)
	}
	for monitors.Next() {
		var id uint64
		if err := monitors.Scan(&id); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
		batchIDs = append(batchIDs, strconv.FormatUint(id, 10))
	}
	if err := monitors.Err(); err != nil {
		t.Fatal(err)
	}
	monitors.Close()
	batchIDs = append(batchIDs, strconv.FormatUint(probe, 10))
	srv := httptest.NewServer(newHistoryAPI(h, workspace, "proof-secret", newMonitorSet(ids)))
	defer srv.Close()
	q := url.Values{"from": {base.Add(-24 * time.Hour).Format(time.RFC3339Nano)}, "to": {base.Format(time.RFC3339Nano)}, "resolution": {"1h"}, "ids": {strings.Join(batchIDs, ",")}}
	batchURL := srv.URL + "/v1/history/batch/uptime?" + q.Encode()
	q = url.Values{"from": {base.Format(time.RFC3339Nano)}, "to": {base.Add(time.Hour).Format(time.RFC3339Nano)}, "resolution": {"raw"}, "acceptance": {"all"}, "identity": {"target"}, "view": {"chart"}}
	inspectorURL := srv.URL + "/v1/history/900000/inspector?" + q.Encode()
	readCtx, stop := context.WithCancel(ctx)
	var wg sync.WaitGroup
	defer func() { stop(); wg.Wait() }()
	errors := make(chan error, 2)
	var requests atomic.Int64
	for _, endpoint := range []string{batchURL, inspectorURL} {
		wg.Add(1)
		go func(endpoint string) {
			defer wg.Done()
			for readCtx.Err() == nil {
				req, _ := http.NewRequestWithContext(readCtx, "GET", endpoint, nil)
				req.Header.Set("Authorization", "Bearer proof-secret")
				resp, err := srv.Client().Do(req)
				if err != nil {
					if readCtx.Err() == nil {
						errors <- err
					}
					return
				}
				body, err := io.ReadAll(resp.Body)
				resp.Body.Close()
				if readCtx.Err() != nil {
					return
				}
				if err != nil || resp.StatusCode != 200 || !json.Valid(body) {
					errors <- fmt.Errorf("HTTP %d: %s (%v)", resp.StatusCode, body, err)
					return
				}
				var reply struct {
					Version int `json:"version"`
					Results []struct {
						Status int `json:"status"`
					} `json:"results"`
					Sections map[string]struct {
						Status int `json:"status"`
					} `json:"sections"`
				}
				if err := json.Unmarshal(body, &reply); err != nil || reply.Version != 1 {
					errors <- fmt.Errorf("invalid history response: %s", body)
					return
				}
				for _, result := range reply.Results {
					if result.Status != 200 {
						errors <- fmt.Errorf("batch status %d", result.Status)
						return
					}
				}
				for _, section := range reply.Sections {
					if section.Status != 200 {
						errors <- fmt.Errorf("Inspector status %d", section.Status)
						return
					}
				}
				requests.Add(1)
				select {
				case <-readCtx.Done():
					return
				case <-time.After(5 * time.Millisecond):
				}
			}
		}(endpoint)
	}
	for round := 0; round < rounds; round++ {
		for offset := 0; offset < perMinute; offset += 8 {
			var runs []historyRun
			var captures []historySnapshot
			for i := offset; i < min(offset+8, perMinute); i++ {
				sequence := uint64(round*perMinute + i + 1)
				at := base.Add(time.Duration(round)*time.Minute + time.Duration(i/93)*15*time.Second + time.Duration(i%93)*10*time.Millisecond)
				monitor := uint64(900000 + i%93)
				runs = append(runs, historyRun{ID: fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprint("retention-load/", sequence)))), Workspace: workspace, Acceptance: "confirmed", ObservedAt: at.UnixNano(),
					Run: p.ApplyMonitorRun{CorrelationID: 1, MonitorID: monitor, Revision: 3, Sequence: sequence, Observations: []p.MonitorObservation{{Identity: "target", Condition: uint8(i % 2), Value: float64(sequence)}}}, Diagnostics: &checkDiagnostics{Version: 1}})
				captures = append(captures, historySnapshot{Workspace: workspace, MonitorSnapshotPage: p.MonitorSnapshotPage{MonitorState: p.MonitorState{MonitorID: monitor, Revision: 3, Sequence: sequence}, SnapshotID: sequence, At: at.UnixNano(), Horizon: int64(2 * time.Minute), Instances: []p.MonitorAvailability{{ID: 1, Identity: "target", State: uint8(i % 2), ValidUntil: at.Add(2 * time.Minute).UnixNano()}}}})
			}
			if err := h.writeBatch(ctx, db, runs, nil); err != nil {
				t.Fatal(err)
			}
			if err := h.writeBatch(ctx, db, nil, captures); err != nil {
				t.Fatal(err)
			}
		}
		job, cancelJob := context.WithTimeout(ctx, 5*time.Second)
		start := time.Now()
		err := maintainHistory(job, db, base.Add(time.Duration(round+1)*time.Minute))
		cancelJob()
		t.Logf("round=%d maintenance=%s error=%v HTTP_reads=%d", round, time.Since(start), err, requests.Load())
		if err != nil {
			t.Fatal(err)
		}
		select {
		case err := <-errors:
			t.Fatal(err)
		default:
		}
	}
	stop()
	wg.Wait()
	select {
	case err := <-errors:
		t.Fatal(err)
	default:
	}
	if h.dropped.Load() != 0 || h.availabilityWriteFailures.Load() != 0 {
		t.Fatalf("lost evidence: %+v", h.availabilityDiagnostics())
	}
	var raw, captures int64
	var sum float64
	if err := db.QueryRow(`SELECT (SELECT count(*) FROM runs WHERE monitor_id BETWEEN 900000 AND 900092),
 (SELECT count(*) FROM uptime_snapshots WHERE monitor_id BETWEEN 900000 AND 900092),
 (SELECT sum(s.value) FROM samples s JOIN runs r USING(run_id) WHERE r.monitor_id BETWEEN 900000 AND 900092)`).Scan(&raw, &captures, &sum); err != nil || raw != total || captures != total || sum != total*(total+1)/2 {
		t.Fatalf("lost or changed live input %d/%d/%g: %v", raw, captures, sum, err)
	}
	var remainingRuns, remainingSnapshots int64
	if err := db.QueryRow("SELECT (SELECT count(*) FROM runs),(SELECT count(*) FROM uptime_snapshots)").Scan(&remainingRuns, &remainingSnapshots); err != nil {
		t.Fatal(err)
	}
	deletedRuns, deletedSnapshots := seedRuns+total-remainingRuns, seedSnapshots+total-remainingSnapshots
	if deletedRuns < total || deletedSnapshots < total {
		t.Fatalf("cleanup fell behind %d records/minute: removed runs=%d snapshots=%d, need at least %d each; input copy must contain sufficient retention backlog", perMinute, deletedRuns, deletedSnapshots, total)
	}
	t.Logf("expired evidence removed: runs=%d snapshots=%d", deletedRuns, deletedSnapshots)
	check := func() {
		t.Helper()
		q := url.Values{"from": {closed.Format(time.RFC3339Nano)}, "to": {base.Format(time.RFC3339Nano)}, "resolution": {"1h"}}
		req, _ := http.NewRequest("GET", srv.URL+"/v1/history/9999999/uptime?"+q.Encode(), nil)
		req.Header.Set("Authorization", "Bearer proof-secret")
		resp, err := srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var reply struct {
			Rows []struct {
				Healthy string `json:"healthy_ns"`
				Failing string `json:"failing_ns"`
				Unknown string `json:"unknown_ns"`
			} `json:"rows"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&reply); err != nil || resp.StatusCode != 200 || len(reply.Rows) != 1 || reply.Rows[0].Healthy != "1020000000000" || reply.Rows[0].Failing != "2580000000000" || reply.Rows[0].Unknown != "0" {
			t.Fatalf("closed hour not restored: HTTP=%d reply=%+v err=%v", resp.StatusCode, reply, err)
		}
	}
	check()
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := openHistory(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	db = reopened
	h.db.Store(db)
	check()
	t.Logf("PASS: writes=%d snapshots=%d sum=%g HTTP_reads=%d drops=0 closed_hour=17m_healthy+43m_failing restart=preserved", total, total, sum, requests.Load())
}
