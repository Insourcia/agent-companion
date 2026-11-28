package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/libp2p/go-libp2p"
	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/host"
	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/libp2p/go-libp2p/core/peerstore"
	"github.com/libp2p/go-libp2p/p2p/host/observedaddrs"
	"github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/client"
	ma "github.com/multiformats/go-multiaddr"
	manet "github.com/multiformats/go-multiaddr/net"
)

// protoEssai renvoie ce qu'on lui envoie : de quoi mesurer l'aller-retour.
const protoEssai = "/agco/essai/1"

func idDe(k crypto.PrivKey) (peer.ID, error) { return peer.IDFromPrivateKey(k) }

func cmdEssai(args []string) error {
	if len(args) == 0 {
		return errors.New("« attendre » ou « joindre » attendu")
	}
	fs := flag.NewFlagSet("essai "+args[0], flag.ContinueOnError)
	relais := fs.String("relais", "", "adresse complète du relais, /…/p2p/<identifiant> (obligatoire)")
	cle := fs.String("cle", "", "clé d'identité de cette machine (défaut : dans le dossier de configuration)")
	attente := fs.Duration("attente", 45*time.Second, "joindre : temps laissé au passage en direct")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if *relais == "" {
		return errors.New("--relais manquant")
	}
	ra, err := ma.NewMultiaddr(*relais)
	if err != nil {
		return fmt.Errorf("adresse du relais : %w", err)
	}
	ri, err := peer.AddrInfoFromP2pAddr(ra)
	if err != nil {
		return fmt.Errorf("adresse du relais (il manque /p2p/<identifiant> ?) : %w", err)
	}
	if *cle == "" {
		d, err := os.UserConfigDir()
		if err != nil {
			return err
		}
		*cle = filepath.Join(d, "agco-relais", "essai.key")
	}
	k, err := chargerCle(*cle)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	h, err := hoteEssai(k)
	if err != nil {
		return err
	}
	defer h.Close()
	h.Peerstore().AddAddrs(ri.ID, ri.Addrs, peerstore.PermanentAddrTTL)
	fmt.Printf("cette machine : %s\n", h.ID())

	switch args[0] {
	case "attendre":
		return attendre(ctx, h, *ri)
	case "joindre":
		if fs.NArg() != 1 {
			return errors.New("identifiant de la machine qui attend manquant")
		}
		cible, err := peer.Decode(fs.Arg(0))
		if err != nil {
			return fmt.Errorf("identifiant : %w", err)
		}
		return joindre(ctx, h, *ri, cible, *attente)
	}
	return fmt.Errorf("« %s » : « attendre » ou « joindre » attendu", args[0])
}

func hoteEssai(k crypto.PrivKey) (host.Host, error) {
	// Par défaut, une adresse publique rapportée par d'autres pairs ne compte qu'après
	// quatre témoins différents. Avec un seul relais, le Mac ne la confirme jamais et
	// DCUtR n'a rien à proposer : tout reste relayé. Le relais est le nôtre, son
	// témoignage suffit (le nœud devra faire de même, voir l'étape 2 du plan).
	observedaddrs.ActivationThresh = 1
	h, err := libp2p.New(
		libp2p.Identity(k),
		libp2p.ListenAddrStrings("/ip4/0.0.0.0/udp/0/quic-v1", "/ip6/::/udp/0/quic-v1", "/ip4/0.0.0.0/tcp/0", "/ip6/::/tcp/0"),
		libp2p.NATPortMap(),
		libp2p.EnableHolePunching(),
		libp2p.EnableRelay(),
	)
	if err != nil {
		return nil, err
	}
	h.SetStreamHandler(protoEssai, func(s network.Stream) {
		defer s.Close()
		_ = s.SetDeadline(time.Now().Add(30 * time.Second))
		_, _ = io.Copy(s, io.LimitReader(s, 1<<16))
	})
	h.Network().Notify(&network.NotifyBundle{ConnectedF: func(_ network.Network, c network.Conn) {
		if c.Stat().Direction != network.DirInbound {
			return
		}
		fmt.Printf("%s  connexion entrante de %s : %s\n", time.Now().Format("15:04:05"), c.RemotePeer().ShortString(), genre(c))
	}})
	return h, nil
}

func genre(c network.Conn) string {
	if c.Stat().Limited {
		return "relayée (" + c.RemoteMultiaddr().String() + ")"
	}
	return "directe (" + c.RemoteMultiaddr().String() + ")"
}

func attendre(ctx context.Context, h host.Host, ri peer.AddrInfo) error {
	c, cancel := context.WithTimeout(ctx, 30*time.Second)
	err := h.Connect(c, ri)
	cancel()
	if err != nil {
		return fmt.Errorf("relais injoignable : %w", err)
	}
	fmt.Printf("relais joint : %s\n", genreVers(h, ri.ID))
	for {
		c, cancel := context.WithTimeout(ctx, 30*time.Second)
		res, err := client.Reserve(c, h, ri)
		cancel()
		if err != nil {
			var re client.ReservationError
			if errors.As(err, &re) {
				return fmt.Errorf("le relais refuse la place (%v) : sur un relais privé, ajoute %s à sa liste d'accès", re.Status, h.ID())
			}
			return fmt.Errorf("réservation : %w", err)
		}
		fmt.Printf("place tenue jusqu'à %s. Sur l'autre machine :\n\n  agco-relais essai joindre --relais %s/p2p/%s %s\n\n",
			res.Expiration.Format("15:04"), ri.Addrs[0], ri.ID, h.ID())
		adressesPubliques(h)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(time.Until(res.Expiration) - 2*time.Minute):
		}
	}
}

// adressesPubliques dit ce que DCUtR pourra proposer à l'autre machine : les
// adresses publiques apprises du relais (ou ouvertes sur la box par UPnP).
func adressesPubliques(h host.Host) {
	time.Sleep(2 * time.Second)
	var pub []string
	for _, a := range h.Addrs() {
		if manet.IsPublicAddr(a) {
			pub = append(pub, a.String())
		}
	}
	if len(pub) == 0 {
		fmt.Println("aucune adresse publique connue : le passage en direct n'aura rien à proposer")
		return
	}
	fmt.Println("adresses publiques de cette machine :")
	for _, a := range pub {
		fmt.Println("  " + a)
	}
}

func genreVers(h host.Host, p peer.ID) string {
	for _, c := range h.Network().ConnsToPeer(p) {
		return c.RemoteMultiaddr().String()
	}
	return "?"
}

func joindre(ctx context.Context, h host.Host, ri peer.AddrInfo, cible peer.ID, attente time.Duration) error {
	c, cancel := context.WithTimeout(ctx, 30*time.Second)
	err := h.Connect(c, ri)
	cancel()
	if err != nil {
		return fmt.Errorf("relais injoignable : %w", err)
	}
	fmt.Printf("relais joint : %s\n", genreVers(h, ri.ID))
	var circuits []ma.Multiaddr
	for _, a := range ri.Addrs {
		circ, err := ma.NewMultiaddr("/p2p/" + ri.ID.String() + "/p2p-circuit")
		if err != nil {
			return err
		}
		circuits = append(circuits, a.Encapsulate(circ))
	}
	h.Peerstore().AddAddrs(cible, circuits, time.Hour)
	debut := time.Now()
	c, cancel = context.WithTimeout(ctx, 30*time.Second)
	err = h.Connect(network.WithAllowLimitedConn(c, "essai"), peer.AddrInfo{ID: cible})
	cancel()
	if err != nil {
		return fmt.Errorf("machine injoignable par le relais : %w", err)
	}
	fmt.Printf("jointe en %v par le relais\n", time.Since(debut).Round(time.Millisecond))
	adressesPubliques(h)
	if d, err := allerRetour(network.WithAllowLimitedConn(ctx, "essai"), h, cible); err != nil {
		return fmt.Errorf("échange relayé : %w", err)
	} else {
		fmt.Printf("aller-retour relayé : %v\n", d.Round(time.Millisecond))
	}
	fmt.Printf("attente du passage en direct (%v au plus)…\n", attente)
	fin := time.Now().Add(attente)
	for time.Now().Before(fin) && ctx.Err() == nil {
		for _, cx := range h.Network().ConnsToPeer(cible) {
			if cx.Stat().Limited {
				continue
			}
			fmt.Printf("passage en direct après %v : %s\n", time.Since(debut).Round(time.Millisecond), cx.RemoteMultiaddr())
			if d, err := allerRetour(ctx, h, cible); err == nil {
				fmt.Printf("aller-retour direct : %v\n", d.Round(time.Millisecond))
			}
			fmt.Println("résultat : DIRECT")
			return nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	if d, err := allerRetour(network.WithAllowLimitedConn(ctx, "essai"), h, cible); err == nil {
		fmt.Printf("aller-retour relayé : %v\n", d.Round(time.Millisecond))
	}
	fmt.Println("résultat : RELAYÉ (le passage en direct n'a pas abouti, les échanges passent quand même)")
	return nil
}

func allerRetour(ctx context.Context, h host.Host, p peer.ID) (time.Duration, error) {
	c, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	s, err := h.NewStream(c, p, protoEssai)
	if err != nil {
		return 0, err
	}
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(15 * time.Second))
	envoi := make([]byte, 32)
	_, _ = rand.Read(envoi)
	debut := time.Now()
	if _, err := s.Write(envoi); err != nil {
		return 0, err
	}
	if err := s.CloseWrite(); err != nil {
		return 0, err
	}
	retour, err := io.ReadAll(io.LimitReader(s, 64))
	if err != nil {
		return 0, err
	}
	if !bytes.Equal(retour, envoi) {
		return 0, errors.New("réponse altérée")
	}
	return time.Since(debut), nil
}
