package main

import (
	"bufio"
	"context"
	"fmt"
	"log"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/libp2p/go-libp2p/core/peer"
	ma "github.com/multiformats/go-multiaddr"
)

// Acces est la liste des machines admises sur un relais privé, lue dans un fichier
// (un identifiant de pair par ligne, « # » pour commenter).
//
//   - Seules les machines de la liste tiennent une place sur le relais : elles seules
//     y sont joignables.
//   - N'importe qui peut ouvrir un circuit vers une machine de la liste. C'est ce qui
//     permet à un nouveau Mac, encore inconnu, d'arriver par un code ou un lien. Le
//     nœud qui reçoit le circuit fait le tri (il n'admet que sa flotte, ou un
//     appariement en cours) : un inconnu ne fait passer que la poignée de main.
//   - Seules les machines de la liste posent une plaque de rendez-vous.
//
// Sans liste, le relais est ouvert (version publique) et ce sont les limites par
// circuit et par adresse qui le protègent.
type Acces struct {
	chemin string
	mu     sync.RWMutex
	ids    map[peer.ID]struct{}
	modif  time.Time
}

// ChargerAcces lit la liste. Une liste illisible au démarrage est une erreur : un
// relais privé ne démarre pas ouvert par accident.
func ChargerAcces(chemin string) (*Acces, error) {
	a := &Acces{chemin: chemin}
	if _, err := a.Recharger(); err != nil {
		return nil, err
	}
	return a, nil
}

func lireIdentifiants(chemin string) (map[peer.ID]struct{}, error) {
	f, err := os.Open(chemin)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	ids := map[peer.ID]struct{}{}
	sc := bufio.NewScanner(f)
	n := 0
	for sc.Scan() {
		n++
		l := sc.Text()
		if i := strings.IndexByte(l, '#'); i >= 0 {
			l = l[:i]
		}
		champs := strings.Fields(l)
		if len(champs) == 0 {
			continue
		}
		id, err := peer.Decode(champs[0])
		if err != nil {
			return nil, fmt.Errorf("%s, ligne %d : identifiant de pair illisible", chemin, n)
		}
		ids[id] = struct{}{}
	}
	return ids, sc.Err()
}

// Recharger relit le fichier s'il a changé. En cas d'erreur, l'ancienne liste reste.
func (a *Acces) Recharger() (bool, error) {
	st, err := os.Stat(a.chemin)
	if err != nil {
		return false, err
	}
	a.mu.RLock()
	inchange := a.ids != nil && st.ModTime().Equal(a.modif)
	a.mu.RUnlock()
	if inchange {
		return false, nil
	}
	ids, err := lireIdentifiants(a.chemin)
	if err != nil {
		return false, err
	}
	a.mu.Lock()
	a.ids, a.modif = ids, st.ModTime()
	a.mu.Unlock()
	return true, nil
}

// Surveiller relit la liste à intervalle régulier. Recevoir sur recharger force une relecture
// (SIGHUP).
func (a *Acces) Surveiller(ctx context.Context, tous time.Duration, recharger <-chan struct{}) {
	t := time.NewTicker(tous)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-recharger:
			a.mu.Lock()
			a.modif = time.Time{}
			a.mu.Unlock()
		}
		change, err := a.Recharger()
		switch {
		case err != nil:
			log.Printf("liste d'accès %s : %v (l'ancienne liste reste en vigueur)", a.chemin, err)
		case change:
			log.Printf("liste d'accès relue, machines admises : %d", a.Taille())
		}
	}
}

func (a *Acces) Membre(p peer.ID) bool {
	a.mu.RLock()
	defer a.mu.RUnlock()
	_, ok := a.ids[p]
	return ok
}

func (a *Acces) Taille() int {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return len(a.ids)
}

// AllowReserve et AllowConnect font d'Acces le filtre du relais circuit v2.
func (a *Acces) AllowReserve(p peer.ID, _ ma.Multiaddr) bool { return a.Membre(p) }

func (a *Acces) AllowConnect(_ peer.ID, _ ma.Multiaddr, dest peer.ID) bool { return a.Membre(dest) }
