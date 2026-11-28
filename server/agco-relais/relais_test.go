package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/libp2p/go-libp2p"
	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/host"
	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/libp2p/go-libp2p/core/peerstore"
	"github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/client"
	libp2pquic "github.com/libp2p/go-libp2p/p2p/transport/quic"
	"github.com/libp2p/go-libp2p/p2p/transport/tcp"
	"github.com/libp2p/go-libp2p/p2p/transport/websocket"
	ma "github.com/multiformats/go-multiaddr"
)

func cle(t *testing.T) crypto.PrivKey {
	t.Helper()
	k, _, err := crypto.GenerateEd25519Key(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

func pair(t *testing.T) (crypto.PrivKey, peer.ID) {
	k := cle(t)
	id, err := peer.IDFromPrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	return k, id
}

func ecrireAcces(t *testing.T, lignes ...string) string {
	t.Helper()
	f := filepath.Join(t.TempDir(), "autorises.txt")
	if err := os.WriteFile(f, []byte(strings.Join(lignes, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return f
}

func client_(t *testing.T, k crypto.PrivKey, opts ...libp2p.Option) host.Host {
	t.Helper()
	h, err := libp2p.New(append([]libp2p.Option{
		libp2p.Identity(k),
		libp2p.ListenAddrStrings("/ip4/127.0.0.1/tcp/0"),
		libp2p.EnableRelay(),
	}, opts...)...)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { h.Close() })
	h.SetStreamHandler(protoEssai, func(s network.Stream) {
		defer s.Close()
		buf := make([]byte, 64)
		n, _ := s.Read(buf)
		_, _ = s.Write(buf[:n])
	})
	return h
}

func relaisDeTest(t *testing.T, acces *Acces, ecoute ...string) *Relais {
	t.Helper()
	if len(ecoute) == 0 {
		ecoute = []string{"/ip4/127.0.0.1/tcp/0"}
	}
	lim := LimiteOuverte
	if acces != nil {
		lim = LimitePrivee
	}
	r, err := Nouveau(Config{Cle: cle(t), Ecoute: ecoute, Acces: acces, Limite: lim, Memoire: 64 << 20, Descripteurs: 256})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Fermer)
	return r
}

func infoRelais(r *Relais) peer.AddrInfo {
	return peer.AddrInfo{ID: r.Host.ID(), Addrs: r.Host.Addrs()}
}

func reserver(ctx context.Context, h host.Host, ri peer.AddrInfo) error {
	if err := h.Connect(ctx, ri); err != nil {
		return err
	}
	_, err := client.Reserve(ctx, h, ri)
	return err
}

func echo(ctx context.Context, h host.Host, p peer.ID) error {
	s, err := h.NewStream(network.WithAllowLimitedConn(ctx, "test"), p, protoEssai)
	if err != nil {
		return err
	}
	defer s.Close()
	if _, err := s.Write([]byte("bonjour")); err != nil {
		return err
	}
	buf := make([]byte, 64)
	n, err := s.Read(buf)
	if err != nil {
		return err
	}
	if string(buf[:n]) != "bonjour" {
		return fmt.Errorf("écho : %q", buf[:n])
	}
	return nil
}

func joindreParRelais(ctx context.Context, h host.Host, ri peer.AddrInfo, cible peer.ID) error {
	circ, _ := ma.NewMultiaddr("/p2p/" + ri.ID.String() + "/p2p-circuit")
	h.Peerstore().AddAddrs(ri.ID, ri.Addrs, peerstore.PermanentAddrTTL)
	h.Peerstore().AddAddrs(cible, []ma.Multiaddr{ri.Addrs[0].Encapsulate(circ)}, time.Hour)
	return h.Connect(network.WithAllowLimitedConn(ctx, "test"), peer.AddrInfo{ID: cible})
}

func TestRelaisPrive(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	kA, idA := pair(t)
	acces, err := ChargerAcces(ecrireAcces(t, "# équipe", idA.String()+"  # Mac de A"))
	if err != nil {
		t.Fatal(err)
	}
	r := relaisDeTest(t, acces)
	ri := infoRelais(r)

	a := client_(t, kA)
	if err := reserver(ctx, a, ri); err != nil {
		t.Fatalf("une machine admise doit tenir une place : %v", err)
	}

	b := client_(t, cle(t))
	var re client.ReservationError
	if err := reserver(ctx, b, ri); !errors.As(err, &re) {
		t.Fatalf("une machine hors liste ne doit pas tenir de place, reçu %v", err)
	}

	// Une machine inconnue (nouvel arrivant) joint une machine admise par le relais.
	if err := joindreParRelais(ctx, b, ri, idA); err != nil {
		t.Fatalf("circuit vers une machine admise : %v", err)
	}
	if err := echo(ctx, b, idA); err != nil {
		t.Fatalf("échange relayé : %v", err)
	}
	conns := b.Network().ConnsToPeer(idA)
	if len(conns) == 0 || !conns[0].Stat().Limited {
		t.Fatalf("la connexion devait être relayée : %v", conns)
	}

	// Retirée de la liste, A ne peut plus être jointe par un nouveau circuit.
	f := acces.chemin
	if err := os.WriteFile(f, []byte("# vide\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(2 * time.Second)
	_ = os.Chtimes(f, future, future)
	if ok, err := acces.Recharger(); !ok || err != nil {
		t.Fatalf("relecture : %v %v", ok, err)
	}
	c := client_(t, cle(t))
	if err := joindreParRelais(ctx, c, ri, idA); err == nil {
		t.Fatal("un circuit vers une machine retirée de la liste doit être refusé")
	}
	if n := r.Mesure.reservationsRefusees.Load(); n != 1 {
		t.Errorf("réservations refusées comptées : %d, attendu 1", n)
	}
}

func TestRelaisOuvert(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	r := relaisDeTest(t, nil)
	ri := infoRelais(r)
	kA, idA := pair(t)
	a := client_(t, kA)
	if err := reserver(ctx, a, ri); err != nil {
		t.Fatalf("relais ouvert : %v", err)
	}
	b := client_(t, cle(t))
	if err := joindreParRelais(ctx, b, ri, idA); err != nil {
		t.Fatal(err)
	}
	if err := echo(ctx, b, idA); err != nil {
		t.Fatal(err)
	}
	if r.Mesure.circuitsOuverts.Load() == 0 || r.Mesure.octets.Load() == 0 {
		t.Errorf("mesure vide : %s", r.Mesure.Bilan(0))
	}
}

// certificatDeTest : un certificat auto-signé pour « localhost ».
func certificatDeTest(t *testing.T) *tls.Config {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	modele := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "localhost"}, DNSNames: []string{"localhost"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, modele, modele, &k.PublicKey, k)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: k}}}
}

func portLibre(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

// Un même port TCP sert le TCP brut de libp2p et le WebSocket chiffré : c'est ce
// qui permet d'écouter les deux sur 443.
func TestPortPartageTCPetWSS(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	p := portLibre(t)
	tcpA := fmt.Sprintf("/ip4/127.0.0.1/tcp/%d", p)
	r, err := Nouveau(Config{Cle: cle(t), Ecoute: []string{tcpA, tcpA + "/tls/ws"}, TLS: certificatDeTest(t),
		Limite: LimiteOuverte, Memoire: 64 << 20, Descripteurs: 256})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Fermer)

	wss := client_(t, cle(t), libp2p.Transport(tcp.NewTCPTransport),
		libp2p.Transport(websocket.New, websocket.WithTLSClientConfig(&tls.Config{InsecureSkipVerify: true})))
	adr, _ := ma.NewMultiaddr(fmt.Sprintf("/ip4/127.0.0.1/tcp/%d/tls/sni/localhost/ws", p))
	if err := wss.Connect(ctx, peer.AddrInfo{ID: r.Host.ID(), Addrs: []ma.Multiaddr{adr}}); err != nil {
		t.Fatalf("WebSocket chiffré : %v", err)
	}
	if got := wss.Network().ConnsToPeer(r.Host.ID())[0].RemoteMultiaddr().String(); !strings.Contains(got, "/ws") {
		t.Fatalf("connexion attendue en WebSocket, reçu %s", got)
	}

	brut := client_(t, cle(t), libp2p.Transport(tcp.NewTCPTransport), libp2p.Transport(libp2pquic.NewTransport))
	adr, _ = ma.NewMultiaddr(tcpA)
	if err := brut.Connect(ctx, peer.AddrInfo{ID: r.Host.ID(), Addrs: []ma.Multiaddr{adr}}); err != nil {
		t.Fatalf("TCP brut sur le même port : %v", err)
	}
}

func TestRendezVous(t *testing.T) {
	_, membre := pair(t)
	_, inconnu := pair(t)
	acces, err := ChargerAcces(ecrireAcces(t, membre.String()))
	if err != nil {
		t.Fatal(err)
	}
	rv := nouveauRendezVous(acces)
	now := time.Now()
	ip := func(i int) string { return fmt.Sprintf("192.0.2.%d", i) }

	if r := rv.traiter(inconnu, ip(1), demandeRdv{Action: "poser", Plaque: "lune-rouge"}, now); r.Erreur == "" {
		t.Fatal("un inconnu ne pose pas de plaque sur un relais privé")
	}
	if r := rv.traiter(membre, ip(2), demandeRdv{Action: "poser", Plaque: "lune-rouge", TTL: 120}, now); r.Erreur != "" {
		t.Fatal(r.Erreur)
	}
	if r := rv.traiter(inconnu, ip(1), demandeRdv{Action: "poser", Plaque: "lune-rouge"}, now); r.Erreur == "" {
		t.Fatal("plaque prise")
	}
	if r := rv.traiter(inconnu, ip(3), demandeRdv{Action: "lire", Plaque: "lune-rouge"}, now); r.ID != membre.String() {
		t.Fatalf("lecture : %+v", r)
	}
	if r := rv.traiter(inconnu, ip(3), demandeRdv{Action: "lire", Plaque: "lune-rouge"}, now); r.Erreur == "" {
		t.Fatal("une plaque ne se lit qu'une fois")
	}

	// Expiration.
	rv.traiter(membre, ip(2), demandeRdv{Action: "poser", Plaque: "soleil-vert", TTL: 60}, now)
	if r := rv.traiter(inconnu, ip(4), demandeRdv{Action: "lire", Plaque: "soleil-vert"}, now.Add(61*time.Second)); r.Erreur == "" {
		t.Fatal("plaque expirée encore lisible")
	}

	// Plaques par machine.
	for i := range rdvParPair {
		if r := rv.traiter(membre, ip(5), demandeRdv{Action: "poser", Plaque: fmt.Sprint("p", i)}, now); r.Erreur != "" {
			t.Fatalf("plaque %d : %s", i, r.Erreur)
		}
	}
	if r := rv.traiter(membre, ip(5), demandeRdv{Action: "poser", Plaque: "de-trop"}, now); r.Erreur == "" {
		t.Fatal("limite de plaques par machine")
	}

	// Débit par adresse : un pair qui change d'identifiant reste compté.
	refus := 0
	for i := range rdvParMinute + 5 {
		_, p := pair(t)
		if r := rv.traiter(p, ip(9), demandeRdv{Action: "lire", Plaque: fmt.Sprint("x", i)}, now); strings.Contains(r.Erreur, "trop de requêtes") {
			refus++
		}
	}
	if refus != 5 {
		t.Fatalf("refus pour débit : %d, attendu 5", refus)
	}
	if r := rv.traiter(inconnu, ip(9), demandeRdv{Action: "lire", Plaque: "y"}, now.Add(time.Minute)); strings.Contains(r.Erreur, "trop de requêtes") {
		t.Fatal("la fenêtre doit se rouvrir après une minute")
	}
	if r := rv.traiter(inconnu, ip(10), demandeRdv{Action: "lire", Plaque: strings.Repeat("a", rdvPlaqueMax+1)}, now); r.Erreur != "plaque invalide" {
		t.Fatalf("plaque trop longue : %+v", r)
	}
}

func TestAccesFichier(t *testing.T) {
	_, a := pair(t)
	f := ecrireAcces(t, "# commentaire", "", a.String()+" # Mac de A")
	acces, err := ChargerAcces(f)
	if err != nil {
		t.Fatal(err)
	}
	if !acces.Membre(a) || acces.Taille() != 1 {
		t.Fatal("A doit être admise")
	}
	if err := os.WriteFile(f, []byte("pas-un-identifiant\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(2 * time.Second)
	_ = os.Chtimes(f, future, future)
	if _, err := acces.Recharger(); err == nil {
		t.Fatal("une ligne illisible doit être signalée")
	}
	if !acces.Membre(a) {
		t.Fatal("une liste illisible ne doit pas remplacer la précédente")
	}
	if _, err := ChargerAcces(filepath.Join(t.TempDir(), "absent.txt")); err == nil {
		t.Fatal("un relais privé ne démarre pas sans sa liste")
	}
}

func TestAdressesAnnoncees(t *testing.T) {
	got, err := adressesAnnoncees(nil, "relais.exemple.org", []string{"/ip4/0.0.0.0/tcp/443/tls/ws", "/ip6/::/udp/443/quic-v1", "/ip4/127.0.0.1/tcp/9"})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/dns4/relais.exemple.org/tcp/443/tls/ws", "/dns6/relais.exemple.org/udp/443/quic-v1"}
	if len(got) != len(want) {
		t.Fatalf("%v", got)
	}
	for i := range want {
		if got[i].String() != want[i] {
			t.Errorf("%d : %s, attendu %s", i, got[i], want[i])
		}
	}
}
