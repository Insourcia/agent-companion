package main

import (
	"encoding/json"
	"io"
	"net"
	"sync"
	"time"

	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	ma "github.com/multiformats/go-multiaddr"
	manet "github.com/multiformats/go-multiaddr/net"
)

// ProtoRdv est le rendez-vous des codes d'appariement : il associe une « plaque »
// (les deux premiers mots du code) à l'identifiant de pair de la machine qui
// invite, le temps de l'appariement. Même protocole que noeud/internal/reseau.
const ProtoRdv = "/agco/rdv/1"

const (
	rdvMax          = 10000 // plaques en attente, tous pairs confondus
	rdvParPair      = 4     // plaques en attente pour un même pair
	rdvParMinute    = 30    // requêtes par minute et par adresse IP (IPv6 : par /64)
	rdvTailleMax    = 1024  // octets d'une requête
	rdvPlaqueMax    = 64    // caractères d'une plaque
	rdvTTLMin       = 60
	rdvTTLMax       = 600
	rdvDelaiFlux    = 15 * time.Second
	rdvSuiviAdresse = 2 * time.Minute
)

type plaque struct {
	ID     peer.ID
	Expire time.Time
}

type fenetre struct {
	debut time.Time
	n     int
}

type rendezVous struct {
	acces   *Acces // nil : relais ouvert, tout pair pose une plaque
	mu      sync.Mutex
	plaques map[string]plaque
	debit   map[string]*fenetre
}

func nouveauRendezVous(acces *Acces) *rendezVous {
	return &rendezVous{acces: acces, plaques: map[string]plaque{}, debit: map[string]*fenetre{}}
}

type demandeRdv struct {
	Action string `json:"action"` // « poser » ou « lire »
	Plaque string `json:"plaque"`
	TTL    int    `json:"ttl,omitempty"` // secondes, 600 au plus
}

type reponseRdv struct {
	ID     string `json:"id,omitempty"`
	Erreur string `json:"erreur,omitempty"`
}

func (rv *rendezVous) servir(s network.Stream) {
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(rdvDelaiFlux))
	var q demandeRdv
	if err := json.NewDecoder(io.LimitReader(s, rdvTailleMax)).Decode(&q); err != nil {
		_ = s.Reset()
		return
	}
	r := rv.traiter(s.Conn().RemotePeer(), cleDebit(s.Conn().RemoteMultiaddr()), q, time.Now())
	_ = json.NewEncoder(s).Encode(r)
}

// cleDebit regroupe les requêtes par adresse IP, et par /64 en IPv6 : changer
// d'identifiant de pair ne coûte rien, changer d'adresse si.
func cleDebit(a ma.Multiaddr) string {
	ip, err := manet.ToIP(a)
	if err != nil {
		return a.String()
	}
	if ip.To4() == nil {
		return ip.Mask(net.CIDRMask(64, 128)).String()
	}
	return ip.String()
}

func (rv *rendezVous) traiter(p peer.ID, origine string, q demandeRdv, now time.Time) reponseRdv {
	rv.mu.Lock()
	defer rv.mu.Unlock()
	for k, pl := range rv.plaques {
		if now.After(pl.Expire) {
			delete(rv.plaques, k)
		}
	}
	for k, f := range rv.debit {
		if now.Sub(f.debut) > rdvSuiviAdresse {
			delete(rv.debit, k)
		}
	}
	f := rv.debit[origine]
	if f == nil || now.Sub(f.debut) >= time.Minute {
		f = &fenetre{debut: now}
		rv.debit[origine] = f
	}
	f.n++
	if f.n > rdvParMinute {
		return reponseRdv{Erreur: "trop de requêtes, réessaie dans une minute"}
	}
	if q.Plaque == "" || len(q.Plaque) > rdvPlaqueMax {
		return reponseRdv{Erreur: "plaque invalide"}
	}
	switch q.Action {
	case "poser":
		if rv.acces != nil && !rv.acces.Membre(p) {
			return reponseRdv{Erreur: "machine non admise sur ce relais"}
		}
		if pl, ok := rv.plaques[q.Plaque]; ok && pl.ID != p {
			return reponseRdv{Erreur: "plaque déjà prise"}
		}
		if _, ok := rv.plaques[q.Plaque]; !ok {
			if len(rv.plaques) >= rdvMax {
				return reponseRdv{Erreur: "rendez-vous saturé"}
			}
			n := 0
			for _, pl := range rv.plaques {
				if pl.ID == p {
					n++
				}
			}
			if n >= rdvParPair {
				return reponseRdv{Erreur: "trop de plaques en attente pour cette machine"}
			}
		}
		ttl := time.Duration(min(max(q.TTL, rdvTTLMin), rdvTTLMax)) * time.Second
		rv.plaques[q.Plaque] = plaque{ID: p, Expire: now.Add(ttl)}
		return reponseRdv{ID: p.String()}
	case "lire":
		pl, ok := rv.plaques[q.Plaque]
		if !ok {
			return reponseRdv{Erreur: "plaque inconnue"}
		}
		delete(rv.plaques, q.Plaque) // une seule lecture : une plaque ne se devine pas deux fois
		return reponseRdv{ID: pl.ID.String()}
	default:
		return reponseRdv{Erreur: "action inconnue"}
	}
}
