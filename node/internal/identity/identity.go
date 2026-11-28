// Package identity keeps the node's device key. The libp2p peer ID is derived
// from it: it is how the other peers know this machine.
package identity

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/peer"
)

const keyFile = "identity.key"

// Identity is the device's private key and its peer ID.
type Identity struct {
	Key crypto.PrivKey
	ID  peer.ID
}

// Load reads the key from the data directory, or creates it (Ed25519, file mode 600).
func Load(dir string) (*Identity, error) {
	p := filepath.Join(dir, keyFile)
	b, err := os.ReadFile(p)
	switch {
	case err == nil:
		k, err := crypto.UnmarshalPrivateKey(b)
		if err != nil {
			return nil, fmt.Errorf("unreadable device key (%s): %w", p, err)
		}
		return fromKey(k)
	case errors.Is(err, fs.ErrNotExist):
		k, _, err := crypto.GenerateEd25519Key(nil)
		if err != nil {
			return nil, err
		}
		raw, err := crypto.MarshalPrivateKey(k)
		if err != nil {
			return nil, err
		}
		if err := writeAtomic(p, raw, 0o600); err != nil {
			return nil, err
		}
		return fromKey(k)
	default:
		return nil, err
	}
}

func fromKey(k crypto.PrivKey) (*Identity, error) {
	id, err := peer.IDFromPrivateKey(k)
	if err != nil {
		return nil, err
	}
	return &Identity{Key: k, ID: id}, nil
}

func writeAtomic(p string, b []byte, mode os.FileMode) error {
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, b, mode); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}
