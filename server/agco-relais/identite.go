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
)

// chargerCle lit la clé d'identité du relais, ou la crée au premier lancement.
// L'identifiant de pair qui en découle est inscrit dans chaque app : perdre la clé
// oblige à redistribuer l'adresse du relais. Elle se sauvegarde, elle ne se partage pas.
func chargerCle(chemin string) (crypto.PrivKey, error) {
	b, err := os.ReadFile(chemin)
	if err == nil {
		if st, e := os.Stat(chemin); e == nil && st.Mode().Perm()&0o077 != 0 {
			log.Printf("attention : %s est lisible par d'autres comptes (%v), à passer en 0600", chemin, st.Mode().Perm())
		}
		return crypto.UnmarshalPrivateKey(b)
	}
	if !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	k, _, err := crypto.GenerateEd25519Key(rand.Reader)
	if err != nil {
		return nil, err
	}
	b, err = crypto.MarshalPrivateKey(k)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(chemin), 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(chemin, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, fmt.Errorf("création de la clé : %w", err)
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return nil, err
	}
	if err := f.Close(); err != nil {
		return nil, err
	}
	log.Printf("nouvelle identité créée dans %s", chemin)
	return k, nil
}
