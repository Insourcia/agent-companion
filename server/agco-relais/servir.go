package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(s string) error { *m = append(*m, s); return nil }

// ecouteParDefaut : 443 en TCP (TCP brut et WebSocket chiffré sur le même port) et
// en QUIC, pour traverser les réseaux qui ne laissent sortir que le web. 4001 est
// le port habituel de libp2p.
var ecouteParDefaut = []string{
	"/ip4/0.0.0.0/tcp/443", "/ip4/0.0.0.0/tcp/443/tls/ws", "/ip4/0.0.0.0/udp/443/quic-v1",
	"/ip6/::/tcp/443", "/ip6/::/tcp/443/tls/ws", "/ip6/::/udp/443/quic-v1",
	"/ip4/0.0.0.0/tcp/4001", "/ip4/0.0.0.0/udp/4001/quic-v1",
	"/ip6/::/tcp/4001", "/ip6/::/udp/4001/quic-v1",
}

// dossierParDefaut : celui de systemd (StateDirectory), sinon un dossier local.
func dossierParDefaut() string {
	if d := os.Getenv("STATE_DIRECTORY"); d != "" {
		return strings.Split(d, ":")[0]
	}
	return "agco-relais-donnees"
}

func cmdID(args []string) error {
	fs := flag.NewFlagSet("id", flag.ContinueOnError)
	donnees := fs.String("donnees", dossierParDefaut(), "dossier de l'identité du relais")
	if err := fs.Parse(args); err != nil {
		return err
	}
	k, err := chargerCle(filepath.Join(*donnees, "identite.key"))
	if err != nil {
		return err
	}
	id, err := idDe(k)
	if err != nil {
		return err
	}
	fmt.Println(id)
	return nil
}

func cmdServir(args []string) error {
	fs := flag.NewFlagSet("servir", flag.ContinueOnError)
	var ecoute, annonce multi
	fs.Var(&ecoute, "ecoute", "multiaddr d'écoute, répétable (défaut : 443 et 4001, TCP, WebSocket chiffré et QUIC, IPv4 et IPv6)")
	fs.Var(&annonce, "annonce", "multiaddr publique à annoncer, répétable (défaut : déduite de --domaine)")
	donnees := fs.String("donnees", dossierParDefaut(), "dossier de l'identité et du certificat")
	domaine := fs.String("domaine", "", "nom du relais : active le WebSocket chiffré avec un certificat Let's Encrypt")
	autorises := fs.String("autorises", "", "fichier des machines admises (relais privé). Sans lui, relais ouvert")
	duree := fs.Duration("duree-circuit", 0, "durée maximale d'un circuit relayé (défaut : 1h en privé, 15m en ouvert)")
	volume := fs.Int64("volume-circuit", 0, "Mo au plus par circuit relayé (défaut : 2048 en privé, 64 en ouvert)")
	memoire := fs.Int64("memoire", 256, "Mo de mémoire alloués à libp2p")
	descripteurs := fs.Int("descripteurs", 4096, "descripteurs de fichiers alloués à libp2p")
	bilan := fs.Duration("bilan", time.Hour, "intervalle du bilan dans le journal")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if len(ecoute) == 0 {
		ecoute = ecouteParDefaut
	}
	if err := os.MkdirAll(*donnees, 0o700); err != nil {
		return err
	}
	cle, err := chargerCle(filepath.Join(*donnees, "identite.key"))
	if err != nil {
		return err
	}
	c := Config{
		Cle: cle, Ecoute: ecoute, Annonce: annonce, Domaine: *domaine,
		DossierACME: filepath.Join(*donnees, "acme"),
		Memoire:     *memoire << 20, Descripteurs: *descripteurs,
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	recharger := make(chan struct{}, 1)
	if *autorises != "" {
		if c.Acces, err = ChargerAcces(*autorises); err != nil {
			return fmt.Errorf("liste d'accès : %w", err)
		}
		c.Limite = LimitePrivee
		hup := make(chan os.Signal, 1)
		signal.Notify(hup, syscall.SIGHUP)
		go func() {
			for range hup {
				select {
				case recharger <- struct{}{}:
				default:
				}
			}
		}()
		go c.Acces.Surveiller(ctx, 30*time.Second, recharger)
		log.Printf("relais privé, machines admises : %d (%s)", c.Acces.Taille(), *autorises)
	} else {
		c.Limite = LimiteOuverte
		log.Printf("relais ouvert : toute machine peut y tenir une place, dans les limites")
	}
	if *duree > 0 {
		c.Limite.Duration = *duree
	}
	if *volume > 0 {
		c.Limite.Data = *volume << 20
	}
	log.Printf("limites par circuit : %v, %s", c.Limite.Duration, taille(c.Limite.Data))

	r, err := Nouveau(c)
	if err != nil {
		return err
	}
	defer r.Fermer()
	r.journaliserAdresses()
	if *domaine != "" {
		go func() {
			for essai := 0; ctx.Err() == nil; essai++ {
				fin, err := r.Certificat(ctx, *domaine)
				if err == nil {
					log.Printf("certificat de %s valable jusqu'au %s", *domaine, fin.Format("2006-01-02"))
					return
				}
				log.Printf("certificat de %s pas encore obtenu : %v", *domaine, err)
				select {
				case <-ctx.Done():
				case <-time.After(time.Duration(min(1+essai, 30)) * time.Minute):
				}
			}
		}()
	}
	t := time.NewTicker(*bilan)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			log.Printf("arrêt : %s", r.Mesure.Bilan(len(r.Host.Network().Peers())))
			return nil
		case <-t.C:
			log.Print(r.Mesure.Bilan(len(r.Host.Network().Peers())))
		}
	}
}
