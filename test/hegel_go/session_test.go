package pilot_test

import (
	"bytes"
	"encoding/binary"
	"math"
	"reflect"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

// Session decoders consume payloads except ParseServerReady, which consumes the opcode too.
// Record length/count offsets while building independent fixtures so mutations also reach nested rows.
type sessionWire struct {
	data    []byte
	lengths []int
}

type sessionCount uint16

func (w *sessionWire) put(fields ...any) {
	for _, field := range fields {
		switch f := field.(type) {
		case string:
			w.lengths = append(w.lengths, len(w.data))
			w.data = binary.BigEndian.AppendUint16(w.data, uint16(len(f)))
			w.data = append(w.data, f...)
		case sessionCount:
			w.lengths = append(w.lengths, len(w.data))
			w.data = binary.BigEndian.AppendUint16(w.data, uint16(f))
		default:
			var err error
			w.data, err = binary.Append(w.data, binary.BigEndian, f)
			if err != nil {
				panic(err)
			}
		}
	}
}

func checkSession[T any](ht *hegel.T, w sessionWire, decode func([]byte) (*T, error), want T, validPrefix ...int) {
	got, err := decode(w.data)
	if err != nil || got == nil || !reflect.DeepEqual(*got, want) {
		ht.Fatalf("%T: got %+v, err %v; want %+v", want, got, err, want)
	}
	reject := func(b []byte) {
		if _, err := decode(b); err == nil {
			ht.Fatalf("%T accepted malformed wire %x (original %x)", want, b, w.data)
		}
	}
	for n := 0; n < len(w.data); n++ {
		if len(validPrefix) == 0 || n != validPrefix[0] {
			reject(w.data[:n])
		}
	}
	reject(append(bytes.Clone(w.data), 0xa5))
	for _, pos := range w.lengths {
		bad := bytes.Clone(w.data)
		binary.BigEndian.PutUint16(bad[pos:], 0xffff)
		reject(bad)
	}
}

func sessionText(ht *hegel.T) string { return hegel.Draw(ht, hegel.Text().MaxSize(8)) }
func sessionID(ht *hegel.T) uint64 {
	return hegel.Draw(ht, hegel.Integers(uint64(0), uint64(math.MaxUint64)))
}
func sessionCorr(ht *hegel.T) uint32 {
	return hegel.Draw(ht, hegel.Integers(uint32(0), uint32(math.MaxUint32)))
}
func sessionFlag(ht *hegel.T) bool { return hegel.Draw(ht, hegel.Booleans()) }

func TestSessionHandshakeAndAuth(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		build, cpu, user := sessionText(ht), sessionText(ht), sessionText(ht)
		v, auth := sessionCorr(ht), sessionFlag(ht)
		w := sessionWire{}
		w.put(uint16(p.S_ServerReady), build, v, cpu)
		legacy := len(w.data)
		ready := p.ServerReady{BuildVersion: build, ProtocolVersion: v, CPUModel: cpu}
		checkSession(ht, w, p.ParseServerReady, ready)
		w.put(user, auth)
		ready.Username, ready.IsAuthenticated = user, auth
		checkSession(ht, w, p.ParseServerReady, ready, legacy)
		binary.BigEndian.PutUint16(w.data, p.C_Ping)
		if _, err := p.ParseServerReady(w.data); err == nil {
			ht.Fatal("ServerReady accepted C_Ping opcode")
		}
		w = sessionWire{}
		nick, msg := sessionText(ht), sessionText(ht)
		w.put(auth, user, nick, msg)
		checkSession(ht, w, p.DecodeAuthResponse, p.AuthResponse{Success: auth, UserID: user, Nickname: nick, ErrorMsg: msg})
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestSessionDM(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		conv, corr, seen := sessionID(ht)|p.DMConvFlag, sessionCorr(ht), sessionID(ht)
		user, msg := sessionText(ht), sessionText(ht)
		auth, online, init := sessionFlag(ht), sessionFlag(ht), sessionFlag(ht)
		w := sessionWire{}
		w.put(conv, user, auth, online, init, corr)
		checkSession(ht, w, p.DecodeDMStarted, p.DMStarted{ConvID: conv, Username: user, Authenticated: auth, Online: online, IsInitiator: init, CorrelationID: corr})
		w = sessionWire{}
		w.put(conv, online, user, seen)
		checkSession(ht, w, p.DecodeDMPartnerStatus, p.DMPartnerStatus{ConvID: conv, Username: user, Online: online, LastSeen: seen})
		w = sessionWire{}
		w.put(conv, corr)
		checkSession(ht, w, p.DecodeDMLeft, p.DMLeft{ConvID: conv, CorrelationID: corr})
		w = sessionWire{}
		code := hegel.Draw(ht, hegel.Integers(byte(1), byte(4)))
		w.put(code, user, msg, corr)
		checkSession(ht, w, p.DecodeDMError, p.DMError{Code: code, TargetUsername: user, Message: msg, CorrelationID: corr})
		w = sessionWire{}
		entries := make([]p.DMEntry, hegel.Draw(ht, hegel.Integers(0, 3)))
		w.put(sessionCount(len(entries)), corr)
		for i := range entries {
			e := p.DMEntry{ConvID: sessionID(ht) | p.DMConvFlag, Username: sessionText(ht), Authenticated: sessionFlag(ht), Online: sessionFlag(ht), LastSeen: sessionID(ht)}
			w.put(e.ConvID, e.Username, e.Authenticated, e.Online, e.LastSeen)
			entries[i] = e
		}
		checkSession(ht, w, p.DecodeDMList, p.DMList{Entries: entries, CorrelationID: corr})
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestPresenceUserTypes(t *testing.T) {
	const bot, admin, user = byte(2), byte(1), byte(0)
	t.Run("bot joins", func(t *testing.T) {
		body := recordWire(int64(1), byte(0), int64(9), "bot", true, bot, "", uint16(0))
		got, err := p.DecodePresenceUpdate(body)
		if err != nil || got.UserType != bot {
			t.Fatalf("bot join: got %+v, err %v", got, err)
		}
	})
	t.Run("roster sync", func(t *testing.T) {
		body := recordWire(int64(1), byte(2), int64(10), "", false, user, "", uint16(2), "one", true, admin, "two", true, bot)
		got, err := p.DecodePresenceUpdate(body)
		if err != nil || len(got.Users) != 2 || got.Users[0].UserType != admin || got.Users[1].UserType != bot {
			t.Fatalf("roster types: got %+v, err %v", got, err)
		}
	})
}

func TestSessionPresenceAndError(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		u := p.PresenceUpdate{ConvID: int64(sessionID(ht)), Sequence: int64(sessionID(ht)), EventType: hegel.Draw(ht, hegel.Integers(byte(0), byte(3))), Username: sessionText(ht), IsAuth: sessionFlag(ht), UserType: hegel.Draw(ht, hegel.Integers(byte(0), byte(3))), OldUsername: sessionText(ht), Users: make([]p.PresenceUser, hegel.Draw(ht, hegel.Integers(0, 3)))}
		w := sessionWire{}
		w.put(u.ConvID, u.EventType, u.Sequence, u.Username, u.IsAuth, u.UserType, u.OldUsername, sessionCount(len(u.Users)))
		for i := range u.Users {
			row := p.PresenceUser{Username: sessionText(ht), IsAuthenticated: sessionFlag(ht), UserType: hegel.Draw(ht, hegel.Integers(byte(0), byte(3)))}
			w.put(row.Username, row.IsAuthenticated, row.UserType)
			u.Users[i] = row
		}
		checkSession(ht, w, p.DecodePresenceUpdate, u)
		w = sessionWire{}
		e := p.ErrorResponse{OriginOpcode: p.C_SendMessage, ErrorMessage: sessionText(ht), CorrelationID: sessionCorr(ht)}
		w.put(e.OriginOpcode, e.ErrorMessage, e.CorrelationID)
		checkSession(ht, w, p.DecodeErrorResponse, e)
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestSessionSystem(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		a, b := int64(sessionID(ht)), int64(sessionID(ht))
		w := sessionWire{}
		w.put(a, b)
		checkSession(ht, w, p.DecodePongResponse, p.PongResponse{Timestamp: a, ServerTimestamp: b})
		x, y := sessionCorr(ht), sessionID(ht)
		flag := sessionFlag(ht)
		w.put(x, x+1, x+2, x+3, x+4, x+5, x+6, x+7, x+8, y, y+1, y+2, x+9, x+10, flag, x+11, y+3, y+4, y+5, y+6, y+7, y+8, y+9)
		checkSession(ht, w, p.DecodeStatsResponse, p.StatsResponse{Timestamp: a, ServerTimestamp: b, ThreadID: x, TotalThreads: x + 1, Connections: x + 2, MemoryTotalMB: x + 3, BufferPoolPercent: x + 4, IOPending: x + 5, IORingDepth: x + 6, IORingAvailable: x + 7, IOSQOverflow: x + 8, IOTotalCompletions: y, IOTotalLatencyNS: y + 1, IOLatencyCount: y + 2, SendQueueDepth: x + 9, SendQueueLimit: x + 10, SendBackpressure: flag, SendDropped: x + 11, WALFileSize: y + 3, WALPendingBytes: y + 4, WALRecordCount: y + 5, WALFsyncCount: y + 6, WALTotalFsyncNS: y + 7, WALTotalWriteNS: y + 8, WALWriteCount: y + 9})
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestSessionChat(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		m := p.ChatMessage{ConvID: int64(sessionID(ht)), Sequence: int64(sessionID(ht)), Username: sessionText(ht), Timestamp: int64(sessionID(ht)), ContentType: hegel.Draw(ht, hegel.Integers(byte(0), byte(1))), Content: sessionText(ht)}
		w := sessionWire{}
		w.put(m.ConvID, m.Sequence, m.Username, m.Timestamp, m.ContentType, m.Content)
		checkSession(ht, w, p.DecodeChatMessage, m)
		w = sessionWire{}
		ack := p.AckSendMessage{ClientReqID: sessionCorr(ht), AssignedSeq: uint64(m.Sequence), Timestamp: m.Timestamp}
		w.put(ack.ClientReqID, ack.AssignedSeq, ack.Timestamp)
		checkSession(ht, w, p.DecodeAckSendMessage, ack)
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestSessionRetained(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		corr, count := sessionCorr(ht), hegel.Draw(ht, hegel.Integers(0, 3))
		w := sessionWire{}
		w.put(corr)
		checkSession(ht, w, p.DecodeAckUnsubscribeConvs, p.AckUnsubscribeConvs{CorrelationID: corr})
		w.put(sessionCount(count))
		entries := make([]p.SubscriptionReadyEntry, count)
		for i := range entries {
			e := p.SubscriptionReadyEntry{ConvID: sessionID(ht), HighWaterSeq: sessionID(ht), RetentionCutoffSeq: sessionID(ht)}
			w.put(e.ConvID, e.HighWaterSeq, e.RetentionCutoffSeq)
			entries[i] = e
		}
		checkSession(ht, w, p.DecodeSubscriptionReady, p.SubscriptionReady{CorrelationID: corr, Entries: entries})
		page := p.MessagePage{ConvID: sessionID(ht), Ascending: sessionFlag(ht), HasMore: sessionFlag(ht), Truncated: sessionFlag(ht), HighWaterSeq: sessionID(ht), RetentionCutoffSeq: sessionID(ht), ContinuationCursor: sessionID(ht), CorrelationID: corr, Messages: make([]p.RetainedMessage, count)}
		w = sessionWire{}
		w.put(page.ConvID, page.Ascending, page.HasMore, page.Truncated, page.HighWaterSeq, page.RetentionCutoffSeq, page.ContinuationCursor, corr, sessionCount(count))
		for i := range page.Messages {
			m := p.RetainedMessage{ConvID: page.ConvID, Sequence: sessionID(ht), Username: sessionText(ht), Timestamp: int64(sessionID(ht)), ContentType: hegel.Draw(ht, hegel.Integers(byte(0), byte(1))), Content: sessionText(ht)}
			binary.BigEndian.PutUint64(m.ClientMessageID[:8], sessionID(ht))
			binary.BigEndian.PutUint64(m.ClientMessageID[8:], sessionID(ht))
			w.put(m.ConvID, m.Sequence, m.ClientMessageID, m.Username, m.Timestamp, m.ContentType, m.Content)
			page.Messages[i] = m
		}
		checkSession(ht, w, p.DecodeMessagePage, page)
		for pos := 8; pos <= 10; pos++ {
			bad := bytes.Clone(w.data)
			bad[pos] = 2
			if _, err := p.DecodeMessagePage(bad); err == nil {
				ht.Fatalf("accepted invalid message page flag at %d", pos)
			}
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}
