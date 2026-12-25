package client

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestRecoveryScope(t *testing.T) {
	digest := strings.Repeat("0123456789abcdef", 4)
	for _, tc := range []struct {
		name   string
		values []string
		want   string
		reject bool
	}{
		{"valid", []string{digest}, digest, false},
		{"missing", nil, "", false},
		{"short", []string{digest[:63]}, "", false},
		{"long", []string{digest + "0"}, "", false},
		{"uppercase", []string{strings.ToUpper(digest)}, "", false},
		{"nonhex", []string{"g" + digest[1:]}, "", false},
		{"duplicate", []string{digest, digest}, "", false},
		{"combined", []string{digest + ", " + digest}, "", false},
		{"failed handshake", []string{digest}, "", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				for _, value := range tc.values {
					w.Header().Add("X-NRC-Recovery-Scope", value)
				}
				if tc.reject {
					w.WriteHeader(http.StatusForbidden)
					return
				}
				var upgrader websocket.Upgrader
				conn, err := upgrader.Upgrade(w, r, w.Header())
				if err != nil {
					t.Error(err)
					return
				}
				conn.Close()
			}))
			defer server.Close()
			c := New("ws"+strings.TrimPrefix(server.URL, "http")+"/", "team")
			defer c.Close()
			if err := c.Connect(t.Context()); (err != nil) != tc.reject {
				t.Fatalf("Connect: %v", err)
			}
			if got := c.RecoveryScope(); got != tc.want {
				t.Errorf("scope %q, want %q", got, tc.want)
			}
		})
	}
}
