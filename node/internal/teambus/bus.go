// Package teambus carries a team's items between members' nodes: bus messages
// and the signed registry. The node never reads them: the daemon seals each
// item end to end (team key or recipients' keys) before handing it over, and
// opens what comes in. What the node adds is delivery:
//
//   - a send queue at the sender, on disk, kept until each recipient's node has
//     stored the item (receipt), or until it expires;
//   - delivery as soon as the recipient is reachable: on every new connection to
//     a member, at start, and on a timer with backoff otherwise;
//   - the team registry pushed to every member on contact and on every change,
//     so a member who was away learns about newcomers and removals;
//   - membership checks on both sides: an item is only sent to, and only accepted
//     from, a peer the daemon lists in that team.
package teambus

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"slices"
	"sort"
	"sync"
	"time"

	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
)

// Proto is the libp2p protocol of the team bus.
const Proto = "/agco/team/1"

// Kinds of items. The node only treats "registry" differently (pushed on
// contact, never queued); the others are opaque.
const (
	KindMessage  = "message"
	KindRegistry = "registry"
)

const (
	// DefaultTTL: an item nobody could deliver is given up after two weeks,
	// and the daemon is told ("expired" event).
	DefaultTTL = 14 * 24 * time.Hour
	maxTTL     = 60 * 24 * time.Hour
	// MaxPayload bounds an item: a bus message is at most 4000 characters, a
	// registry a few tens of KB.
	MaxPayload  = 1 << 20
	maxFrame    = MaxPayload + 64<<10
	maxOutbox   = 10000
	maxEvents   = 20000
	seenFor     = 30 * 24 * time.Hour
	retryMin    = 15 * time.Second
	retryMax    = 5 * time.Minute
	tick        = 15 * time.Second
	sendTimeout = 30 * time.Second
)

// Item is what travels between two nodes.
type Item struct {
	ID      string `json:"id"`
	Team    string `json:"team"`
	Kind    string `json:"kind"`
	Payload []byte `json:"payload"`
	// Created: when the sender queued it (ms since 1970), for display and order.
	Created int64 `json:"created"`
}

// Outgoing is an item in the send queue.
type Outgoing struct {
	Item Item     `json:"item"`
	To   []string `json:"to"`
	// Delivered: recipient → time its node stored the item.
	Delivered map[string]int64 `json:"delivered"`
	// Dropped: recipient → why it will not get the item (no longer a member).
	Dropped map[string]string `json:"dropped,omitempty"`
	Expires int64             `json:"expires"`
}

func (o *Outgoing) pending() []string {
	var out []string
	for _, p := range o.To {
		if _, ok := o.Delivered[p]; ok {
			continue
		}
		if _, ok := o.Dropped[p]; ok {
			continue
		}
		out = append(out, p)
	}
	return out
}

// Event is what the daemon reads from the node, until it acknowledges it.
type Event struct {
	Seq int64 `json:"seq"`
	// Type: "received" (an item from a member), "delivered" (a recipient's node
	// stored one of ours), "expired" or "dropped" (it will not be delivered).
	Type   string `json:"type"`
	From   string `json:"from,omitempty"`
	Peer   string `json:"peer,omitempty"`
	Item   *Item  `json:"item,omitempty"`
	ID     string `json:"id,omitempty"`
	Team   string `json:"team,omitempty"`
	Reason string `json:"reason,omitempty"`
	At     int64  `json:"at"`
}

// Team is a team as the daemon describes it to the node: the peers of its
// members' Macs (this one excluded) and its current registry, opaque.
type Team struct {
	ID       string
	Peers    []peer.ID
	Registry []byte
}

// Network is what the bus needs from the host.
type Network interface {
	Self() peer.ID
	Connected(p peer.ID) bool
	Reach(ctx context.Context, p peer.ID) error
	Open(ctx context.Context, p peer.ID) (network.Stream, error)
}

// Bus is the team bus of one node.
type Bus struct {
	net   Network
	store *store

	mu      sync.Mutex
	teams   map[string]Team
	outbox  map[string]*Outgoing
	events  []Event
	lastSeq int64
	seen    map[string]int64
	// pushed: peer → team → digest of the registry this node already pushed to it.
	pushed map[peer.ID]map[string]string
	// retry: peer → when to try reaching it again, and the current backoff.
	retry   map[peer.ID]time.Time
	backoff map[peer.ID]time.Duration
	// failure: peer → the last failed delivery attempt, until one succeeds.
	failure map[peer.ID]Failure
	busy    map[peer.ID]bool
	waiters []chan struct{}
	kick    chan struct{}
}

// Open loads the queue and the unacknowledged events from dir.
func Open(dir string, n Network) (*Bus, error) {
	st, err := openStore(dir)
	if err != nil {
		return nil, err
	}
	b := &Bus{net: n, store: st, teams: map[string]Team{}, pushed: map[peer.ID]map[string]string{},
		retry: map[peer.ID]time.Time{}, backoff: map[peer.ID]time.Duration{}, failure: map[peer.ID]Failure{},
		busy: map[peer.ID]bool{}, kick: make(chan struct{}, 1)}
	if b.outbox, err = st.loadOutbox(); err != nil {
		return nil, err
	}
	if b.events, err = st.loadEvents(); err != nil {
		return nil, err
	}
	for _, e := range b.events {
		b.lastSeq = max(b.lastSeq, e.Seq)
	}
	if b.seen, err = st.loadSeen(); err != nil {
		return nil, err
	}
	return b, nil
}

// Run delivers the queue until ctx ends.
func (b *Bus) Run(ctx context.Context) {
	t := time.NewTicker(tick)
	defer t.Stop()
	for {
		b.expire()
		b.work(ctx)
		select {
		case <-ctx.Done():
			return
		case <-b.kick:
		case <-t.C:
		}
	}
}

func (b *Bus) wake() {
	select {
	case b.kick <- struct{}{}:
	default:
	}
}

func digest(p []byte) string {
	h := sha256.Sum256(p)
	return hex.EncodeToString(h[:])
}

// SetTeams replaces the teams. A registry that changed is pushed again to every
// member; a peer that left every team gets nothing more from the queue.
func (b *Bus) SetTeams(teams []Team) {
	b.mu.Lock()
	n := make(map[string]Team, len(teams))
	for _, t := range teams {
		n[t.ID] = t
	}
	b.teams = n
	b.mu.Unlock()
	b.wake()
}

// Member says whether p is listed in the team.
func (b *Bus) Member(team string, p peer.ID) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.member(team, p)
}

func (b *Bus) member(team string, p peer.ID) bool {
	t, ok := b.teams[team]
	return ok && slices.Contains(t.Peers, p)
}

// MemberOfAny says whether p is listed in at least one team.
func (b *Bus) MemberOfAny(p peer.ID) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, t := range b.teams {
		if slices.Contains(t.Peers, p) {
			return true
		}
	}
	return false
}

// Contact: a connection to p was just opened. Whatever waits for it goes now.
func (b *Bus) Contact(p peer.ID) {
	b.mu.Lock()
	delete(b.retry, p)
	delete(b.backoff, p)
	b.mu.Unlock()
	b.wake()
}

// NewID draws an item ID.
func NewID() string {
	var r [16]byte
	_, _ = rand.Read(r[:])
	return hex.EncodeToString(r[:])
}

// Send queues an item for the given recipients. Recipients that are not
// members of the team are refused: the daemon computes them from the same
// registry, so this only catches a mismatch.
func (b *Bus) Send(it Item, to []peer.ID, ttl time.Duration) (*Outgoing, error) {
	if it.ID == "" {
		it.ID = NewID()
	}
	if !safeName(it.ID) {
		return nil, fmt.Errorf("invalid item id %q", it.ID)
	}
	if it.Kind == "" || it.Kind == KindRegistry {
		return nil, errors.New("kind expected (the registry goes through \"teams\", not the queue)")
	}
	if len(it.Payload) == 0 || len(it.Payload) > MaxPayload {
		return nil, fmt.Errorf("payload of 1 to %d bytes expected", MaxPayload)
	}
	if len(to) == 0 {
		return nil, errors.New("no recipient")
	}
	if ttl <= 0 {
		ttl = DefaultTTL
	}
	ttl = min(ttl, maxTTL)
	if it.Created == 0 {
		it.Created = time.Now().UnixMilli()
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if _, ok := b.teams[it.Team]; !ok {
		return nil, fmt.Errorf("unknown team %q", it.Team)
	}
	if old, ok := b.outbox[it.ID]; ok {
		return old, nil
	}
	if len(b.outbox) >= maxOutbox {
		return nil, fmt.Errorf("send queue full (%d items)", maxOutbox)
	}
	o := &Outgoing{Item: it, Delivered: map[string]int64{}, Expires: time.Now().Add(ttl).UnixMilli()}
	for _, p := range to {
		if p == b.net.Self() {
			continue
		}
		if !b.member(it.Team, p) {
			return nil, fmt.Errorf("%s is not a member of team %s", p, it.Team)
		}
		if !slices.Contains(o.To, p.String()) {
			o.To = append(o.To, p.String())
		}
	}
	if len(o.To) == 0 {
		return nil, errors.New("no recipient other than this node")
	}
	if err := b.store.saveOutgoing(o); err != nil {
		return nil, err
	}
	b.outbox[it.ID] = o
	for _, p := range o.To {
		if id, err := peer.Decode(p); err == nil {
			delete(b.retry, id)
		}
	}
	defer b.wake()
	c := *o
	return &c, nil
}

// Status of one queued item, as the daemon reads it back.
func (b *Bus) Outgoing(id string) (Outgoing, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	o, ok := b.outbox[id]
	if !ok {
		return Outgoing{}, false
	}
	return copyOut(o), true
}

func copyOut(o *Outgoing) Outgoing {
	c := *o
	c.Item.Payload = nil
	c.Delivered = map[string]int64{}
	for k, v := range o.Delivered {
		c.Delivered[k] = v
	}
	if o.Dropped != nil {
		c.Dropped = map[string]string{}
		for k, v := range o.Dropped {
			c.Dropped[k] = v
		}
	}
	return c
}

// Queue lists the items still waiting for a recipient, oldest first, without
// their payload.
func (b *Bus) Queue(team string) []Outgoing {
	b.mu.Lock()
	defer b.mu.Unlock()
	var out []Outgoing
	for _, o := range b.outbox {
		if team == "" || o.Item.Team == team {
			out = append(out, copyOut(o))
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Item.Created < out[j].Item.Created })
	return out
}

// Cancel removes an item from the queue: recipients that did not get it never will.
func (b *Bus) Cancel(id string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if _, ok := b.outbox[id]; !ok {
		return false
	}
	delete(b.outbox, id)
	b.store.deleteOutgoing(id)
	return true
}

// Events returns the unacknowledged events, waiting up to wait for one.
func (b *Bus) Events(ctx context.Context, wait time.Duration) []Event {
	b.mu.Lock()
	if len(b.events) > 0 || wait <= 0 {
		out := slices.Clone(b.events)
		b.mu.Unlock()
		return out
	}
	ch := make(chan struct{})
	b.waiters = append(b.waiters, ch)
	b.mu.Unlock()
	t := time.NewTimer(wait)
	defer t.Stop()
	select {
	case <-ch:
	case <-t.C:
	case <-ctx.Done():
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	return slices.Clone(b.events)
}

// Ack forgets the events up to and including these sequence numbers.
func (b *Bus) Ack(seqs []int64) int {
	b.mu.Lock()
	defer b.mu.Unlock()
	n := 0
	b.events = slices.DeleteFunc(b.events, func(e Event) bool {
		if slices.Contains(seqs, e.Seq) {
			b.store.deleteEvent(e.Seq)
			n++
			return true
		}
		return false
	})
	return n
}

// event records an event (lock held). It is on disk before it is announced.
func (b *Bus) event(e Event) error {
	if len(b.events) >= maxEvents {
		return errors.New("the daemon is not reading the node's events")
	}
	// Increasing across restarts, and below 2^53 so the daemon's JSON reads it exactly.
	b.lastSeq = max(b.lastSeq+1, time.Now().UnixMilli()*1000)
	e.Seq = b.lastSeq
	if e.At == 0 {
		e.At = time.Now().UnixMilli()
	}
	if err := b.store.saveEvent(e); err != nil {
		return err
	}
	b.events = append(b.events, e)
	for _, w := range b.waiters {
		close(w)
	}
	b.waiters = nil
	return nil
}

func (b *Bus) expire() {
	now := time.Now().UnixMilli()
	b.mu.Lock()
	defer b.mu.Unlock()
	for id, o := range b.outbox {
		if now >= o.Expires {
			for _, p := range o.pending() {
				_ = b.event(Event{Type: "expired", ID: id, Team: o.Item.Team, Peer: p})
			}
			delete(b.outbox, id)
			b.store.deleteOutgoing(id)
		}
	}
	changed := false
	for k, t := range b.seen {
		if now-t > seenFor.Milliseconds() {
			delete(b.seen, k)
			changed = true
		}
	}
	if changed {
		_ = b.store.saveSeen(b.seen)
	}
}

// job is what one peer is waiting for.
type job struct {
	registries []Item
	items      []string
}

// work starts a delivery for every peer that has something waiting.
func (b *Bus) work(ctx context.Context) {
	now := time.Now()
	b.mu.Lock()
	jobs := map[peer.ID]*job{}
	get := func(p peer.ID) *job {
		j := jobs[p]
		if j == nil {
			j = &job{}
			jobs[p] = j
		}
		return j
	}
	for _, t := range b.teams {
		if len(t.Registry) == 0 {
			continue
		}
		d := digest(t.Registry)
		for _, p := range t.Peers {
			if b.pushed[p][t.ID] != d {
				get(p).registries = append(get(p).registries, Item{ID: "registry-" + d[:40], Team: t.ID, Kind: KindRegistry, Payload: t.Registry, Created: now.UnixMilli()})
			}
		}
	}
	for id, o := range b.outbox {
		changed := false
		for _, ps := range o.pending() {
			p, err := peer.Decode(ps)
			if err != nil || !b.member(o.Item.Team, p) {
				// Removed from the team since the item was queued: it does not get it.
				if o.Dropped == nil {
					o.Dropped = map[string]string{}
				}
				o.Dropped[ps] = "no longer a member of the team"
				_ = b.event(Event{Type: "dropped", ID: id, Team: o.Item.Team, Peer: ps, Reason: o.Dropped[ps]})
				changed = true
				continue
			}
			get(p).items = append(get(p).items, id)
		}
		if len(o.pending()) == 0 {
			delete(b.outbox, id)
			b.store.deleteOutgoing(id)
		} else if changed {
			_ = b.store.saveOutgoing(o)
		}
	}
	var start []peer.ID
	for p, j := range jobs {
		if b.busy[p] || p == b.net.Self() {
			continue
		}
		if !b.net.Connected(p) && now.Before(b.retry[p]) {
			continue
		}
		sort.Slice(j.items, func(x, y int) bool { return b.outbox[j.items[x]].Item.Created < b.outbox[j.items[y]].Item.Created })
		b.busy[p] = true
		start = append(start, p)
	}
	b.mu.Unlock()
	for _, p := range start {
		go b.deliver(ctx, p, jobs[p])
	}
}

func (b *Bus) failed(p peer.ID, err error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	d := b.backoff[p]
	d = min(max(d*2, retryMin), retryMax)
	b.backoff[p] = d
	b.retry[p] = time.Now().Add(d)
	b.failure[p] = Failure{At: time.Now(), Err: err.Error()}
}

// Failure is a failed attempt to deliver to a peer.
type Failure struct {
	At  time.Time
	Err string
}

// LastFailure returns the last failed attempt to deliver to the peer, if it
// happened at or after since and no attempt succeeded afterwards.
func (b *Bus) LastFailure(p peer.ID, since time.Time) (Failure, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	f, ok := b.failure[p]
	if !ok || f.At.Before(since) {
		return Failure{}, false
	}
	return f, true
}

func (b *Bus) deliver(ctx context.Context, p peer.ID, j *job) {
	defer func() {
		b.mu.Lock()
		delete(b.busy, p)
		b.mu.Unlock()
	}()
	c, cancel := context.WithTimeout(ctx, sendTimeout+time.Duration(len(j.items))*time.Second)
	defer cancel()
	if !b.net.Connected(p) {
		if err := b.net.Reach(c, p); err != nil {
			b.failed(p, err)
			return
		}
	}
	s, err := b.net.Open(c, p)
	if err != nil {
		b.failed(p, err)
		return
	}
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(sendTimeout + time.Duration(len(j.items))*time.Second))
	r := bufio.NewReader(s)
	for _, it := range j.registries {
		if err := exchange(s, r, it); err != nil {
			b.failed(p, err)
			_ = s.Reset()
			return
		}
		b.mu.Lock()
		if b.pushed[p] == nil {
			b.pushed[p] = map[string]string{}
		}
		b.pushed[p][it.Team] = it.ID[len("registry-"):]
		b.mu.Unlock()
	}
	for _, id := range j.items {
		b.mu.Lock()
		o, ok := b.outbox[id]
		var it Item
		if ok {
			it = o.Item
		}
		member := ok && b.member(it.Team, p)
		b.mu.Unlock()
		if !member {
			continue
		}
		if err := exchange(s, r, it); err != nil {
			log.Printf("team bus: item %s to %s: %v", short(id), p.ShortString(), err)
			b.failed(p, err)
			_ = s.Reset()
			return
		}
		b.mu.Lock()
		if o, ok := b.outbox[id]; ok {
			o.Delivered[p.String()] = time.Now().UnixMilli()
			_ = b.event(Event{Type: "delivered", ID: id, Team: o.Item.Team, Peer: p.String()})
			if len(o.pending()) == 0 {
				delete(b.outbox, id)
				b.store.deleteOutgoing(id)
			} else {
				_ = b.store.saveOutgoing(o)
			}
		}
		b.mu.Unlock()
	}
	b.mu.Lock()
	delete(b.backoff, p)
	delete(b.retry, p)
	delete(b.failure, p)
	b.mu.Unlock()
}

func short(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

type answer struct {
	OK    bool   `json:"ok,omitempty"`
	Error string `json:"error,omitempty"`
}

// exchange sends one item and waits for the receiver's receipt.
func exchange(w io.Writer, r *bufio.Reader, it Item) error {
	if err := writeFrame(w, it); err != nil {
		return err
	}
	var a answer
	if err := readFrame(r, &a); err != nil {
		return err
	}
	if !a.OK {
		return fmt.Errorf("refused: %s", a.Error)
	}
	return nil
}

func writeFrame(w io.Writer, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if len(b) > maxFrame {
		return errors.New("frame too long")
	}
	var h [4]byte
	binary.BigEndian.PutUint32(h[:], uint32(len(b)))
	if _, err := w.Write(h[:]); err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

func readFrame(r *bufio.Reader, v any) error {
	var h [4]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return err
	}
	n := binary.BigEndian.Uint32(h[:])
	if n > maxFrame {
		return errors.New("frame too long")
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

// Handle serves a stream from another node. The remote peer must be listed in
// at least one team to be served at all, and in the item's team for the item
// to be accepted. The receipt goes out once the item is on disk.
func (b *Bus) Handle(s network.Stream) {
	remote := s.Conn().RemotePeer()
	if !b.MemberOfAny(remote) {
		_ = s.Reset()
		return
	}
	defer s.Close()
	r := bufio.NewReader(s)
	for {
		_ = s.SetReadDeadline(time.Now().Add(2 * time.Minute))
		var it Item
		if err := readFrame(r, &it); err != nil {
			if !errors.Is(err, io.EOF) {
				_ = s.Reset()
			}
			return
		}
		_ = s.SetWriteDeadline(time.Now().Add(sendTimeout))
		if err := b.receive(remote, it); err != nil {
			_ = writeFrame(s, answer{Error: err.Error()})
			if errors.Is(err, errNotMember) {
				_ = s.Reset()
				return
			}
			continue
		}
		if err := writeFrame(s, answer{OK: true}); err != nil {
			return
		}
	}
}

var errNotMember = errors.New("not a member of this team")

func (b *Bus) receive(from peer.ID, it Item) error {
	if !safeName(it.ID) || it.Kind == "" || len(it.Kind) > 32 || len(it.Payload) == 0 || len(it.Payload) > MaxPayload {
		return errors.New("malformed item")
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if !b.member(it.Team, from) {
		return errNotMember
	}
	key := from.String() + "/" + it.ID
	if _, dup := b.seen[key]; dup {
		return nil // retransmission after a lost receipt: already stored
	}
	if err := b.event(Event{Type: "received", From: from.String(), Item: &it}); err != nil {
		return err
	}
	b.seen[key] = time.Now().UnixMilli()
	if err := b.store.saveSeen(b.seen); err != nil {
		log.Printf("team bus: seen list not saved: %v", err)
	}
	return nil
}
