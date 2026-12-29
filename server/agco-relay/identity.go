package main

import (
	"crypto/rand"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"

	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/peer"
)

// identityFile is the name of the relay's private key in its data directory.
const identityFile = "identity.key"

// readKey reads an existing identity key, and never creates one.
func readKey(path string) (crypto.PrivKey, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if st, e := os.Stat(path); e == nil && st.Mode().Perm()&0o077 != 0 {
		log.Printf("warning: %s is readable by other accounts (%v), set it to 0600", path, st.Mode().Perm())
	}
	return crypto.UnmarshalPrivateKey(b)
}

// loadOrCreateKey reads the relay's identity key, or creates it on first run.
// The peer ID derived from it is built into every app: losing the key means
// redistributing the relay address. Back it up, never share it.
func loadOrCreateKey(path string) (crypto.PrivKey, error) {
	k, err := readKey(path)
	if err == nil || !errors.Is(err, fs.ErrNotExist) {
		return k, err
	}
	k, _, err = crypto.GenerateEd25519Key(rand.Reader)
	if err != nil {
		return nil, err
	}
	b, err := crypto.MarshalPrivateKey(k)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, fmt.Errorf("creating the key: %w", err)
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return nil, err
	}
	if err := f.Close(); err != nil {
		return nil, err
	}
	log.Printf("new identity created in %s", path)
	return k, nil
}

func peerIDOf(k crypto.PrivKey) (peer.ID, error) { return peer.IDFromPrivateKey(k) }
