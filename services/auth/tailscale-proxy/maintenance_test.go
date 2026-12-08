package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"tailscale.com/client/tailscale/apitype"
	"tailscale.com/tailcfg"
)

func TestMaintenancePublicGateway(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state")
	t.Setenv("NRC_MAINTENANCE_FILE", state)
	t.Setenv("NRC_MAINTENANCE_OPERATORS", "operator@example.test")
	identity := fakeWhoIsClient{response: &apitype.WhoIsResponse{
		Node: &tailcfg.Node{}, UserProfile: &tailcfg.UserProfile{LoginName: "operator@example.test"},
	}}
	upstream := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNoContent) })
	policy, err := parseWorkspacePolicy(`{"private":{"owner":"someone-else@example.test"}}`)
	if err != nil {
		t.Fatal(err)
	}
	request := func(handler http.Handler, method, path string, want int) {
		t.Helper()
		r := httptest.NewRequest(method, path, nil)
		r.Header.Set("X-Tailscale-User", "operator@example.test")
		r.Header.Set("X-Forwarded-For", "100.1.2.3")
		r.Header.Set("Authorization", "Bearer forged")
		if path == "/workspace1" || path == "/private" {
			r.Header.Set("Upgrade", "websocket")
			r.Header.Set("Connection", "upgrade")
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("%s %s: status %d, want %d", method, path, w.Code, want)
		}
		if want == http.StatusServiceUnavailable && (w.Header().Get("Cache-Control") != "no-store" || w.Header().Get("Retry-After") != "60") {
			t.Fatal("maintenance replies must not be cached and must advertise retry")
		}
	}
	handler := proxyHandler(upstream, identity, policy)
	for _, mode := range []string{"", "invalid", "closed"} {
		if mode != "" {
			if err := os.WriteFile(state, []byte(mode), 0600); err != nil {
				t.Fatal(err)
			}
		}
		for _, path := range []string{"/", "/workspace1", "/upload", "/exports", "/files/id", "/api/users", "/publish/api/drafts", "/newsletter/api/jobs", "/calls/ws/workspace1", "/monitoring/history/x", "/ai/ask", "/search"} {
			request(handler, http.MethodGet, path, http.StatusServiceUnavailable)
			request(handler, http.MethodPost, path, http.StatusServiceUnavailable)
		}
	}
	if err := os.WriteFile(state, []byte("operator"), 0600); err != nil {
		t.Fatal(err)
	}
	request(handler, http.MethodGet, "/", http.StatusNoContent)
	request(handler, http.MethodGet, "/private", http.StatusForbidden)
	for _, bad := range []fakeWhoIsClient{
		{response: &apitype.WhoIsResponse{Node: &tailcfg.Node{}, UserProfile: &tailcfg.UserProfile{LoginName: "other@example.test"}}},
		{response: &apitype.WhoIsResponse{Node: &tailcfg.Node{Tags: []string{"tag:operator"}}, UserProfile: identity.response.UserProfile}},
		{response: &apitype.WhoIsResponse{UserProfile: identity.response.UserProfile}},
		{err: fmt.Errorf("WhoIs unavailable")},
	} {
		request(proxyHandler(upstream, bad, policy), http.MethodGet, "/", http.StatusServiceUnavailable)
	}
	// The same handler must observe atomic replacements, not keep stale open state.
	next := state + ".next"
	if err := os.WriteFile(next, []byte("open"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(next, state); err != nil {
		t.Fatal(err)
	}
	request(proxyHandler(upstream, fakeWhoIsClient{}, nil), http.MethodGet, "/", http.StatusNoContent)
	if err := os.Remove(state); err != nil {
		t.Fatal(err)
	}
	request(handler, http.MethodGet, "/", http.StatusServiceUnavailable)
	t.Setenv("NRC_MAINTENANCE_FILE", "")
	request(proxyHandler(upstream, fakeWhoIsClient{}, nil), http.MethodGet, "/", http.StatusNoContent)
}

func TestMaintenancePrivateListenerHasNoOperatorBypass(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state")
	t.Setenv("NRC_MAINTENANCE_FILE", state)
	t.Setenv("NRC_MAINTENANCE_OPERATORS", "operator@example.test")
	handler := maintenanceBoundary(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNoContent) }), nil)
	for _, tc := range []struct {
		mode string
		want int
	}{{"operator", 503}, {"closed", 503}, {"open", 204}} {
		if err := os.WriteFile(state, []byte(tc.mode), 0600); err != nil {
			t.Fatal(err)
		}
		w := httptest.NewRecorder()
		r := httptest.NewRequest(http.MethodPost, "/upload?workspace=workspace1", nil)
		r.Header.Set("Authorization", "Bearer bot-secret")
		handler.ServeHTTP(w, r)
		if w.Code != tc.want {
			t.Fatalf("%s: status %d, want %d", tc.mode, w.Code, tc.want)
		}
	}
}
