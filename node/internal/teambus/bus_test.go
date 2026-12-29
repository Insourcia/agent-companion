package teambus

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
)

// offline: a network where nobody is reachable, to test the queue alone.
type offline struct{ self peer.ID }

func (o offline) Self() peer.ID                        { return o.self }
func (o offline) Connected(peer.ID) bool               { return false }
func (o offline) Reach(context.Context, peer.ID) error { return errors.New("offline") }
func (o offline) Open(context.Context, peer.ID) (network.Stream, error) {
	return nil, errors.New("offline")
}

func newPeer(t *testing.T) peer.ID {
	t.Helper()
	_, pub, err := crypto.GenerateEd25519Key(nil)
	if err != nil {
		t.Fatal(err)
	}
	id, err := peer.IDFromPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func TestQueueSurvivesReopen(t *testing.T) {
	dir := t.TempDir()
	me, other := newPeer(t), newPeer(t)
	b, err := Open(dir, offline{me})
	if err != nil {
		t.Fatal(err)
	}
	b.SetTeams([]Team{{ID: "t", Peers: []peer.ID{other}}})
	o, err := b.Send(Item{Team: "t", Kind: KindMessage, Payload: []byte("x")}, []peer.ID{other, me}, time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	if len(o.To) != 1 || o.To[0] != other.String() {
		t.Fatalf("recipients %v: this node must not be one", o.To)
	}
	again, err := Open(dir, offline{me})
	if err != nil {
		t.Fatal(err)
	}
	q := again.Queue("t")
	if len(q) != 1 || q[0].Item.ID != o.Item.ID || q[0].Item.Payload != nil {
		t.Fatalf("queue after reopen: %+v", q)
	}
	if _, ok := again.Outgoing(o.Item.ID); !ok {
		t.Fatal("item lost")
	}
	if !again.Cancel(o.Item.ID) || len(again.Queue("")) != 0 {
		t.Fatal("cancel")
	}
	if third, _ := Open(dir, offline{me}); len(third.Queue("")) != 0 {
		t.Fatal("cancelled item came back")
	}
}

func TestSendChecksMembership(t *testing.T) {
	me, member, stranger := newPeer(t), newPeer(t), newPeer(t)
	b, err := Open(t.TempDir(), offline{me})
	if err != nil {
		t.Fatal(err)
	}
	b.SetTeams([]Team{{ID: "t", Peers: []peer.ID{member}}})
	if _, err := b.Send(Item{Team: "t", Kind: KindMessage, Payload: []byte("x")}, []peer.ID{stranger}, 0); err == nil {
		t.Fatal("a stranger was accepted as recipient")
	}
	if _, err := b.Send(Item{Team: "other", Kind: KindMessage, Payload: []byte("x")}, []peer.ID{member}, 0); err == nil {
		t.Fatal("unknown team accepted")
	}
	if _, err := b.Send(Item{Team: "t", Kind: KindRegistry, Payload: []byte("x")}, []peer.ID{member}, 0); err == nil {
		t.Fatal("the registry must not go through the queue")
	}
	if _, err := b.Send(Item{ID: "../x", Team: "t", Kind: KindMessage, Payload: []byte("x")}, []peer.ID{member}, 0); err == nil {
		t.Fatal("an id that is not a file name was accepted")
	}
	if !b.Member("t", member) || b.Member("t", stranger) || b.MemberOfAny(stranger) {
		t.Fatal("membership")
	}
}

// receive: from a member of the item's team only, once per sender and id, and
// the event survives a reopen until it is acknowledged.
func TestReceiveDedupAndEvents(t *testing.T) {
	dir := t.TempDir()
	me, member, other := newPeer(t), newPeer(t), newPeer(t)
	b, _ := Open(dir, offline{me})
	b.SetTeams([]Team{{ID: "t", Peers: []peer.ID{member}}, {ID: "u", Peers: []peer.ID{other}}})
	it := Item{ID: "abc", Team: "t", Kind: KindMessage, Payload: []byte("hi")}
	if err := b.receive(other, it); !errors.Is(err, errNotMember) {
		t.Fatalf("member of another team only: %v", err)
	}
	if err := b.receive(member, it); err != nil {
		t.Fatal(err)
	}
	if err := b.receive(member, it); err != nil {
		t.Fatal(err)
	}
	if err := b.receive(member, Item{ID: "abc", Team: "t", Kind: "", Payload: []byte("hi")}); err == nil {
		t.Fatal("item without kind accepted")
	}
	evs := b.Events(context.Background(), 0)
	if len(evs) != 1 || evs[0].Type != "received" || evs[0].From != member.String() {
		t.Fatalf("events %+v", evs)
	}
	again, _ := Open(dir, offline{me})
	again.SetTeams([]Team{{ID: "t", Peers: []peer.ID{member}}})
	if evs := again.Events(context.Background(), 0); len(evs) != 1 {
		t.Fatalf("events after reopen: %d", len(evs))
	}
	if err := again.receive(member, it); err != nil {
		t.Fatal(err)
	}
	if n := again.Ack([]int64{evs[0].Seq}); n != 1 {
		t.Fatalf("acknowledged %d", n)
	}
	if evs := again.Events(context.Background(), 0); len(evs) != 0 {
		t.Fatalf("events after ack: %d (a retransmission must not come back)", len(evs))
	}
}

func TestExpiry(t *testing.T) {
	me, member := newPeer(t), newPeer(t)
	b, _ := Open(t.TempDir(), offline{me})
	b.SetTeams([]Team{{ID: "t", Peers: []peer.ID{member}}})
	o, err := b.Send(Item{Team: "t", Kind: KindMessage, Payload: []byte("x")}, []peer.ID{member}, time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(5 * time.Millisecond)
	b.expire()
	evs := b.Events(context.Background(), 0)
	if len(b.Queue("")) != 0 || len(evs) != 1 || evs[0].Type != "expired" || evs[0].ID != o.Item.ID {
		t.Fatalf("queue %d, events %+v", len(b.Queue("")), evs)
	}
}

func TestEventsWait(t *testing.T) {
	me, member := newPeer(t), newPeer(t)
	b, _ := Open(t.TempDir(), offline{me})
	b.SetTeams([]Team{{ID: "t", Peers: []peer.ID{member}}})
	go func() {
		time.Sleep(50 * time.Millisecond)
		_ = b.receive(member, Item{ID: "w", Team: "t", Kind: KindMessage, Payload: []byte("x")})
	}()
	start := time.Now()
	evs := b.Events(context.Background(), 5*time.Second)
	if len(evs) != 1 || time.Since(start) > 2*time.Second {
		t.Fatalf("long poll: %d events after %s", len(evs), time.Since(start))
	}
}

// A failed attempt is reported with its error, but only when it happened after
// the given time: an older failure says nothing about a send made since.
func TestLastFailure(t *testing.T) {
	me, member := newPeer(t), newPeer(t)
	b, _ := Open(t.TempDir(), offline{me})
	b.SetTeams([]Team{{ID: "t", Peers: []peer.ID{member}}})
	start := time.Now()
	if _, err := b.Send(Item{Team: "t", Kind: KindMessage, Payload: []byte("x")}, []peer.ID{member}, time.Hour); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	b.work(ctx)
	var f Failure
	var ok bool
	for i := 0; i < 50 && !ok; i++ {
		time.Sleep(20 * time.Millisecond)
		f, ok = b.LastFailure(member, start)
	}
	if !ok || f.Err != "offline" {
		t.Fatalf("failure %+v, %v: the attempt failed with the network's error", f, ok)
	}
	if _, ok := b.LastFailure(member, time.Now().Add(time.Second)); ok {
		t.Fatal("a failure older than the send must not be reported")
	}
}
