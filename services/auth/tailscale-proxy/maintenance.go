package main

import (
	"net"
	"net/http"
	"os"
	"slices"
	"strings"
)

// A configured gate fails closed if its state file disappears or cannot be read.
// Mount the directory, not the file, so operators can replace state atomically.
func maintenanceBoundary(next http.Handler, whois whoIsClient) http.Handler {
	path := os.Getenv("NRC_MAINTENANCE_FILE")
	if path == "" {
		return next
	}
	operators := strings.Split(os.Getenv("NRC_MAINTENANCE_OPERATORS"), ",")
	for i := range operators {
		operators[i] = strings.TrimSpace(operators[i])
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		data, err := os.ReadFile(path)
		mode := strings.TrimSpace(string(data))
		allowed := err == nil && mode == "open"
		if err == nil && mode == "operator" && whois != nil {
			identity, lookupErr := whois.WhoIs(r.Context(), net.JoinHostPort(extractRemoteIP(r), "1"))
			allowed = lookupErr == nil && identity != nil && identity.Node != nil && !identity.Node.IsTagged() &&
				identity.UserProfile != nil && identity.UserProfile.LoginName != "" &&
				slices.Contains(operators, identity.UserProfile.LoginName)
		}
		if !allowed {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("Retry-After", "60")
			http.Error(w, "NRC maintenance", http.StatusServiceUnavailable)
			return
		}
		next.ServeHTTP(w, r)
	})
}
