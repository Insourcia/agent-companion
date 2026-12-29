// agco-comptes : service de comptes de l'espace d'équipe Agent Companion.
//
//	agco-comptes init   crée la racine de confiance et la configuration de nats-server
//	agco-comptes serve  sert l'API des comptes et l'auth callout NATS
//	agco-comptes sauvegarde <dossier>  copie cohérente de la base et de la racine de confiance
//
// Réglages par variables d'environnement, voir deploy/README.md.
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func env(k, def string) string {
	if v := strings.TrimSpace(os.Getenv(k)); v != "" {
		return v
	}
	return def
}

func main() {
	log.SetFlags(log.LstdFlags | log.LUTC)
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage : agco-comptes init|serve|sauvegarde")
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "init":
		err = runInit()
	case "serve":
		err = runServe()
	case "sauvegarde":
		err = runBackup(os.Args[2:])
	default:
		err = fmt.Errorf("commande inconnue : %s", os.Args[1])
	}
	if err != nil {
		log.Fatal(err)
	}
}

func dataDir() string { return env("DONNEES", "/data") }

func runInit() error {
	conf := env("NATS_CONF", "/conf/nats.conf")
	_, created, err := initRoot(dataDir(), conf, env("NATS_STOCKAGE", "/data"))
	if err != nil {
		return err
	}
	if created {
		log.Printf("racine créée dans %s, configuration NATS écrite dans %s", dataDir(), conf)
	} else {
		log.Printf("racine existante gardée (%s), configuration NATS réécrite dans %s", dataDir(), conf)
	}
	return nil
}

func mailerFromEnv() (Mailer, error) {
	switch env("MAIL", "smtp") {
	case "journal":
		log.Printf("ATTENTION : MAIL=journal, les codes sont écrits dans le journal au lieu d'être envoyés (essai local seulement)")
		return JournalMailer{}, nil
	case "smtp":
		port, err := strconv.Atoi(env("SMTP_PORT", "587"))
		if err != nil {
			return nil, fmt.Errorf("SMTP_PORT : %w", err)
		}
		m := SMTPMailer{Host: env("SMTP_HOTE", ""), Port: port, User: env("SMTP_UTILISATEUR", ""), Password: os.Getenv("SMTP_MOT_DE_PASSE"), From: env("SMTP_EXPEDITEUR", "")}
		if m.Host == "" || m.From == "" {
			return nil, errors.New("SMTP_HOTE et SMTP_EXPEDITEUR sont requis (ou MAIL=journal pour un essai local)")
		}
		return m, nil
	default:
		return nil, fmt.Errorf("MAIL attendu : smtp ou journal")
	}
}

func runServe() error {
	root, err := loadBootstrap(dataDir())
	if err != nil {
		return fmt.Errorf("racine absente, lancer « agco-comptes init » d'abord : %w", err)
	}
	store, err := openStore(filepath.Join(dataDir(), "comptes.db"))
	if err != nil {
		return err
	}
	defer store.Close()
	mail, err := mailerFromEnv()
	if err != nil {
		return err
	}
	owner := normalizeEmail(env("PROPRIETAIRE", ""))
	if owner == "" {
		return errors.New("PROPRIETAIRE (e-mail du propriétaire de l'instance) est requis")
	}
	public := env("NATS_URL_PUBLIQUE", "nats://localhost:4222")
	if err := checkPublicNATSURL(public); err != nil {
		return fmt.Errorf("NATS_URL_PUBLIQUE=%q : %w", public, err)
	}
	cfg := Config{
		PublicNATSURL: public,
		OpenSignups:   env("INSCRIPTIONS", "invitation") == "ouvertes",
		Owner:         owner,
		ServerName:    env("NOM_SERVEUR", "l'espace Agent Companion"),
		CodeTTL:       10 * time.Minute,
		InviteTTL:     7 * 24 * time.Hour,
		UpdatesDir:    env("MISES_A_JOUR", ""),
	}
	ns := &NATSSide{root: root, store: store, url: env("NATS_URL", "nats://nats:4222"), quotas: defaultQuotas, log: log.Printf}
	if err := waitFor(func() error {
		if err := ns.start(); err != nil {
			ns.stop()
			ns.sys, ns.svc, ns.auth = nil, nil, nil
			return err
		}
		return nil
	}, 60*time.Second); err != nil {
		return err
	}
	defer ns.stop()
	api := &API{cfg: cfg, store: store, nats: ns, mail: mail, root: root}
	srv := &http.Server{Addr: env("ECOUTE", ":8080"), Handler: api.routes(), ReadHeaderTimeout: 10 * time.Second}
	go func() {
		log.Printf("agco-comptes à l'écoute sur %s (inscriptions %s)", srv.Addr, map[bool]string{true: "ouvertes", false: "sur invitation"}[cfg.OpenSignups])
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatal(err)
		}
	}()
	quit := make(chan os.Signal, 1)
	signal.Notify(quit, os.Interrupt, syscall.SIGTERM)
	<-quit
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return srv.Shutdown(ctx)
}

// waitFor réessaie le temps que nats-server démarre.
func waitFor(f func() error, limit time.Duration) error {
	deadline := time.Now().Add(limit)
	for {
		err := f()
		if err == nil || time.Now().After(deadline) {
			return err
		}
		log.Printf("en attente de NATS : %v", err)
		time.Sleep(2 * time.Second)
	}
}
