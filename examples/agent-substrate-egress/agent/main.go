// Copyright Envoy AI Gateway Authors
// SPDX-License-Identifier: Apache-2.0
// The full text of the Apache license is available in the LICENSE file at
// the root of the repo.

// agent is a tiny stand-in for an agent running on Agent Substrate. It holds no
// credentials and knows nothing about Substrate: it calls an OpenAI-compatible
// API and an MCP server at the addresses it is given. Substrate tunnels every
// connection it opens to Agent Router, which decides what the agent may do.
//
// Endpoints (reached through `kubectl ate proxy actor`):
//
//	POST /chat    {"model","stream","headers"}           -> one chat completion
//	POST /mcp     {"method","params","headers"}          -> one MCP call in a new session
//	POST /fetch   {"url","method","headers"}             -> any HTTP request, for the refusal checks
//	GET  /lookup?host=<name>                             -> DNS lookup from inside the sandbox
//	GET  /readyz                                         -> wakeup probe
package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"time"
)

var (
	// Any IP address works: Substrate tunnels the connection to the egress
	// gateway, which ignores where it was going. A name would not work, because
	// an actor without a Substrate egress policy can't resolve one.
	openAIBaseURL = env("OPENAI_BASE_URL", "http://192.0.2.10/v1")
	mcpURL        = env("MCP_URL", "http://192.0.2.10/mcp")
	client        = &http.Client{Timeout: 30 * time.Second}
	// echoHeaders are the response headers worth showing: what the mock
	// upstream received.
	echoHeaders = []string{"x-upstream-auth", "x-upstream-saw-actor-id", "x-ratelimit-limit", "x-ratelimit-remaining", "mcp-session-id"}
)

// result is what every endpoint returns.
type result struct {
	Status  int               `json:"status"` // 0 if the request never got a response
	Error   string            `json:"error,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
	Usage   json.RawMessage   `json:"usage,omitempty"`
	Events  int               `json:"events,omitempty"` // server-sent events, streamed responses only
	Result  json.RawMessage   `json:"result,omitempty"` // MCP JSON-RPC result
	Body    string            `json:"body,omitempty"`   // anything else, truncated
}

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.HandleFunc("POST /chat", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Model   string            `json:"model"`
			Stream  bool              `json:"stream"`
			Headers map[string]string `json:"headers"`
		}
		if !decode(w, r, &req) {
			return
		}
		body := map[string]any{
			"model":    cmp.Or(req.Model, "demo-model"),
			"messages": []map[string]string{{"role": "user", "content": "Say hello."}},
		}
		if req.Stream {
			body["stream"] = true
			body["stream_options"] = map[string]bool{"include_usage": true}
		}
		b, _ := json.Marshal(body)
		writeJSON(w, do(r.Context(), http.MethodPost, openAIBaseURL+"/chat/completions", b, req.Headers))
	})
	mux.HandleFunc("POST /mcp", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method  string            `json:"method"`
			Params  json.RawMessage   `json:"params"`
			Headers map[string]string `json:"headers"`
		}
		if !decode(w, r, &req) {
			return
		}
		writeJSON(w, mcpCall(r.Context(), req.Method, req.Params, req.Headers))
	})
	mux.HandleFunc("POST /fetch", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			URL     string            `json:"url"`
			Method  string            `json:"method"`
			Headers map[string]string `json:"headers"`
		}
		if !decode(w, r, &req) {
			return
		}
		writeJSON(w, do(r.Context(), cmp.Or(req.Method, http.MethodGet), req.URL, nil, req.Headers))
	})
	mux.HandleFunc("GET /lookup", func(w http.ResponseWriter, r *http.Request) {
		host := r.URL.Query().Get("host")
		addrs, err := net.DefaultResolver.LookupHost(r.Context(), host)
		out := map[string]any{"host": host, "addrs": addrs}
		var dnsErr *net.DNSError
		if errors.As(err, &dnsErr) {
			out["error"], out["not_found"] = dnsErr.Error(), dnsErr.IsNotFound
		} else if err != nil {
			out["error"] = err.Error()
		}
		writeJSON(w, out)
	})
	addr := ":" + env("PORT", "80")
	log.Printf("agent listening on %s; OpenAI API at %s, MCP at %s", addr, openAIBaseURL, mcpURL)
	log.Fatal(http.ListenAndServe(addr, mux)) //nolint:gosec // demo server, no timeouts needed
}

// mcpCall opens an MCP session (initialize, notifications/initialized) and
// makes one call in it.
func mcpCall(ctx context.Context, method string, params json.RawMessage, headers map[string]string) result {
	h := map[string]string{"Accept": "application/json, text/event-stream"}
	for k, v := range headers {
		h[k] = v
	}
	init := do(ctx, http.MethodPost, mcpURL, rpc(1, "initialize",
		json.RawMessage(`{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"agent","version":"0"}}`)), h)
	session := init.Headers["mcp-session-id"]
	if session == "" {
		init.Error = cmp.Or(init.Error, "no MCP session")
		return init
	}
	h["Mcp-Session-Id"] = session
	_ = do(ctx, http.MethodPost, mcpURL, rpc(0, "notifications/initialized", nil), h)
	return do(ctx, http.MethodPost, mcpURL, rpc(2, method, params), h)
}

// rpc builds a JSON-RPC message; id 0 makes it a notification.
func rpc(id int, method string, params json.RawMessage) []byte {
	m := map[string]any{"jsonrpc": "2.0", "method": method}
	if id != 0 {
		m["id"] = id
	}
	if len(params) > 0 && string(params) != "null" {
		m["params"] = params
	}
	b, _ := json.Marshal(m)
	return b
}

func do(ctx context.Context, method, url string, body []byte, headers map[string]string) (res result) {
	req, err := http.NewRequestWithContext(ctx, method, url, bytes.NewReader(body))
	if err != nil {
		return result{Error: err.Error()}
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := client.Do(req)
	if err != nil {
		return result{Error: err.Error()}
	}
	defer resp.Body.Close()
	res.Status = resp.StatusCode
	res.Headers = map[string]string{}
	for _, h := range echoHeaders {
		if v := resp.Header.Get(h); v != "" {
			res.Headers[h] = v
		}
	}
	if strings.HasPrefix(resp.Header.Get("Content-Type"), "text/event-stream") {
		readEvents(resp.Body, &res)
		return res
	}
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	var parsed struct {
		Usage  json.RawMessage `json:"usage"`
		Result json.RawMessage `json:"result"`
		Error  json.RawMessage `json:"error"`
	}
	if json.Unmarshal(b, &parsed) == nil && (parsed.Usage != nil || parsed.Result != nil || parsed.Error != nil) {
		res.Usage, res.Result = parsed.Usage, parsed.Result
		if parsed.Error != nil {
			res.Error = string(parsed.Error)
		}
		return res
	}
	res.Body = truncate(string(b))
	return res
}

// readEvents reads a server-sent event stream: chat completion chunks (the
// last one carries usage) or MCP JSON-RPC messages.
func readEvents(r io.Reader, res *result) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok || data == "[DONE]" {
			continue
		}
		res.Events++
		var chunk struct {
			Usage  json.RawMessage `json:"usage"`
			Result json.RawMessage `json:"result"`
			Error  json.RawMessage `json:"error"`
		}
		if json.Unmarshal([]byte(data), &chunk) != nil {
			continue
		}
		if len(chunk.Usage) > 0 && string(chunk.Usage) != "null" {
			res.Usage = chunk.Usage
		}
		if chunk.Result != nil {
			res.Result = chunk.Result
		}
		if chunk.Error != nil {
			res.Error = string(chunk.Error)
		}
	}
	if err := sc.Err(); err != nil {
		res.Error = err.Error()
	}
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(r.Body).Decode(v); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return false
	}
	return true
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}

func truncate(s string) string {
	const limit = 300
	if len(s) > limit {
		return s[:limit] + "..."
	}
	return strings.TrimSpace(s)
}

func env(key, def string) string { return cmp.Or(os.Getenv(key), def) }
