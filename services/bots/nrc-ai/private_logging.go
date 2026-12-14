package main

import (
	"fmt"
	"log/slog"
)

// Provider errors, NRC errors and tool arguments can echo personal content.
// Apply this allowlist at the process sink, including background I/O goroutines
// without a request context. New attributes are private unless reviewed here.
func metadataLogAttr(groups []string, a slog.Attr) slog.Attr {
	if len(groups) != 0 {
		return slog.Attr{}
	}
	if a.Key == "error" {
		return slog.String("error_type", fmt.Sprintf("%T", a.Value.Any()))
	}
	switch a.Key {
	// These generic keys are safe only for fixed Chronicle classifications
	// and integer measurements, never arbitrary provider or tool text.
	case "reason":
		switch a.Value.Any() {
		case "http", "refusal", "missing_usage", "usage_profile", "usage_reservation", "invalid_output",
			"response_encoding", "response_envelope", "response_incomplete", "response_message", "response_content", "response_items":
			return a
		}
	case "category":
		category, ok := a.Value.Any().(string)
		if ok && category == chronicleHTTPCategory(category) {
			return a
		}
		switch category {
		case "invalid output size or truncation", "invalid output object", "duplicate output field", "invalid output value",
			"unknown output field", "invalid output type", "invalid output sources or summary", "invalid output outcome":
			return a
		}
	case "http_status", "response_bytes", "output_bytes", "content_count", "item_count", "answer_count",
		"input_bound", "reserved_input_tokens", "input_tokens", "output_tokens":
		if a.Value.Kind() == slog.KindInt64 || a.Value.Kind() == slog.KindUint64 {
			return a
		}
	case slog.TimeKey, slog.LevelKey, slog.MessageKey,
		"request_id", "provider", "model", "phase", "duration_ms", "status", "cancelled",
		"attempt", "attempts", "max_attempts", "delay", "failed", "tool", "workspace", "conv_id",
		"reasoning_tokens", "cache_read_tokens", "cache_creation_tokens", "finish_reason",
		"context_before", "context_after", "context_limit", "context_forced",
		"count", "has_more", "origin_opcode", "correlation_id", "timeout", "new_client",
		"port", "llm_provider", "llm_model", "llm_max_output_tokens":
		return a
	}
	return slog.Attr{}
}
