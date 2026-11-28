package socket

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestRoundTripAndPermissions(t *testing.T) {
	// Short path: a Unix socket path is at most 103 characters on macOS.
	d, err := os.MkdirTemp("", "ns")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(d) })
	path := filepath.Join(d, "s")
	srv := New()
	srv.Handle("echo", func(_ context.Context, p json.RawMessage) (any, error) {
		var q struct{ Text string }
		if err := json.Unmarshal(p, &q); err != nil {
			return nil, err
		}
		return q, nil
	})
	srv.Handle("broken", func(context.Context, json.RawMessage) (any, error) { return nil, errors.New("out of order") })
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() { _ = srv.Listen(ctx, path) }()
	for i := 0; i < 50; i++ {
		if _, err := os.Stat(path); err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	st, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("socket mode %v: other accounts could connect", st.Mode().Perm())
	}
	var r struct{ Text string }
	if err := Call(path, "echo", map[string]string{"text": "hello"}, &r); err != nil || r.Text != "hello" {
		t.Fatalf("echo: %q, %v", r.Text, err)
	}
	if err := Call(path, "broken", nil, nil); err == nil || err.Error() != "out of order" {
		t.Fatalf("expected error \"out of order\", got %v", err)
	}
	if err := Call(path, "unknown", nil, nil); err == nil {
		t.Fatal("an unknown method must answer with an error")
	}
	if err := srv.Listen(ctx, path); err == nil {
		t.Fatal("a second node must not take over the socket of a running node")
	}
}

// A long wait stops when the client closes the connection.
func TestWaitCancelledOnClose(t *testing.T) {
	d, err := os.MkdirTemp("", "ns")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(d) })
	path := filepath.Join(d, "s")
	srv := New()
	done := make(chan error, 1)
	srv.Handle("wait", func(ctx context.Context, _ json.RawMessage) (any, error) {
		<-ctx.Done()
		done <- ctx.Err()
		return nil, ctx.Err()
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() { _ = srv.Listen(ctx, path) }()
	var c net.Conn
	for i := 0; i < 50; i++ {
		if c, err = net.Dial("unix", path); err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write([]byte(`{"id":1,"method":"wait"}` + "\n")); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	c.Close()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("wait ended by %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the wait outlived the client")
	}
}
