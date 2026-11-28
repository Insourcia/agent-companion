package main

import (
	"context"
	"crypto/tls"
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/libp2p/go-libp2p"
	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/host"
	rcmgr "github.com/libp2p/go-libp2p/p2p/host/resource-manager"
	"github.com/libp2p/go-libp2p/p2p/net/connmgr"
	relayv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/relay"
	libp2pquic "github.com/libp2p/go-libp2p/p2p/transport/quic"
	"github.com/libp2p/go-libp2p/p2p/transport/tcp"
	"github.com/libp2p/go-libp2p/p2p/transport/websocket"
	ma "github.com/multiformats/go-multiaddr"
	"golang.org/x/crypto/acme/autocert"
)

// Config du relais.
type Config struct {
	Cle     crypto.PrivKey
	Ecoute  []string // multiaddrs d'écoute
	Annonce []string // multiaddrs publiques annoncées (vide : déduites de Domaine, sinon celles de l'hôte)
	// Domaine active le WebSocket chiffré (/tls/ws) avec un certificat Let's Encrypt
	// obtenu sur le port 443 (défi TLS-ALPN-01), rangé dans DossierACME.
	Domaine      string
	DossierACME  string
	TLS          *tls.Config // remplace Let's Encrypt (essais)
	Acces        *Acces      // nil : relais ouvert
	Limite       relayv2.RelayLimit
	Memoire      int64 // octets alloués à libp2p
	Descripteurs int
}

// Limites par défaut d'un circuit relayé.
//
//   - Relais privé : les machines admises sont celles de l'équipe, une session de
//     quelques centaines de Mo doit pouvoir passer quand le direct échoue.
//   - Relais ouvert : bien plus que les 2 min et 128 Ko de libp2p, qui ne servent
//     qu'au passage en direct, mais pas assez pour en faire un proxy gratuit. Le
//     nœud rouvre un circuit à l'expiration.
var (
	LimitePrivee  = relayv2.RelayLimit{Duration: time.Hour, Data: 2 << 30}
	LimiteOuverte = relayv2.RelayLimit{Duration: 15 * time.Minute, Data: 64 << 20}
)

func ressources(c Config) relayv2.Resources {
	r := relayv2.DefaultResources()
	lim := c.Limite
	r.Limit = &lim
	r.MaxCircuits = 16
	r.MaxReservationsPerPeer = 1
	if c.Acces != nil {
		r.MaxReservations = 256
		r.MaxReservationsPerIP = 16
		r.MaxReservationsPerASN = 128
		r.BufferSize = 64 << 10
	} else {
		r.MaxReservations = 2048
		r.MaxReservationsPerIP = 8
		r.MaxReservationsPerASN = 64
		r.BufferSize = 16 << 10
	}
	return r
}

// Relais en service.
type Relais struct {
	Host   host.Host
	Mesure *Mesure
	relay  *relayv2.Relay
	rdv    *rendezVous
	acme   *autocert.Manager
}

// Nouveau démarre le relais.
func Nouveau(c Config) (*Relais, error) {
	limites := rcmgr.DefaultLimits
	libp2p.SetDefaultServiceLimits(&limites)
	rm, err := rcmgr.NewResourceManager(rcmgr.NewFixedLimiter(limites.Scale(c.Memoire, c.Descripteurs)))
	if err != nil {
		return nil, fmt.Errorf("gestionnaire de ressources : %w", err)
	}
	cm, err := connmgr.NewConnManager(256, 1024, connmgr.WithGracePeriod(time.Minute))
	if err != nil {
		return nil, err
	}

	r := &Relais{Mesure: &Mesure{}}
	tlsConf := c.TLS
	if tlsConf == nil && c.Domaine != "" {
		r.acme = &autocert.Manager{
			Prompt:     autocert.AcceptTOS,
			HostPolicy: autocert.HostWhitelist(c.Domaine),
			Cache:      autocert.DirCache(c.DossierACME),
		}
		tlsConf = r.acme.TLSConfig()
		tlsConf.MinVersion = tls.VersionTLS12
	}
	ws := []any{websocket.WithHandshakeTimeout(10 * time.Second)}
	if tlsConf != nil {
		ws = append(ws, websocket.WithTLSConfig(tlsConf))
	}
	ecoute := c.Ecoute
	if tlsConf == nil {
		// Sans certificat, pas de /tls/ws : on garde TCP et QUIC.
		ecoute = nil
		for _, a := range c.Ecoute {
			if !strings.Contains(a, "/tls/ws") {
				ecoute = append(ecoute, a)
			}
		}
	}

	opts := []libp2p.Option{
		libp2p.Identity(c.Cle),
		libp2p.ListenAddrStrings(ecoute...),
		libp2p.ShareTCPListener(),
		libp2p.Transport(tcp.NewTCPTransport),
		libp2p.Transport(libp2pquic.NewTransport),
		libp2p.Transport(websocket.New, ws...),
		libp2p.ResourceManager(rm),
		libp2p.ConnectionManager(cm),
		libp2p.ForceReachabilityPublic(),
		// Le relais ne passe lui-même par aucun relais.
		libp2p.DisableRelay(),
	}
	annonce, err := adressesAnnoncees(c.Annonce, c.Domaine, ecoute)
	if err != nil {
		return nil, err
	}
	if len(annonce) > 0 {
		opts = append(opts, libp2p.AddrsFactory(func([]ma.Multiaddr) []ma.Multiaddr { return annonce }))
	}
	h, err := libp2p.New(opts...)
	if err != nil {
		return nil, err
	}
	ropts := []relayv2.Option{relayv2.WithResources(ressources(c)), relayv2.WithMetricsTracer(r.Mesure)}
	if c.Acces != nil {
		ropts = append(ropts, relayv2.WithACL(c.Acces))
	}
	rel, err := relayv2.New(h, ropts...)
	if err != nil {
		h.Close()
		return nil, err
	}
	r.Host, r.relay, r.rdv = h, rel, nouveauRendezVous(c.Acces)
	h.SetStreamHandler(ProtoRdv, r.rdv.servir)
	return r, nil
}

// adressesAnnoncees : les adresses données, sinon celles d'écoute où l'adresse
// joker est remplacée par le nom de domaine. Derrière la traduction d'adresse d'un
// hébergeur, l'hôte ne connaît que son adresse privée.
func adressesAnnoncees(annonce []string, domaine string, ecoute []string) ([]ma.Multiaddr, error) {
	var out []ma.Multiaddr
	if len(annonce) == 0 && domaine != "" {
		for _, a := range ecoute {
			switch {
			case strings.HasPrefix(a, "/ip4/0.0.0.0/"):
				annonce = append(annonce, "/dns4/"+domaine+strings.TrimPrefix(a, "/ip4/0.0.0.0"))
			case strings.HasPrefix(a, "/ip6/::/"):
				annonce = append(annonce, "/dns6/"+domaine+strings.TrimPrefix(a, "/ip6/::"))
			}
		}
	}
	for _, a := range annonce {
		m, err := ma.NewMultiaddr(a)
		if err != nil {
			return nil, fmt.Errorf("adresse annoncée %q : %w", a, err)
		}
		out = append(out, m)
	}
	return out, nil
}

// Certificat obtient ou renouvelle le certificat du domaine. Let's Encrypt vient le
// vérifier sur le port 443 : l'appel ne réussit qu'une fois le relais à l'écoute
// et le nom pointé sur la machine.
func (r *Relais) Certificat(ctx context.Context, domaine string) (time.Time, error) {
	if r.acme == nil {
		return time.Time{}, nil
	}
	if err := ctx.Err(); err != nil {
		return time.Time{}, err
	}
	cert, err := r.acme.GetCertificate(&tls.ClientHelloInfo{ServerName: domaine})
	if err != nil {
		return time.Time{}, err
	}
	if cert.Leaf != nil {
		return cert.Leaf.NotAfter, nil
	}
	return time.Time{}, nil
}

// Fermer arrête le relais.
func (r *Relais) Fermer() {
	r.relay.Close()
	r.Host.Close()
}

func (r *Relais) journaliserAdresses() {
	log.Printf("relais %s", r.Host.ID())
	for _, a := range r.Host.Addrs() {
		log.Printf("  %s/p2p/%s", a, r.Host.ID())
	}
}
