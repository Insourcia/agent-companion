package service

import (
	"context"
	"encoding/json"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/libp2p/go-libp2p"
	"github.com/libp2p/go-libp2p/core/host"
	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/libp2p/go-libp2p/p2p/host/observedaddrs"
	relayv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/relay"
	ma "github.com/multiformats/go-multiaddr"

	"agentcompanion/node/internal/identity"
	"agentcompanion/node/internal/p2pnet"
	"agentcompanion/node/internal/pairing"
)

// testRelay: a circuit v2 relay on loopback, with a rendezvous reduced to the
// format of server/agco-relay/rendezvous.go (put, read once). The wire strings
// are written out here, not taken from p2pnet, so that a change on one side
// only breaks this test.
func testRelay(t *testing.T) peer.AddrInfo {
	t.Helper()
	_, r := testRelayHost(t)
	return r
}

// testRelayHost: testRelay, with the relay's host, to act on its connections.
func testRelayHost(t *testing.T) (host.Host, peer.AddrInfo) {
	t.Helper()
	h, err := libp2p.New(libp2p.ListenAddrStrings("/ip4/127.0.0.1/tcp/0"), libp2p.ForceReachabilityPublic(), libp2p.EnableRelay())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { h.Close() })
	r, err := relayv2.New(h)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { r.Close() })
	var mu sync.Mutex
	nameplates := map[string]peer.ID{}
	h.SetStreamHandler("/agco/rendezvous/1", func(s network.Stream) {
		defer s.Close()
		var q struct {
			Action    string `json:"action"`
			Nameplate string `json:"nameplate"`
		}
		if err := json.NewDecoder(s).Decode(&q); err != nil {
			return
		}
		mu.Lock()
		defer mu.Unlock()
		enc := json.NewEncoder(s)
		switch q.Action {
		case "put":
			nameplates[q.Nameplate] = s.Conn().RemotePeer()
			_ = enc.Encode(map[string]string{"id": s.Conn().RemotePeer().String()})
		case "get":
			p, ok := nameplates[q.Nameplate]
			if !ok {
				_ = enc.Encode(map[string]string{"error": "unknown nameplate"})
				return
			}
			delete(nameplates, q.Nameplate)
			_ = enc.Encode(map[string]string{"id": p.String()})
		}
	})
	return h, peer.AddrInfo{ID: h.ID(), Addrs: h.Addrs()}
}

func testNode(t *testing.T, ctx context.Context, name string, relays ...peer.AddrInfo) *Service {
	t.Helper()
	return testNodeAt(t, ctx, t.TempDir(), name, relays...)
}

// testNodeAt starts a node on a given data directory: the same directory gives
// the same identity and the same team bus queue (a restart).
func testNodeAt(t *testing.T, ctx context.Context, dir, name string, relays ...peer.AddrInfo) *Service {
	t.Helper()
	id, err := identity.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	s, err := Start(ctx, id, Config{Name: name, Listen: []string{"/ip4/127.0.0.1/tcp/0"}, Relays: relays, NoMDNS: true, DataDir: dir})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

func waitReservation(t *testing.T, s *Service, r peer.ID) {
	t.Helper()
	for i := 0; i < 100; i++ {
		if s.Host.Reserved(r) {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatal("no slot held on the relay")
}

func TestObservedAddrThreshold(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	testNode(t, ctx, "a")
	if observedaddrs.ActivationThresh != 1 {
		t.Fatalf("ActivationThresh = %d: with a single relay, DCUtR would have no public address to offer", observedaddrs.ActivationThresh)
	}
}

// Pairing with the code alone: the nameplate, put on the relay, gives the
// inviting machine's ID. The two machines do not know each other. The code is
// typed in French, whatever language the inviting machine shows it in.
func TestJoinByNameplate(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	r := testRelay(t)
	a := testNode(t, ctx, "a", r)
	b := testNode(t, ctx, "b", r)
	waitReservation(t, a, r.ID)

	code, err := a.Invite(ctx, Invitation{Payload: []byte("registry"), Duration: time.Minute})
	if err != nil {
		t.Fatal(err)
	}
	arrival := make(chan Arrival, 1)
	go func() {
		ar, err := a.NextArrival(ctx)
		if err != nil {
			t.Error(err)
		}
		arrival <- ar
	}()
	words, ok := code.Words(pairing.French)
	if !ok {
		t.Fatalf("no words for %v", code)
	}
	p, payload, err := b.Join(ctx, parse(t, words), "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if p != a.ID.ID || string(payload) != "registry" {
		t.Fatalf("joined %s with %q, want %s with \"registry\"", p, payload, a.ID.ID)
	}
	ar := <-arrival
	if ar.ID != b.ID.ID.String() || ar.Name != "b" {
		t.Fatalf("newcomer %+v", ar)
	}
	if !a.isAllowed(b.ID.ID) || !b.isAllowed(a.ID.ID) {
		t.Fatal("both machines must allow each other after pairing")
	}
	if a.Status().Inviting {
		t.Fatal("the invitation must close on arrival")
	}
}

// Pairing through the link: it carries the inviting machine's ID, no need for
// the rendezvous. The code works only once.
func TestJoinByLinkOnlyOnce(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	r := testRelay(t)
	a := testNode(t, ctx, "a", r)
	b := testNode(t, ctx, "b", r)
	c := testNode(t, ctx, "c", r)
	waitReservation(t, a, r.ID)

	code, err := a.Invite(ctx, Invitation{Payload: []byte("x"), Duration: time.Minute})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := b.Join(ctx, code, a.ID.ID, nil, nil); err != nil {
		t.Fatal(err)
	}
	if _, _, err := c.Join(ctx, code, a.ID.ID, nil, nil); err == nil {
		t.Fatal("a code already used let a second machine in")
	}
	if a.isAllowed(c.ID.ID) {
		t.Fatal("the refused machine must not be allowed")
	}
}

func TestWrongCode(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	r := testRelay(t)
	a := testNode(t, ctx, "a", r)
	b := testNode(t, ctx, "b", r)
	waitReservation(t, a, r.ID)

	code, err := a.Invite(ctx, Invitation{Payload: []byte("secret"), Duration: time.Minute})
	if err != nil {
		t.Fatal(err)
	}
	wrong, err := pairing.NewCode()
	if err != nil {
		t.Fatal(err)
	}
	wrong.Nameplate = code.Nameplate
	_, payload, err := b.Join(ctx, wrong, a.ID.ID, nil, nil)
	if !errors.Is(err, pairing.ErrWrongCode) {
		t.Fatalf("error %v, payload %q: expected a wrong code", err, payload)
	}
	if a.IsMember(b.ID.ID) {
		t.Fatal("a wrong code must not allow the machine")
	}
}

// Outside pairing, a peer that is not allowed is refused; once allowed, it gets
// through, even through the relay alone.
func TestAllowAndReach(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	r := testRelay(t)
	a := testNode(t, ctx, "a", r)
	b := testNode(t, ctx, "b", r)
	waitReservation(t, a, r.ID)

	b.SetAllowed([]peer.ID{a.ID.ID})
	if _, err := b.Reach(ctx, a.ID.ID, nil); err == nil {
		t.Fatal("a does not allow b: the connection must be refused")
	}
	a.SetAllowed([]peer.ID{b.ID.ID})
	k, err := b.Reach(ctx, a.ID.ID, nil)
	if err != nil {
		t.Fatal(err)
	}
	if k != p2pnet.KindRelayed && k != p2pnet.KindDirect {
		t.Fatalf("kind %q", k)
	}
	if !hostConnected(b.Host, a.ID.ID) {
		t.Fatal("no connection after Reach")
	}
	a.SetAllowed(nil)
	for i := 0; i < 50 && hostConnected(a.Host, b.ID.ID); i++ {
		time.Sleep(100 * time.Millisecond)
	}
	if hostConnected(a.Host, b.ID.ID) {
		t.Fatal("a peer removed from the list must be disconnected")
	}
}

func parse(t *testing.T, text string) pairing.Code {
	t.Helper()
	c, err := pairing.ParseCode(text)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// Invitation link: nameplate and secret given by the daemon, nothing on the
// relay, payload prepared on arrival from the newcomer's own. Two links are open
// at once; each works only once.
func TestLinkWithDeferredPayload(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	r := testRelay(t)
	a := testNode(t, ctx, "a", r)
	b := testNode(t, ctx, "b", r)
	c := testNode(t, ctx, "c", r)
	waitReservation(t, a, r.ID)

	l1 := Invitation{Nameplate: "link-one", Secret: "KQ7M-4TZP-9XWD-B2NH-6RCF-JY3A-V8", Deferred: true, Link: true, Duration: 7 * 24 * time.Hour}
	l2 := Invitation{Nameplate: "link-two", Secret: "W4RB-H8NZ-1CJQ-YT6S-7QHD-2MXA-PL", Deferred: true, Link: true, Duration: time.Hour}
	for _, l := range []Invitation{l1, l2} {
		if _, err := a.Invite(ctx, l); err != nil {
			t.Fatal(err)
		}
	}
	if st := a.Status(); len(st.Invitations) != 2 || !st.Inviting {
		t.Fatalf("expected two open links: %+v", st.Invitations)
	}
	// a's daemon: on each arrival, a payload that depends on the newcomer's.
	go func() {
		for {
			ar, err := a.NextArrival(ctx)
			if err != nil {
				return
			}
			if !ar.Waiting {
				t.Errorf("deferred arrival that is not waiting: %+v", ar)
			}
			if err := a.Handover(ar.Nameplate, []byte("registry for "+string(ar.Payload)), ""); err != nil {
				t.Error(err)
			}
		}
	}()
	var addrs []ma.Multiaddr
	for _, s := range a.Host.PublicAddrs() {
		addrs = append(addrs, ma.StringCast(s))
	}
	code1 := pairing.Code{Nameplate: l1.Nameplate, Password: l1.Secret}
	p, payload, err := b.Join(ctx, code1, a.ID.ID, addrs, []byte("b"))
	if err != nil {
		t.Fatal(err)
	}
	if p != a.ID.ID || string(payload) != "registry for b" {
		t.Fatalf("payload %q from %s", payload, p)
	}
	// The first link is used up, the second stays open for c.
	if _, _, err := c.Join(ctx, code1, a.ID.ID, addrs, []byte("c")); err == nil {
		t.Fatal("a link already used let a second machine in")
	}
	code2 := pairing.Code{Nameplate: l2.Nameplate, Password: l2.Secret}
	if _, payload, err = c.Join(ctx, code2, a.ID.ID, addrs, []byte("c")); err != nil || string(payload) != "registry for c" {
		t.Fatalf("second link: %q, %v", payload, err)
	}
	if st := a.Status(); len(st.Invitations) != 0 || st.Inviting {
		t.Fatalf("expected no open link left: %+v", st.Invitations)
	}
	if !a.IsMember(b.ID.ID) || !a.IsMember(c.ID.ID) {
		t.Fatal("the newcomers must be allowed")
	}
}

// The daemon refuses the arrival: the newcomer gets the reason, is not allowed,
// and the link is used up.
func TestLinkRefusedByDaemon(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	r := testRelay(t)
	a := testNode(t, ctx, "a", r)
	b := testNode(t, ctx, "b", r)
	waitReservation(t, a, r.ID)
	l := Invitation{Nameplate: "link-refused", Secret: "KQ7M-4TZP-9XWD-B2NH-6RCF-JY3A-V8", Deferred: true, Link: true, Duration: time.Hour}
	if _, err := a.Invite(ctx, l); err != nil {
		t.Fatal(err)
	}
	go func() {
		ar, err := a.NextArrival(ctx)
		if err == nil {
			_ = a.Handover(ar.Nameplate, nil, "unreadable keys")
		}
	}()
	_, _, err := b.Join(ctx, pairing.Code{Nameplate: l.Nameplate, Password: l.Secret}, a.ID.ID, nil, []byte("b"))
	if err == nil || err.Error() != "unreadable keys" {
		t.Fatalf("expected a refusal, got %v", err)
	}
	if a.IsMember(b.ID.ID) || a.Status().Inviting {
		t.Fatal("once refused, the machine is not allowed and the link is used up")
	}
}

func hostConnected(h host.Host, p peer.ID) bool { return len(h.Network().ConnsToPeer(p)) > 0 }

func TestCircuitRelays(t *testing.T) {
	r := "12D3KooWHriTZsJadiPQKTRfWZuMMMHSJ1w65dk6M1kTR7yB9wW5"
	a := "12D3KooWEMME5qaGcncuZJkc57fzN6vAf7C9AJR7MtTR218jtykq"
	got := circuitRelays([]ma.Multiaddr{
		ma.StringCast("/dns4/relay.agentcompanion.app/udp/443/quic-v1/p2p/" + r + "/p2p-circuit/p2p/" + a),
		ma.StringCast("/dns4/relay.agentcompanion.app/tcp/443/p2p/" + r + "/p2p-circuit/p2p/" + a),
		ma.StringCast("/ip4/192.0.2.1/tcp/4001/p2p/" + a),
	})
	if len(got) != 1 || got[0].String() != r {
		t.Fatalf("relays %v, want only %s", got, r)
	}
}

// The relay forgets a node's slot as soon as the connection to it drops (network
// outage, sleep). The node must reserve again right away, not at the slot's
// expiry an hour later: until then no member could reach it through the relay.
func TestReservationAfterRelayConnectionDrops(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	rh, r := testRelayHost(t)
	a := testNode(t, ctx, "a", r)
	waitReservation(t, a, r.ID)

	if err := rh.Network().ClosePeer(a.ID.ID); err != nil {
		t.Fatal(err)
	}
	// A member that never met a: it only knows the way through the relay.
	b := testNode(t, ctx, "b", r)
	a.SetAllowed([]peer.ID{b.ID.ID})
	b.SetAllowed([]peer.ID{a.ID.ID})
	deadline := time.Now().Add(20 * time.Second)
	for {
		c, stop := context.WithTimeout(ctx, 5*time.Second)
		_, err := b.Reach(c, a.ID.ID, nil)
		stop()
		if err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("a unreachable through the relay after its connection dropped: %v", err)
		}
		time.Sleep(500 * time.Millisecond)
	}
	if !a.Host.Reserved(r.ID) || !a.Host.LostSince(r.ID).IsZero() {
		t.Fatalf("reserved %v, lost since %v: the slot is held again", a.Host.Reserved(r.ID), a.Host.LostSince(r.ID))
	}
}
