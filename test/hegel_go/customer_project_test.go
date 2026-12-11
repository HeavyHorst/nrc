package pilot_test

import (
	"encoding/binary"
	"encoding/json"
	"math"
	"reflect"
	"strconv"
	"testing"

	protocol "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

func TestCustomerProjectResponse(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		correlation := hegel.Draw(ht, hegel.Integers(uint32(0), uint32(math.MaxUint32)))
		count := hegel.Draw(ht, hegel.Integers(1, 5))
		rows := make([]map[string]any, count)
		want := make([]protocol.CustomerProjectTask, count)
		for i := range rows {
			id := strconv.FormatUint(hegel.Draw(ht, hegel.Integers(uint64(1<<53+1), uint64(math.MaxUint64))), 10)
			revision := strconv.FormatUint(hegel.Draw(ht, hegel.Integers(uint64(1), uint64(math.MaxUint64))), 10)
			title := hegel.Draw(ht, hegel.Text().MaxSize(64))
			status := hegel.Draw(ht, hegel.Integers(0, 2))
			// Use wire keys, not the decoder's struct tags, to build the input.
			rows[i] = map[string]any{"id": id, "revision": revision, "title": title, "status": status}
			want[i] = protocol.CustomerProjectTask{ID: id, Revision: revision, Title: title, Status: status}
		}
		decode := func() (*protocol.CustomerProjectResponse, error) {
			payload, err := json.Marshal(map[string]any{"status": "ok", "tasks": rows})
			if err != nil {
				ht.Fatal(err)
			}
			return protocol.DecodeCustomerProjectResponse(append(binary.BigEndian.AppendUint32(nil, correlation), payload...))
		}
		got, err := decode()
		if err != nil || got == nil || got.CorrelationID != correlation || got.Status != "ok" || !reflect.DeepEqual(got.Tasks, want) {
			ht.Fatalf("want correlation %d and tasks %+v; got %+v, err %v", correlation, want, got, err)
		}

		// Corrupt just one row: a valid first task must not mask later bad rows.
		i := hegel.Draw(ht, hegel.Integers(0, count-1))
		field := hegel.Draw(ht, hegel.SampledFrom([]string{"id", "revision", "status"}))
		if field == "status" {
			rows[i][field] = hegel.Draw(ht, hegel.SampledFrom([]int{-1, 3}))
		} else {
			delete(rows[i], field)
		}
		if _, err := decode(); err == nil {
			ht.Fatalf("accepted invalid %s in task %d: %+v", field, i, rows[i])
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}
