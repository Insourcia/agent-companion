package service

import (
	"bytes"
	"context"
	"testing"
	"time"

	"github.com/libp2p/go-libp2p/core/peer"
	ma "github.com/multiformats/go-multiaddr"

	"agentcompanion/node/internal/pairing"
	"agentcompanion/node/internal/teambus"
)

const testTeam = "p_team"

// circuit: the address of a node through the relay, as an invitation link gives it.
func circuit(t *testing.T, r peer.AddrInfo, p peer.ID) []ma.Multiaddr {
	t.Helper()
	var out []ma.Multiaddr
	for _, a := range r.Addrs {
		m, err := ma.NewMultiaddr(a.String() + "/p2p/" + r.ID.String() + "/p2p-circuit/p2p/" + p.String())
		if err != nil {
			t.Fatal(err)
		}
		out = append(out, m)
	}
	return out
}

// joinByLink: b joins a through a link (nameplate and secret), reached through the relay.
func joinByLink(t *testing.T, ctx context.Context, r peer.AddrInfo, a, b *Service, nameplate string) {
	t.Helper()
	code, err := a.Invite(ctx, Invitation{Nameplate: nameplate, Secret: "secret-" + nameplate + "-0123456789", Payload: []byte("grant"), Link: true, Duration: time.Minute})
	if err != nil {
		t.Fatal(err)
	}
	p, got, err := b.Join(ctx, pairing.Code{Nameplate: code.Nameplate, Password: code.Password}, a.ID.ID, circuit(t, r, a.ID.ID), []byte("request"))
	if err != nil {
		t.Fatalf("join %s: %v", nameplate, err)
	}
	if p != a.ID.ID || string(got) != "grant" {
		t.Fatalf("joined %s, got %q", p, got)
	}
}

func team(registry string, peers ...*Service) []teambus.Team {
	t := teambus.Team{ID: testTeam, Registry: []byte(registry)}
	for _, p := range peers {
		t.Peers = append(t.Peers, p.ID.ID)
	}
	return []teambus.Team{t}
}

// waitEvent waits for an event matching ok, and acknowledges everything read.
func waitEvent(t *testing.T, s *Service, what string, d time.Duration, ok func(teambus.Event) bool) teambus.Event {
	t.Helper()
	end := time.Now().Add(d)
	for time.Now().Before(end) {
		evs := s.Bus.Events(context.Background(), time.Second)
		var seqs []int64
		for _, e := range evs {
			seqs = append(seqs, e.Seq)
		}
		s.Bus.Ack(seqs)
		for _, e := range evs {
			if ok(e) {
				return e
			}
		}
	}
	t.Fatalf("%s: no such event within %s", what, d)
	return teambus.Event{}
}

func received(kind string, payload string) func(teambus.Event) bool {
	return func(e teambus.Event) bool {
		return e.Type == "received" && e.Item != nil && e.Item.Kind == kind && bytes.Equal(e.Item.Payload, []byte(payload))
	}
}

func neverReceives(t *testing.T, s *Service, d time.Duration, payload string) {
	t.Helper()
	end := time.Now().Add(d)
	for time.Now().Before(end) {
		for _, e := range s.Bus.Events(context.Background(), 200*time.Millisecond) {
			if e.Item != nil && bytes.Equal(e.Item.Payload, []byte(payload)) {
				t.Fatalf("%s received %q", s.Name, payload)
			}
		}
	}
}

// Three Macs through a local relay: two join by link, the registry reaches the
// member who was there before the newcomer, messages go through, a message to
// a Mac that is off waits in the sender's queue across restarts of both, and a
// removed Mac is cut off on both sides.
func TestTeamBusThreeNodes(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	r := testRelay(t)
	dirB, dirC := t.TempDir(), t.TempDir()
	a := testNode(t, ctx, "a", r)
	b := testNodeAt(t, ctx, dirB, "b", r)
	c := testNodeAt(t, ctx, dirC, "c", r)
	waitReservation(t, a, r.ID)

	// Join: b, then c. After each arrival the daemons give their nodes the new registry.
	joinByLink(t, ctx, r, a, b, "link-b")
	a.SetTeams(team("registry-1", b))
	b.SetTeams(team("registry-1", a))
	joinByLink(t, ctx, r, a, c, "link-c")
	a.SetTeams(team("registry-2", b, c))
	c.SetTeams(team("registry-2", a, b))

	// b was away from the second arrival: the registry reaches it from a (change
	// pushed to every member), and from c on contact.
	waitEvent(t, b, "registry 2 at b", 30*time.Second, received(teambus.KindRegistry, "registry-2"))
	b.SetTeams(team("registry-2", a, c))

	// Message from b to c, with a receipt at b.
	o, err := b.Bus.Send(teambus.Item{Team: testTeam, Kind: teambus.KindMessage, Payload: []byte("hello c")}, []peer.ID{c.ID.ID}, 0)
	if err != nil {
		t.Fatal(err)
	}
	waitEvent(t, c, "message at c", 30*time.Second, received(teambus.KindMessage, "hello c"))
	waitEvent(t, b, "receipt at b", 30*time.Second, func(e teambus.Event) bool {
		return e.Type == "delivered" && e.ID == o.Item.ID && e.Peer == c.ID.ID.String()
	})

	// c goes off. b queues a message for it, then b restarts too: the queue is on disk.
	c.Close()
	if _, err := b.Bus.Send(teambus.Item{Team: testTeam, Kind: teambus.KindMessage, Payload: []byte("while you were away")}, []peer.ID{c.ID.ID}, 0); err != nil {
		t.Fatal(err)
	}
	time.Sleep(time.Second)
	if q := b.Bus.Queue(testTeam); len(q) != 1 {
		t.Fatalf("queue at b: %d items, expected 1", len(q))
	}
	b.Close()
	b = testNodeAt(t, ctx, dirB, "b", r)
	b.SetTeams(team("registry-2", a, c))
	if q := b.Bus.Queue(testTeam); len(q) != 1 {
		t.Fatalf("queue at b after restart: %d items, expected 1", len(q))
	}
	waitReservation(t, b, r.ID)
	c = testNodeAt(t, ctx, dirC, "c", r)
	c.SetTeams(team("registry-2", a, b))
	waitEvent(t, c, "queued message at c", 60*time.Second, received(teambus.KindMessage, "while you were away"))

	// Removal of c: a writes registry 3 without it, b learns it and drops c.
	a.SetTeams(team("registry-3", b))
	waitEvent(t, b, "registry 3 at b", 30*time.Second, received(teambus.KindRegistry, "registry-3"))
	b.SetTeams(team("registry-3", a))
	if _, err := b.Bus.Send(teambus.Item{Team: testTeam, Kind: teambus.KindMessage, Payload: []byte("after removal")}, []peer.ID{c.ID.ID}, 0); err == nil {
		t.Fatal("b must refuse to queue a message for a removed member")
	}
	if _, err := a.Bus.Send(teambus.Item{Team: testTeam, Kind: teambus.KindMessage, Payload: []byte("to b only")}, []peer.ID{b.ID.ID}, 0); err != nil {
		t.Fatal(err)
	}
	waitEvent(t, b, "message at b", 30*time.Second, received(teambus.KindMessage, "to b only"))
	// c's daemon has not heard of its removal: its node still tries, and is refused.
	if _, err := c.Bus.Send(teambus.Item{Team: testTeam, Kind: teambus.KindMessage, Payload: []byte("from the removed")}, []peer.ID{b.ID.ID}, 0); err != nil {
		t.Fatal(err)
	}
	neverReceives(t, b, 5*time.Second, "from the removed")
	neverReceives(t, c, time.Second, "to b only")
	if b.Bus.MemberOfAny(c.ID.ID) || b.IsMember(c.ID.ID) {
		t.Fatal("c is still a member at b")
	}
}

// A message queued for a member who is removed before it is delivered is
// dropped, and the daemon is told.
func TestQueuedItemDroppedOnRemoval(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	a := testNode(t, ctx, "a")
	gone := testNode(t, ctx, "gone")
	gone.Close()
	a.SetTeams(team("registry-1", gone))
	o, err := a.Bus.Send(teambus.Item{Team: testTeam, Kind: teambus.KindMessage, Payload: []byte("never")}, []peer.ID{gone.ID.ID}, 0)
	if err != nil {
		t.Fatal(err)
	}
	a.SetTeams(team("registry-2"))
	e := waitEvent(t, a, "dropped", 30*time.Second, func(e teambus.Event) bool { return e.Type == "dropped" && e.ID == o.Item.ID })
	if e.Peer != gone.ID.ID.String() {
		t.Fatalf("dropped for %s", e.Peer)
	}
	if q := a.Bus.Queue(""); len(q) != 0 {
		t.Fatalf("queue: %d items left", len(q))
	}
}

// A peer listed in no team is not served by the team bus, even when the
// connection filter lets it in (an invitation is open).
func TestTeamBusRefusesNonMembers(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	a := testNode(t, ctx, "a")
	stranger := testNode(t, ctx, "stranger")
	a.SetTeams(team("registry-1"))
	if _, err := a.Invite(ctx, Invitation{Payload: []byte("x"), Link: true, Duration: time.Minute}); err != nil {
		t.Fatal(err)
	}
	stranger.SetAllowed([]peer.ID{a.ID.ID})
	if err := stranger.Host.Connect(ctx, peer.AddrInfo{ID: a.ID.ID, Addrs: a.Host.Addrs()}); err != nil {
		t.Fatalf("an open invitation lets anyone connect: %v", err)
	}
	st, err := stranger.Host.NewStream(ctx, a.ID.ID, teambus.Proto)
	if err == nil {
		_, _ = st.Write([]byte{0, 0, 0, 2, '{', '}'})
		buf := make([]byte, 8)
		_ = st.SetReadDeadline(time.Now().Add(5 * time.Second))
		if n, err := st.Read(buf); err == nil && n > 0 {
			t.Fatalf("a non-member got an answer from the team bus: %q", buf[:n])
		}
	}
	if evs := a.Bus.Events(ctx, 0); len(evs) != 0 {
		t.Fatalf("events from a non-member: %v", evs)
	}
}
