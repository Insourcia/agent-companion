package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestSauvegardeCoherenteEtRotation(t *testing.T) {
	data, target := t.TempDir(), t.TempDir()
	s, err := openStore(filepath.Join(data, "comptes.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if _, err := s.ensureAccount("nina@exemple.fr"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(data, bootstrapFile), []byte(`{"racine":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	t0 := time.Date(2026, 11, 24, 3, 0, 0, 0, time.UTC)
	var last string
	for i := 0; i < 4; i++ {
		if last, err = backup(data, target, t0.Add(time.Duration(i)*24*time.Hour), 3); err != nil {
			t.Fatal(err)
		}
	}
	entries, _ := os.ReadDir(target)
	if len(entries) != 3 {
		t.Fatalf("%d sauvegardes gardées, attendu 3", len(entries))
	}
	// La copie s'ouvre seule et contient le compte, service toujours ouvert sur l'original.
	c, err := openStore(filepath.Join(last, "comptes.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.accountByEmail("nina@exemple.fr"); err != nil {
		t.Errorf("compte absent de la copie : %v", err)
	}
	if b, _ := os.ReadFile(filepath.Join(last, bootstrapFile)); string(b) != `{"racine":1}` {
		t.Error("racine absente de la sauvegarde")
	}
}
