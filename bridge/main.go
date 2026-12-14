// Command ma3-mcp-bridge connects an MCP client that only speaks stdio
// (for example Claude Desktop) to the grandMA3 MCP plugin, which speaks
// Streamable HTTP.
//
// It reads newline-delimited JSON-RPC messages from stdin, POSTs each one to
// the plugin endpoint and writes every JSON-RPC message from the response to
// stdout, one per line. Only JSON-RPC goes to stdout; all logging goes to
// stderr. The Mcp-Session-Id returned by initialize is sent with every later
// request.
//
// Standard library only, so it cross-compiles to a single static binary.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"mime"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

var version = "0.1.0" // overridden by -ldflags "-X main.version=..."

const defaultURL = "http://127.0.0.1:8765/mcp"

type bridge struct {
	url    string
	token  string
	client *http.Client
	out    *bufio.Writer
	outMu  sync.Mutex

	mu              sync.Mutex
	sessionID       string
	protocolVersion string
}

func main() {
	urlFlag := flag.String("url", "", "MCP endpoint of the grandMA3 plugin (env MA3_MCP_URL, default "+defaultURL+")")
	timeout := flag.Duration("timeout", 60*time.Second, "timeout per request")
	tokenFlag := flag.String("token", "", "bearer token for network mode (env MA3_MCP_TOKEN); sent as Authorization header")
	showVersion := flag.Bool("version", false, "print version and exit")
	flag.Parse()

	log.SetOutput(os.Stderr)
	log.SetFlags(log.LstdFlags)
	log.SetPrefix("ma3-mcp-bridge: ")

	if *showVersion {
		fmt.Fprintln(os.Stderr, "ma3-mcp-bridge", version)
		return
	}

	url := *urlFlag
	if url == "" {
		url = os.Getenv("MA3_MCP_URL")
	}
	if url == "" {
		url = defaultURL
	}

	token := *tokenFlag
	if token == "" {
		token = os.Getenv("MA3_MCP_TOKEN")
	}

	b := &bridge{
		url:    url,
		token:  token,
		client: &http.Client{Timeout: *timeout},
		out:    bufio.NewWriter(os.Stdout),
	}
	log.Printf("version %s, forwarding stdio to %s", version, url)

	if err := b.run(os.Stdin); err != nil {
		log.Printf("stopped: %v", err)
		os.Exit(1)
	}
	b.closeSession()
}

// run reads stdin line by line until EOF. Requests are handled in order, one
// at a time: the plugin serves one request after another anyway.
func (b *bridge) run(in io.Reader) error {
	r := bufio.NewReaderSize(in, 1<<20)
	for {
		line, err := r.ReadBytes('\n')
		if len(bytes.TrimSpace(line)) > 0 {
			b.forward(bytes.TrimSpace(line))
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}

// rpcHeader holds the fields the bridge needs to look at.
type rpcHeader struct {
	ID     json.RawMessage `json:"id,omitempty"`
	Method string          `json:"method,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
}

func (b *bridge) forward(msg []byte) {
	var head rpcHeader
	if err := json.Unmarshal(msg, &head); err != nil {
		// Not a JSON object (or a batch): let the server answer it.
		head = rpcHeader{}
	}
	isRequest := len(head.ID) > 0 && string(head.ID) != "null" && head.Method != ""

	req, err := http.NewRequest(http.MethodPost, b.url, bytes.NewReader(msg))
	if err != nil {
		b.failRequest(head, isRequest, err)
		return
	}
	req.Header.Set("Content-Type", "application/json")
	if b.token != "" {
		req.Header.Set("Authorization", "Bearer "+b.token)
	}
	req.Header.Set("Accept", "application/json, text/event-stream")
	b.mu.Lock()
	if b.sessionID != "" {
		req.Header.Set("Mcp-Session-Id", b.sessionID)
	}
	if b.protocolVersion != "" {
		req.Header.Set("MCP-Protocol-Version", b.protocolVersion)
	}
	b.mu.Unlock()

	resp, err := b.client.Do(req)
	if err != nil {
		b.failRequest(head, isRequest, err)
		return
	}
	defer resp.Body.Close()

	if sid := resp.Header.Get("Mcp-Session-Id"); sid != "" {
		b.mu.Lock()
		if b.sessionID != sid {
			log.Printf("session %s", sid)
		}
		b.sessionID = sid
		b.mu.Unlock()
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
	if err != nil {
		b.failRequest(head, isRequest, err)
		return
	}

	if resp.StatusCode == http.StatusAccepted || len(bytes.TrimSpace(body)) == 0 {
		if resp.StatusCode >= 400 {
			b.failRequest(head, isRequest, fmt.Errorf("HTTP %d", resp.StatusCode))
		}
		return
	}

	mediaType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	var messages [][]byte
	if mediaType == "text/event-stream" {
		messages = parseSSE(body)
	} else {
		messages = [][]byte{body}
	}

	wrote := false
	for _, m := range messages {
		var compact bytes.Buffer
		if err := json.Compact(&compact, m); err != nil {
			log.Printf("ignoring non-JSON response (HTTP %d): %.200s", resp.StatusCode, m)
			continue
		}
		if head.Method == "initialize" {
			b.rememberProtocol(compact.Bytes())
		}
		b.write(compact.Bytes())
		wrote = true
	}
	if !wrote && resp.StatusCode >= 400 {
		b.failRequest(head, isRequest, fmt.Errorf("HTTP %d: %.200s", resp.StatusCode, body))
	}
}

func (b *bridge) rememberProtocol(msg []byte) {
	var r struct {
		Result struct {
			ProtocolVersion string `json:"protocolVersion"`
		} `json:"result"`
	}
	if json.Unmarshal(msg, &r) == nil && r.Result.ProtocolVersion != "" {
		b.mu.Lock()
		b.protocolVersion = r.Result.ProtocolVersion
		b.mu.Unlock()
		log.Printf("protocol %s", r.Result.ProtocolVersion)
	}
}

// failRequest answers a request with a JSON-RPC error so the client does not
// wait forever when grandMA3 or the plugin is not reachable.
func (b *bridge) failRequest(head rpcHeader, isRequest bool, err error) {
	log.Printf("request failed: %v", err)
	if !isRequest {
		return
	}
	resp := map[string]any{
		"jsonrpc": "2.0",
		"id":      head.ID,
		"error": map[string]any{
			"code":    -32000,
			"message": "grandMA3 MCP plugin not reachable at " + b.url + " (is grandMA3 running and the plugin started?): " + err.Error(),
		},
	}
	data, mErr := json.Marshal(resp)
	if mErr != nil {
		log.Printf("marshal error: %v", mErr)
		return
	}
	b.write(data)
}

func (b *bridge) write(msg []byte) {
	b.outMu.Lock()
	defer b.outMu.Unlock()
	b.out.Write(msg)
	b.out.WriteByte('\n')
	if err := b.out.Flush(); err != nil {
		log.Printf("stdout: %v", err)
	}
}

// closeSession tells the server the session is over (best effort).
func (b *bridge) closeSession() {
	b.mu.Lock()
	sid := b.sessionID
	b.mu.Unlock()
	if sid == "" {
		return
	}
	req, err := http.NewRequest(http.MethodDelete, b.url, nil)
	if err != nil {
		return
	}
	req.Header.Set("Mcp-Session-Id", sid)
	if b.token != "" {
		req.Header.Set("Authorization", "Bearer "+b.token)
	}
	c := &http.Client{Timeout: 2 * time.Second}
	if resp, err := c.Do(req); err == nil {
		resp.Body.Close()
	}
}

// parseSSE extracts the data of each event from a text/event-stream body.
func parseSSE(body []byte) [][]byte {
	var out [][]byte
	var data []string
	flush := func() {
		if len(data) > 0 {
			out = append(out, []byte(strings.Join(data, "\n")))
			data = nil
		}
	}
	sc := bufio.NewScanner(bytes.NewReader(body))
	sc.Buffer(make([]byte, 64*1024), 64<<20)
	for sc.Scan() {
		line := strings.TrimRight(sc.Text(), "\r")
		switch {
		case line == "":
			flush()
		case strings.HasPrefix(line, "data:"):
			data = append(data, strings.TrimPrefix(strings.TrimPrefix(line, "data:"), " "))
		}
	}
	flush()
	return out
}
