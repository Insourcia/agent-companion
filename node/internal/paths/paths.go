// Package paths gives the node's locations: data directory and local socket.
package paths

import (
	"os"
	"path/filepath"
	"runtime"
)

// Data is the directory where the node keeps its identity, its relay list and
// its socket. AGCO_NODE_DATA overrides it (tests, two nodes on one machine).
func Data() (string, error) {
	if d := os.Getenv("AGCO_NODE_DATA"); d != "" {
		return d, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	if runtime.GOOS == "darwin" {
		return filepath.Join(home, "Library", "Application Support", "AgentCompanion", "node"), nil
	}
	if x := os.Getenv("XDG_DATA_HOME"); x != "" {
		return filepath.Join(x, "agent-companion", "node"), nil
	}
	return filepath.Join(home, ".local", "share", "agent-companion", "node"), nil
}

// EnsureData creates the data directory with mode 700 and returns it.
func EnsureData() (string, error) {
	d, err := Data()
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(d, 0o700); err != nil {
		return "", err
	}
	return d, nil
}

// Socket is the path of the node's local Unix socket. AGCO_NODE_SOCKET overrides it.
func Socket() (string, error) {
	if s := os.Getenv("AGCO_NODE_SOCKET"); s != "" {
		return s, nil
	}
	d, err := Data()
	if err != nil {
		return "", err
	}
	return filepath.Join(d, "node.sock"), nil
}
