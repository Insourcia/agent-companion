package main

// agco-comptes sauvegarde <dossier> : copie cohérente de la base (VACUUM INTO, service en marche) et de la racine
// de confiance (racine.json : opérateur NATS, comptes système). Sans elles, aucune équipe ne se reconnecte ni ne
// relit son registre. Garde les SAUVEGARDES_GARDER dernières (14 par défaut).

import (
	"database/sql"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const backupPrefix = "comptes-"

func runBackup(args []string) error {
	if len(args) != 1 {
		return errors.New("usage : agco-comptes sauvegarde <dossier>")
	}
	keep, err := strconv.Atoi(env("SAUVEGARDES_GARDER", "14"))
	if err != nil || keep < 1 {
		return errors.New("SAUVEGARDES_GARDER : entier positif attendu")
	}
	dir, err := backup(dataDir(), args[0], time.Now().UTC(), keep)
	if err != nil {
		return err
	}
	log.Printf("sauvegarde écrite dans %s", dir)
	return nil
}

func backup(data, target string, now time.Time, keep int) (string, error) {
	dir := filepath.Join(target, backupPrefix+now.Format("20060102T150405Z"))
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	db, err := sql.Open("sqlite", filepath.Join(data, "comptes.db"))
	if err != nil {
		return "", err
	}
	defer db.Close()
	out := filepath.Join(dir, "comptes.db")
	if _, err := db.Exec("VACUUM INTO ?", out); err != nil {
		return "", fmt.Errorf("copie de la base : %w", err)
	}
	if err := os.Chmod(out, 0o600); err != nil {
		return "", err
	}
	root, err := os.ReadFile(filepath.Join(data, bootstrapFile))
	if err != nil {
		return "", fmt.Errorf("racine de confiance : %w", err)
	}
	if err := os.WriteFile(filepath.Join(dir, bootstrapFile), root, 0o600); err != nil {
		return "", err
	}
	return dir, prune(target, keep)
}

// prune efface les sauvegardes les plus anciennes au-delà de keep (noms horodatés : l'ordre alphabétique suffit).
func prune(target string, keep int) error {
	entries, err := os.ReadDir(target)
	if err != nil {
		return err
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() && strings.HasPrefix(e.Name(), backupPrefix) {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)
	for len(names) > keep {
		if err := os.RemoveAll(filepath.Join(target, names[0])); err != nil {
			return err
		}
		names = names[1:]
	}
	return nil
}
