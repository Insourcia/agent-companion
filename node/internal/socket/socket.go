// Package socket serves the node's local API on a Unix socket, one JSON message
// per line, like agcod (docs/spec-v1.md §6): this is how the daemon talks to the
// node. The socket is created with the user's permissions (600): other accounts
// on the machine cannot connect to it.
package socket

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"sync"
)

// Request is a client's call.
type Request struct {
	ID     int64           `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params,omitempty"`
}

// Response is the node's answer.
type Response struct {
	ID     int64  `json:"id"`
	Result any    `json:"result,omitempty"`
	Error  string `json:"error,omitempty"`
}

// Handler serves one method.
type Handler func(ctx context.Context, params json.RawMessage) (any, error)

// Server is the local API.
type Server struct {
	mu      sync.RWMutex
	methods map[string]Handler
}

func New() *Server { return &Server{methods: map[string]Handler{}} }

// Handle registers a method.
func (s *Server) Handle(name string, h Handler) {
	s.mu.Lock()
	s.methods[name] = h
	s.mu.Unlock()
}

// Listen opens the socket at the given path and serves until the context is cancelled.
func (s *Server) Listen(ctx context.Context, path string) error {
	if len(path) > 103 {
		return fmt.Errorf("socket path too long (%d characters, 103 at most): %s; pick a shorter one with AGCO_NODE_SOCKET", len(path), path)
	}
	if c, err := net.Dial("unix", path); err == nil {
		c.Close()
		return fmt.Errorf("a node is already listening on %s", path)
	}
	_ = os.Remove(path)
	old := umask(0o177)
	ln, err := net.Listen("unix", path)
	umask(old)
	if err != nil {
		return err
	}
	_ = os.Chmod(path, 0o600)
	go func() { <-ctx.Done(); ln.Close() }()
	for {
		c, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		go s.serve(ctx, c)
	}
}

// serve handles a connection's requests in order. The context passed to the
// methods is cancelled when the client closes the connection: a long wait
// ("arrival") does not outlive the client that asked for it, and does not take
// an arrival that client will never read.
func (s *Server) serve(ctx context.Context, c net.Conn) {
	defer c.Close()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	lines := make(chan []byte)
	go func() {
		defer cancel()
		defer close(lines)
		r := bufio.NewReaderSize(c, 64<<10)
		for {
			b, err := r.ReadBytes('\n')
			if len(b) > 0 {
				select {
				case lines <- b:
				case <-ctx.Done():
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()
	enc := json.NewEncoder(c)
	for b := range lines {
		var q Request
		if e := json.Unmarshal(b, &q); e != nil {
			_ = enc.Encode(Response{Error: "unreadable request: " + e.Error()})
			continue
		}
		s.mu.RLock()
		h := s.methods[q.Method]
		s.mu.RUnlock()
		if h == nil {
			_ = enc.Encode(Response{ID: q.ID, Error: "unknown method: " + q.Method})
			continue
		}
		res, e := h(ctx, q.Params)
		if e != nil {
			_ = enc.Encode(Response{ID: q.ID, Error: e.Error()})
			continue
		}
		if err := enc.Encode(Response{ID: q.ID, Result: res}); err != nil {
			return
		}
	}
}

// Call is the client: one request, one response, decoded into out.
func Call(path, method string, params, out any) error {
	c, err := net.Dial("unix", path)
	if err != nil {
		return fmt.Errorf("node unreachable (%s): %w", path, err)
	}
	defer c.Close()
	var raw json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		raw = b
	}
	if err := json.NewEncoder(c).Encode(Request{ID: 1, Method: method, Params: raw}); err != nil {
		return err
	}
	b, err := bufio.NewReader(c).ReadBytes('\n')
	if err != nil {
		return err
	}
	var resp struct {
		Result json.RawMessage `json:"result"`
		Error  string          `json:"error"`
	}
	if err := json.Unmarshal(b, &resp); err != nil {
		return err
	}
	if resp.Error != "" {
		return errors.New(resp.Error)
	}
	if out != nil && len(resp.Result) > 0 {
		return json.Unmarshal(resp.Result, out)
	}
	return nil
}
