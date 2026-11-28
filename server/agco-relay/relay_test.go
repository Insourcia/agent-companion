package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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

func newKey(t *testing.T) crypto.PrivKey {
	t.Helper()
	k, _, err := crypto.GenerateEd25519Key(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

func newPeer(t *testing.T) (crypto.PrivKey, peer.ID) {
	k := newKey(t)
	id, err := peer.IDFromPrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	return k, id
}

func writeAllowlist(t *testing.T, lines ...string) string {
	t.Helper()
	f := filepath.Join(t.TempDir(), "allowlist.txt")
	if err := os.WriteFile(f, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return f
}

func newClient(t *testing.T, k crypto.PrivKey, opts ...libp2p.Option) host.Host {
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
	h.SetStreamHandler(protoProbe, func(s network.Stream) {
		defer s.Close()
		buf := make([]byte, 64)
		n, _ := s.Read(buf)
		_, _ = s.Write(buf[:n])
	})
	return h
}

func testRelay(t *testing.T, allow *Allowlist, listen ...string) *Relay {
	t.Helper()
	if len(listen) == 0 {
		listen = []string{"/ip4/127.0.0.1/tcp/0"}
	}
	lim := OpenLimit
	if allow != nil {
		lim = PrivateLimit
	}
	r, err := New(Config{Key: newKey(t), Listen: listen, Allowlist: allow, Limit: lim, Memory: 64 << 20, FileDescriptors: 256})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Close)
	return r
}

func relayInfo(r *Relay) peer.AddrInfo {
	return peer.AddrInfo{ID: r.Host.ID(), Addrs: r.Host.Addrs()}
}

func reserve(ctx context.Context, h host.Host, ri peer.AddrInfo) error {
	if err := h.Connect(ctx, ri); err != nil {
		return err
	}
	_, err := client.Reserve(ctx, h, ri)
	return err
}

func echo(ctx context.Context, h host.Host, p peer.ID) error {
	s, err := h.NewStream(network.WithAllowLimitedConn(ctx, "test"), p, protoProbe)
	if err != nil {
		return err
	}
	defer s.Close()
	if _, err := s.Write([]byte("hello")); err != nil {
		return err
	}
	buf := make([]byte, 64)
	n, err := s.Read(buf)
	if err != nil {
		return err
	}
	if string(buf[:n]) != "hello" {
		return fmt.Errorf("echo: %q", buf[:n])
	}
	return nil
}

func dialThroughRelay(ctx context.Context, h host.Host, ri peer.AddrInfo, target peer.ID) error {
	circ, _ := ma.NewMultiaddr("/p2p/" + ri.ID.String() + "/p2p-circuit")
	h.Peerstore().AddAddrs(ri.ID, ri.Addrs, peerstore.PermanentAddrTTL)
	h.Peerstore().AddAddrs(target, []ma.Multiaddr{ri.Addrs[0].Encapsulate(circ)}, time.Hour)
	return h.Connect(network.WithAllowLimitedConn(ctx, "test"), peer.AddrInfo{ID: target})
}

func TestPrivateRelay(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	kA, idA := newPeer(t)
	allow, err := LoadAllowlist(writeAllowlist(t, "# team", idA.String()+"  # Mac of A"))
	if err != nil {
		t.Fatal(err)
	}
	r := testRelay(t, allow)
	ri := relayInfo(r)

	a := newClient(t, kA)
	if err := reserve(ctx, a, ri); err != nil {
		t.Fatalf("an allowed machine must hold a slot: %v", err)
	}

	b := newClient(t, newKey(t))
	var re client.ReservationError
	if err := reserve(ctx, b, ri); !errors.As(err, &re) {
		t.Fatalf("a machine off the list must not hold a slot, got %v", err)
	}

	// An unknown machine (newcomer) reaches an allowed machine through the relay.
	if err := dialThroughRelay(ctx, b, ri, idA); err != nil {
		t.Fatalf("circuit to an allowed machine: %v", err)
	}
	if err := echo(ctx, b, idA); err != nil {
		t.Fatalf("relayed exchange: %v", err)
	}
	conns := b.Network().ConnsToPeer(idA)
	if len(conns) == 0 || !conns[0].Stat().Limited {
		t.Fatalf("the connection should be relayed: %v", conns)
	}

	// Removed from the list, A can no longer be reached by a new circuit.
	f := allow.path
	if err := os.WriteFile(f, []byte("# empty\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(2 * time.Second)
	_ = os.Chtimes(f, future, future)
	if ok, err := allow.Reload(); !ok || err != nil {
		t.Fatalf("reload: %v %v", ok, err)
	}
	c := newClient(t, newKey(t))
	if err := dialThroughRelay(ctx, c, ri, idA); err == nil {
		t.Fatal("a circuit to a machine removed from the list must be refused")
	}
	if n := r.Metrics.reservationsRefused.Load(); n != 1 {
		t.Errorf("refused reservations counted: %d, want 1", n)
	}
}

func TestOpenRelay(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	r := testRelay(t, nil)
	ri := relayInfo(r)
	kA, idA := newPeer(t)
	a := newClient(t, kA)
	if err := reserve(ctx, a, ri); err != nil {
		t.Fatalf("open relay: %v", err)
	}
	b := newClient(t, newKey(t))
	if err := dialThroughRelay(ctx, b, ri, idA); err != nil {
		t.Fatal(err)
	}
	if err := echo(ctx, b, idA); err != nil {
		t.Fatal(err)
	}
	if r.Metrics.circuitsOpened.Load() == 0 || r.Metrics.bytes.Load() == 0 {
		t.Errorf("empty metrics: %s", r.Metrics.Stats(0))
	}
}

// testCertificate: a self-signed certificate for "localhost".
func testCertificate(t *testing.T) *tls.Config {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "localhost"}, DNSNames: []string{"localhost"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &k.PublicKey, k)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: k}}}
}

func freePort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

// A single TCP port serves libp2p's raw TCP and secure WebSocket: this is what
// lets both listen on 443.
func TestSharedPortTCPAndWSS(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	p := freePort(t)
	tcpA := fmt.Sprintf("/ip4/127.0.0.1/tcp/%d", p)
	r, err := New(Config{Key: newKey(t), Listen: []string{tcpA, tcpA + "/tls/ws"}, TLS: testCertificate(t),
		Limit: OpenLimit, Memory: 64 << 20, FileDescriptors: 256})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Close)

	wss := newClient(t, newKey(t), libp2p.Transport(tcp.NewTCPTransport),
		libp2p.Transport(websocket.New, websocket.WithTLSClientConfig(&tls.Config{InsecureSkipVerify: true})))
	addr, _ := ma.NewMultiaddr(fmt.Sprintf("/ip4/127.0.0.1/tcp/%d/tls/sni/localhost/ws", p))
	if err := wss.Connect(ctx, peer.AddrInfo{ID: r.Host.ID(), Addrs: []ma.Multiaddr{addr}}); err != nil {
		t.Fatalf("secure WebSocket: %v", err)
	}
	if got := wss.Network().ConnsToPeer(r.Host.ID())[0].RemoteMultiaddr().String(); !strings.Contains(got, "/ws") {
		t.Fatalf("expected a WebSocket connection, got %s", got)
	}

	raw := newClient(t, newKey(t), libp2p.Transport(tcp.NewTCPTransport), libp2p.Transport(libp2pquic.NewTransport))
	addr, _ = ma.NewMultiaddr(tcpA)
	if err := raw.Connect(ctx, peer.AddrInfo{ID: r.Host.ID(), Addrs: []ma.Multiaddr{addr}}); err != nil {
		t.Fatalf("raw TCP on the same port: %v", err)
	}
}

func TestRendezvous(t *testing.T) {
	_, member := newPeer(t)
	_, stranger := newPeer(t)
	allow, err := LoadAllowlist(writeAllowlist(t, member.String()))
	if err != nil {
		t.Fatal(err)
	}
	rv := newRendezvous(allow)
	now := time.Now()
	ip := func(i int) string { return fmt.Sprintf("192.0.2.%d", i) }
	put := func(name string, ttl int) rendezvousRequest {
		return rendezvousRequest{Action: actionPut, Nameplate: name, TTL: ttl}
	}
	get := func(name string) rendezvousRequest { return rendezvousRequest{Action: actionGet, Nameplate: name} }

	if r := rv.handle(stranger, ip(1), put("moon-red", 0), now); r.Error != errNotAllowed {
		t.Fatalf("a stranger puts no nameplate on a private relay: %+v", r)
	}
	if r := rv.handle(member, ip(2), put("moon-red", 120), now); r.Error != "" {
		t.Fatal(r.Error)
	}
	if r := rv.handle(stranger, ip(1), put("moon-red", 0), now); r.Error == "" {
		t.Fatal("nameplate taken")
	}
	if r := rv.handle(stranger, ip(3), get("moon-red"), now); r.ID != member.String() {
		t.Fatalf("get: %+v", r)
	}
	if r := rv.handle(stranger, ip(3), get("moon-red"), now); r.Error != errUnknownNameplate {
		t.Fatalf("a nameplate is read only once: %+v", r)
	}

	// Expiry.
	rv.handle(member, ip(2), put("sun-green", 60), now)
	if r := rv.handle(stranger, ip(4), get("sun-green"), now.Add(61*time.Second)); r.Error == "" {
		t.Fatal("expired nameplate still readable")
	}

	// Nameplates per machine.
	for i := range rvPerPeer {
		if r := rv.handle(member, ip(5), put(fmt.Sprint("p", i), 0), now); r.Error != "" {
			t.Fatalf("nameplate %d: %s", i, r.Error)
		}
	}
	if r := rv.handle(member, ip(5), put("one-too-many", 0), now); r.Error != errPerPeer {
		t.Fatalf("per-machine nameplate limit: %+v", r)
	}

	// Rate per address: a peer that changes its ID is still counted.
	refused := 0
	for i := range rvPerMinute + 5 {
		_, p := newPeer(t)
		if r := rv.handle(p, ip(9), get(fmt.Sprint("x", i)), now); r.Error == errRateLimited {
			refused++
		}
	}
	if refused != 5 {
		t.Fatalf("refused for rate: %d, want 5", refused)
	}
	if r := rv.handle(stranger, ip(9), get("y"), now.Add(time.Minute)); r.Error == errRateLimited {
		t.Fatal("the window must reopen after a minute")
	}
	if r := rv.handle(stranger, ip(10), get(strings.Repeat("a", rvMaxNameplateLen+1)), now); r.Error != errInvalidNameplate {
		t.Fatalf("nameplate too long: %+v", r)
	}
	if r := rv.handle(member, ip(11), rendezvousRequest{Action: "poser", Nameplate: "old-verb"}, now); r.Error != errUnknownAction {
		t.Fatalf("unknown action: %+v", r)
	}
}

// TestRendezvousWire pins the wire format the node speaks: protocol ID, JSON
// field names and action values, over a real libp2p stream.
func TestRendezvousWire(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	kA, idA := newPeer(t)
	allow, err := LoadAllowlist(writeAllowlist(t, idA.String()))
	if err != nil {
		t.Fatal(err)
	}
	r := testRelay(t, allow)
	ri := relayInfo(r)
	call := func(h host.Host, raw string) map[string]string {
		t.Helper()
		if err := h.Connect(ctx, ri); err != nil {
			t.Fatal(err)
		}
		s, err := h.NewStream(ctx, ri.ID, "/agco/rendezvous/1")
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		if _, err := io.WriteString(s, raw+"\n"); err != nil {
			t.Fatal(err)
		}
		var out map[string]string
		if err := json.NewDecoder(s).Decode(&out); err != nil {
			t.Fatal(err)
		}
		return out
	}
	a := newClient(t, kA)
	b := newClient(t, newKey(t))
	if got := call(a, `{"action":"put","nameplate":"moon-red","ttl":120}`); got["id"] != idA.String() || got["error"] != "" {
		t.Fatalf("put: %v", got)
	}
	if got := call(b, `{"action":"get","nameplate":"moon-red"}`); got["id"] != idA.String() {
		t.Fatalf("get: %v", got)
	}
	if got := call(b, `{"action":"get","nameplate":"moon-red"}`); got["error"] != errUnknownNameplate {
		t.Fatalf("second get: %v", got)
	}
}

func TestAllowlistFile(t *testing.T) {
	_, a := newPeer(t)
	f := writeAllowlist(t, "# comment", "", a.String()+" # Mac of A")
	allow, err := LoadAllowlist(f)
	if err != nil {
		t.Fatal(err)
	}
	if !allow.Contains(a) || allow.Len() != 1 {
		t.Fatal("A must be allowed")
	}
	if err := os.WriteFile(f, []byte("not-a-peer-id\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(2 * time.Second)
	_ = os.Chtimes(f, future, future)
	if _, err := allow.Reload(); err == nil {
		t.Fatal("an unreadable line must be reported")
	}
	if !allow.Contains(a) {
		t.Fatal("an unreadable list must not replace the previous one")
	}
	if _, err := LoadAllowlist(filepath.Join(t.TempDir(), "missing.txt")); err == nil {
		t.Fatal("a private relay does not start without its list")
	}
}

// The id command checks a key before a migration: it must never create one.
func TestIDDoesNotCreateKey(t *testing.T) {
	dir := t.TempDir()
	if err := cmdID([]string{"--data", dir}); err == nil {
		t.Fatal("id must fail without a key")
	}
	if _, err := os.Stat(filepath.Join(dir, identityFile)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("id created a key: %v", err)
	}
	k, err := loadOrCreateKey(filepath.Join(dir, identityFile))
	if err != nil {
		t.Fatal(err)
	}
	again, err := readKey(filepath.Join(dir, identityFile))
	if err != nil || !again.Equals(k) {
		t.Fatalf("the key must be read back unchanged: %v", err)
	}
}

func TestAnnouncedAddrs(t *testing.T) {
	got, err := announcedAddrs(nil, "relay.example.org", []string{"/ip4/0.0.0.0/tcp/443/tls/ws", "/ip6/::/udp/443/quic-v1", "/ip4/127.0.0.1/tcp/9"})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/dns4/relay.example.org/tcp/443/tls/ws", "/dns6/relay.example.org/udp/443/quic-v1"}
	if len(got) != len(want) {
		t.Fatalf("%v", got)
	}
	for i := range want {
		if got[i].String() != want[i] {
			t.Errorf("%d: %s, want %s", i, got[i], want[i])
		}
	}
}
