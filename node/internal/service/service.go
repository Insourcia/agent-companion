// Package service assembles the running node: identity, peer-to-peer host,
// allowed peers and pairing. The node is only a transport: the list of allowed
// peers comes from the daemon (the team's signed registry), which sets it through
// the local socket.
package service

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"sync"
	"time"

	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	ma "github.com/multiformats/go-multiaddr"

	"agentcompanion/node/internal/identity"
	"agentcompanion/node/internal/p2pnet"
	"agentcompanion/node/internal/pairing"
	"agentcompanion/node/internal/teambus"
	"agentcompanion/node/internal/version"
)

const (
	// InviteDuration is the default lifetime of an eight-word code, and
	// maxInviteDuration its upper bound.
	InviteDuration    = 10 * time.Minute
	maxInviteDuration = time.Hour
	// MaxLinkDuration: an invitation link lasts 7 days by default, 30 at most. The
	// daemon reopens it each time the node starts, for the time it has left.
	MaxLinkDuration = 31 * 24 * time.Hour
	// maxAttempts: wrong codes before the invitation is cancelled (SPAKE2 allows a
	// single guess per attempt, three attempts are hopeless against 48 bits).
	maxAttempts = 3
	// neighborWait: time given to mDNS to find the inviting machine on the local
	// network, when no relay knows it.
	neighborWait = 45 * time.Second
	// maxInvites: links open at once on a node.
	maxInvites = 64
)

// ErrNoInvite: no invitation is open on this node.
var ErrNoInvite = errors.New("no invitation in progress")

// Service is the running node.
type Service struct {
	ID   *identity.Identity
	Host *p2pnet.Host
	Name string
	// Bus carries the teams' items (messages, registry) between members.
	Bus *teambus.Bus

	cancel   context.CancelFunc
	mu       sync.Mutex
	allowed  map[peer.ID]bool
	invites  map[string]*invite // by nameplate
	pending  map[string]*invite // deferred arrivals waiting for their payload
	arrivals chan Arrival       // arrivals to hand to the daemon (method "arrival")
}

// Arrival is a machine that came in through an invitation, as the daemon receives it.
type Arrival struct {
	pairing.Newcomer
	Nameplate string `json:"nameplate"`
	// Payload handed over by the newcomer (its public keys and its name).
	Payload []byte `json:"payload,omitempty"`
	// Waiting: the newcomer is waiting for the daemon's payload, to be given with
	// "handover" (or refused) within pairing.HandoverTimeout.
	Waiting bool `json:"waiting"`
}

type invite struct {
	code     pairing.Code
	payload  []byte // handed over as is (eight-word code)
	deferred bool   // payload prepared by the daemon on arrival (invitation link)
	expires  time.Time
	failures int
	handover chan handover // deferred: the daemon's answer
	used     bool          // the code was verified: the payload has gone, once
	done     bool
}

type handover struct {
	payload []byte
	refusal string
}

// Invitation describes what to open.
type Invitation struct {
	// Nameplate and Secret: provided by the daemon for a link (it keeps them and
	// reopens the invitation on restart). Empty: an eight-word code is drawn.
	Nameplate, Secret string
	Payload           []byte
	Deferred          bool
	Duration          time.Duration
	// Link: the joining machine has our peer ID, the nameplate is not put on the
	// relays.
	Link bool
}

// Config of the service.
type Config struct {
	Name   string
	Listen []string
	Relays []peer.AddrInfo
	NoMDNS bool
	// DataDir holds the team bus's queue and events (<DataDir>/bus).
	DataDir string
}

// Start launches the peer-to-peer host.
func Start(ctx context.Context, id *identity.Identity, c Config) (*Service, error) {
	ctx, cancel := context.WithCancel(ctx)
	name := c.Name
	if name == "" {
		name, _ = os.Hostname()
	}
	s := &Service{ID: id, Name: name, cancel: cancel, allowed: map[peer.ID]bool{}, invites: map[string]*invite{}, pending: map[string]*invite{}, arrivals: make(chan Arrival, 16)}
	h, err := p2pnet.New(ctx, p2pnet.Options{
		Key: id.Key, Listen: c.Listen, Relays: c.Relays, NoMDNS: c.NoMDNS, Allow: s.isAllowed,
	})
	if err != nil {
		cancel()
		return nil, err
	}
	s.Host = h
	if c.DataDir == "" {
		cancel()
		h.Close()
		return nil, errors.New("data directory expected (team bus queue)")
	}
	bus, err := teambus.Open(filepath.Join(c.DataDir, "bus"), busNet{s})
	if err != nil {
		cancel()
		h.Close()
		return nil, fmt.Errorf("team bus: %w", err)
	}
	s.Bus = bus
	h.SetStreamHandler(pairing.Proto, s.servePairing)
	h.SetStreamHandler(teambus.Proto, bus.Handle)
	h.Network().Notify(&network.NotifyBundle{ConnectedF: func(_ network.Network, c network.Conn) {
		if p := c.RemotePeer(); bus.MemberOfAny(p) {
			bus.Contact(p)
		}
	}})
	go bus.Run(ctx)
	go s.sweep(ctx)
	return s, nil
}

// busNet is the host as the team bus sees it.
type busNet struct{ s *Service }

func (n busNet) Self() peer.ID            { return n.s.ID.ID }
func (n busNet) Connected(p peer.ID) bool { return n.s.Host.IsConnected(p) }
func (n busNet) Reach(ctx context.Context, p peer.ID) error {
	if !n.s.IsMember(p) {
		return fmt.Errorf("%s is not an allowed peer", p)
	}
	return n.s.Host.Reach(ctx, p, nil)
}
func (n busNet) Open(ctx context.Context, p peer.ID) (network.Stream, error) {
	return n.s.Host.NewStream(network.WithAllowLimitedConn(ctx, "team"), p, teambus.Proto)
}

// SetTeams gives the node the teams of this Mac: their members' peers and their
// registry. The allowed peers become those of the teams, and the bus pushes a
// changed registry to every member.
func (s *Service) SetTeams(teams []teambus.Team) {
	var peers []peer.ID
	for _, t := range teams {
		for _, p := range t.Peers {
			if !slices.Contains(peers, p) {
				peers = append(peers, p)
			}
		}
	}
	s.SetAllowed(peers)
	s.Bus.SetTeams(teams)
}

// sweep closes, once no invitation is open any more, the connections of peers
// that were only let in for pairing: outside the teams, a node keeps nobody.
func (s *Service) sweep(ctx context.Context) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		s.mu.Lock()
		open := s.inviteOpen()
		s.mu.Unlock()
		if open {
			continue
		}
		for _, p := range s.Host.Network().Peers() {
			if !s.Host.Allowed(p) {
				_ = s.Host.Network().ClosePeer(p)
			}
		}
	}
}

// Close stops the bus and the host.
func (s *Service) Close() error {
	s.cancel()
	return s.Host.Close()
}

// isAllowed: a team member, or anyone while an invitation is open (the joining
// machine knows us only by the code or the link, and we do not know it at all:
// SPAKE2 sorts them out). The connection filter is only the first gate: each
// protocol checks again before serving a stream. Pairing needs an open
// invitation, the team bus (teambus.Handle) a peer listed in the item's team.
// Ping is off, identify and hole punching carry no team data.
func (s *Service) isAllowed(p peer.ID) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.allowed[p] || s.inviteOpen()
}

// IsMember says whether the peer is allowed by the daemon (team registry),
// regardless of open invitations.
func (s *Service) IsMember(p peer.ID) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.allowed[p]
}

// inviteOpen (lock held).
func (s *Service) inviteOpen() bool {
	now := time.Now()
	for _, inv := range s.invites {
		if !inv.done && now.Before(inv.expires) {
			return true
		}
	}
	return false
}

// SetAllowed replaces the list of allowed peers. Peers that leave it are
// disconnected.
func (s *Service) SetAllowed(peers []peer.ID) {
	n := make(map[peer.ID]bool, len(peers))
	for _, p := range peers {
		if p != s.ID.ID {
			n[p] = true
		}
	}
	s.mu.Lock()
	old := s.allowed
	s.allowed = n
	s.mu.Unlock()
	for p := range old {
		if !n[p] && !s.Host.IsRelay(p) {
			_ = s.Host.Network().ClosePeer(p)
		}
	}
}

func (s *Service) allowOne(p peer.ID) {
	s.mu.Lock()
	s.allowed[p] = true
	s.mu.Unlock()
}

// Status is what the node says about itself.
type Status struct {
	ID       string        `json:"id"`
	Name     string        `json:"name"`
	Version  string        `json:"version"`
	Protocol int           `json:"protocol"`
	Addrs    []string      `json:"addresses"`
	Relays   []RelayStatus `json:"relays"`
	Peers    []PeerStatus  `json:"peers"`
	Allowed  int           `json:"allowed"`
	Inviting bool          `json:"inviting"` // an invitation is open
	// Open invitations, by nameplate.
	Invitations []string `json:"invitations"`
}

// RelayStatus: a relay from the list, and whether a slot is held on it.
type RelayStatus struct {
	ID       string `json:"id"`
	Reserved bool   `json:"reserved"`
	// LostSince: while no slot is held, since when (Unix milliseconds); members cannot reach this machine through
	// this relay meanwhile.
	LostSince int64 `json:"lost_since,omitempty"`
	// Full addresses (/…/p2p/<id>), in list order: what goes into an invitation link.
	Addrs []string `json:"addresses"`
}

// PeerStatus: a connected allowed peer, direct or through a relay.
type PeerStatus struct {
	ID   string `json:"id"`
	Kind string `json:"kind"`
}

// Status returns the node's status.
func (s *Service) Status() Status {
	st := Status{ID: s.ID.ID.String(), Name: s.Name, Version: version.Node, Protocol: version.Protocol,
		Addrs: s.Host.PublicAddrs(), Relays: []RelayStatus{}, Peers: []PeerStatus{}}
	for _, r := range s.Host.Relays {
		rs := RelayStatus{ID: r.ID.String(), Reserved: s.Host.Reserved(r.ID), Addrs: []string{}}
		if t := s.Host.LostSince(r.ID); !rs.Reserved && !t.IsZero() {
			rs.LostSince = t.UnixMilli()
		}
		for _, a := range r.Addrs {
			rs.Addrs = append(rs.Addrs, a.String()+"/p2p/"+r.ID.String())
		}
		st.Relays = append(st.Relays, rs)
	}
	for _, p := range s.Host.Network().Peers() {
		if s.Host.IsRelay(p) {
			continue
		}
		if k := s.Host.ConnKind(p); k != "" {
			st.Peers = append(st.Peers, PeerStatus{ID: p.String(), Kind: k})
		}
	}
	s.mu.Lock()
	st.Allowed = len(s.allowed)
	st.Invitations = []string{}
	now := time.Now()
	for np, inv := range s.invites {
		if !inv.done && now.Before(inv.expires) {
			st.Invitations = append(st.Invitations, np)
		}
	}
	sort.Strings(st.Invitations)
	st.Inviting = len(st.Invitations) > 0
	s.mu.Unlock()
	return st
}

// Reach opens a connection to an allowed peer and returns its kind (direct or relayed).
func (s *Service) Reach(ctx context.Context, p peer.ID, addrs []ma.Multiaddr) (string, error) {
	if !s.IsMember(p) {
		return "", fmt.Errorf("%s is not an allowed peer", p)
	}
	if err := s.Host.Reach(ctx, p, addrs); err != nil {
		return "", err
	}
	return s.Host.ConnKind(p), nil
}

// Invite opens an invitation and returns its code. Without a nameplate and
// secret, it is an eight-word code to give the joining machine, put on each
// relay. A fixed payload is handed to the newcomer, encrypted, once both sides
// have checked the code. A deferred payload is asked of the daemon on arrival.
// An invitation that reuses an open nameplate replaces it. It is cancelled after
// three wrong codes.
func (s *Service) Invite(ctx context.Context, o Invitation) (pairing.Code, error) {
	var code pairing.Code
	if o.Nameplate != "" || o.Secret != "" {
		if !validNameplate(o.Nameplate) || len(o.Secret) < 16 {
			return code, errors.New("expected a nameplate (4 to 64 characters a-z, 0-9, \"-\") and a secret (at least 16 characters)")
		}
		code = pairing.Code{Nameplate: o.Nameplate, Password: o.Secret}
	} else {
		c, err := pairing.NewCode()
		if err != nil {
			return code, err
		}
		code = c
	}
	duration, ceiling := o.Duration, maxInviteDuration
	if o.Link {
		ceiling = MaxLinkDuration
	}
	if duration <= 0 {
		duration = InviteDuration
	}
	duration = min(duration, ceiling)
	inv := &invite{code: code, payload: o.Payload, deferred: o.Deferred, expires: time.Now().Add(duration), handover: make(chan handover, 1)}
	s.mu.Lock()
	s.cleanup()
	if old := s.invites[code.Nameplate]; old != nil {
		s.finish(old)
	} else if len(s.invites) >= maxInvites {
		s.mu.Unlock()
		return code, fmt.Errorf("too many open invitations (%d)", maxInvites)
	}
	s.invites[code.Nameplate] = inv
	s.mu.Unlock()
	if o.Link {
		return code, nil
	}
	// The nameplate is put before the code is returned: it is not shown before
	// the rendezvous knows it. The rendezvous keeps a nameplate only ten minutes:
	// a longer invitation is found through the link (peer ID) or on the local
	// network.
	var wg sync.WaitGroup
	for _, r := range s.Host.Relays {
		wg.Add(1)
		go func(r peer.ID) {
			defer wg.Done()
			c, cancel := context.WithTimeout(ctx, 20*time.Second)
			defer cancel()
			if err := p2pnet.PutNameplate(c, s.Host, r, code.Nameplate, min(duration, InviteDuration)); err != nil {
				log.Printf("nameplate on relay %s: %v", r.ShortString(), err)
			}
		}(r.ID)
	}
	wg.Wait()
	return code, nil
}

func validNameplate(p string) bool {
	if len(p) < 4 || len(p) > 64 {
		return false
	}
	for _, r := range p {
		if !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '-') {
			return false
		}
	}
	return true
}

// cleanup forgets finished or expired invitations (lock held).
func (s *Service) cleanup() {
	now := time.Now()
	for np, inv := range s.invites {
		if inv.done || now.After(inv.expires) {
			inv.done = true
			delete(s.invites, np)
		}
	}
}

// finish closes an invitation (lock held).
func (s *Service) finish(inv *invite) {
	inv.done = true
	for np, i := range s.invites {
		if i == inv {
			delete(s.invites, np)
		}
	}
}

// Cancel closes the invitation with this nameplate, or all of them if the
// nameplate is empty.
func (s *Service) Cancel(nameplate string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for np, inv := range s.invites {
		if nameplate == "" || np == nameplate {
			s.finish(inv)
		}
	}
}

// NextArrival waits for the next machine that comes in through one of this
// node's invitations.
func (s *Service) NextArrival(ctx context.Context) (Arrival, error) {
	select {
	case a := <-s.arrivals:
		return a, nil
	case <-ctx.Done():
		return Arrival{}, ctx.Err()
	}
}

// Handover gives the payload prepared by the daemon to the machine that arrived
// with this nameplate. A non-empty refusal turns it away with that reason.
func (s *Service) Handover(nameplate string, payload []byte, refusal string) error {
	s.mu.Lock()
	inv := s.pending[nameplate]
	s.mu.Unlock()
	if inv == nil {
		return errors.New("no arrival is waiting for its payload under this nameplate")
	}
	select {
	case inv.handover <- handover{payload: payload, refusal: refusal}:
		return nil
	default:
		return errors.New("payload already handed over")
	}
}

func (s *Service) servePairing(st network.Stream) {
	var inv *invite
	choose := func(nameplate string) (pairing.Code, bool) {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.cleanup()
		inv = s.invites[nameplate]
		if inv == nil {
			return pairing.Code{}, false
		}
		return inv.code, true
	}
	// Single use: the payload leaves only once, even if two machines present the
	// right code at the same time.
	consumed := false // this stream took the invitation
	accept := func(n pairing.Newcomer, received []byte) ([]byte, error) {
		s.mu.Lock()
		if inv.done || inv.used || time.Now().After(inv.expires) {
			s.mu.Unlock()
			return nil, errors.New("invitation already used or expired")
		}
		inv.used, consumed = true, true
		if !inv.deferred {
			s.mu.Unlock()
			return inv.payload, nil
		}
		s.pending[inv.code.Nameplate] = inv
		s.mu.Unlock()
		defer func() {
			s.mu.Lock()
			delete(s.pending, inv.code.Nameplate)
			s.mu.Unlock()
		}()
		select {
		case s.arrivals <- Arrival{Newcomer: n, Nameplate: inv.code.Nameplate, Payload: received, Waiting: true}:
		default:
			return nil, errors.New("the inviting machine's daemon is not responding")
		}
		t := time.NewTimer(pairing.HandoverTimeout)
		defer t.Stop()
		select {
		case h := <-inv.handover:
			if h.refusal != "" {
				return nil, errors.New(h.refusal)
			}
			return h.payload, nil
		case <-t.C:
			return nil, errors.New("the inviting machine did not prepare the entry in time")
		}
	}
	n, err := pairing.Welcome(st, choose, accept)
	if inv == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if inv.done || (inv.used && !consumed) {
		return
	}
	switch {
	case err == nil:
		log.Printf("machine joined: %s (%s)", n.Name, n.ID)
		s.allowed[st.Conn().RemotePeer()] = true
		if !inv.deferred {
			select {
			case s.arrivals <- Arrival{Newcomer: *n, Nameplate: inv.code.Nameplate}:
			default:
			}
		}
		s.finish(inv)
	case consumed:
		// Code verified but handover refused or interrupted: the invitation is used up.
		log.Printf("pairing interrupted after the code was verified: %v", err)
		s.finish(inv)
	case errors.Is(err, pairing.ErrWrongCode):
		inv.failures++
		if inv.failures >= maxAttempts {
			log.Printf("invitation cancelled after %d wrong codes", maxAttempts)
			s.finish(inv)
		}
	}
}

// circuitRelays returns the relays of relayed addresses (/…/p2p/<relay>/p2p-circuit/…).
func circuitRelays(addrs []ma.Multiaddr) []peer.ID {
	var out []peer.ID
	for _, a := range addrs {
		before, _ := ma.SplitFunc(a, func(c ma.Component) bool { return c.Protocol().Code == ma.P_CIRCUIT })
		if len(before) == len(a) {
			continue
		}
		if id, err := peer.IDFromP2PAddr(before); err == nil && !slices.Contains(out, id) {
			out = append(out, id)
		}
	}
	return out
}

// Join brings this machine in with the code given by the inviting machine, and
// returns that machine's ID and the payload it handed over. When the invitation
// link gives the inviting machine's ID (inviter), it is reached directly.
// Otherwise it is looked up by nameplate on each relay, then on the local network.
func (s *Service) Join(ctx context.Context, code pairing.Code, inviter peer.ID, addrs []ma.Multiaddr, payload []byte) (peer.ID, []byte, error) {
	info := pairing.Newcomer{Name: s.Name, System: runtime.GOOS}

	try := func(p peer.ID) ([]byte, error) {
		s.Host.AllowFor(p, InviteDuration)
		defer s.Host.Revoke(p)
		c, cancel := context.WithTimeout(ctx, 2*time.Minute)
		defer cancel()
		st, err := s.Host.NewStream(network.WithAllowLimitedConn(c, "pairing"), p, pairing.Proto)
		if err != nil {
			return nil, err
		}
		received, err := pairing.Join(st, code, info, payload)
		if err != nil {
			return nil, err
		}
		s.allowOne(p)
		return received, nil
	}

	if inviter != "" {
		// The relays named in the link's addresses are not necessarily ours: they
		// are allowed for the time of the pairing.
		for _, r := range circuitRelays(addrs) {
			s.Host.AllowFor(r, InviteDuration)
			defer s.Host.Revoke(r)
		}
		s.Host.AllowFor(inviter, InviteDuration)
		if err := s.Host.Reach(ctx, inviter, addrs); err != nil {
			s.Host.Revoke(inviter)
			return "", nil, fmt.Errorf("inviting machine unreachable: %w", err)
		}
		received, err := try(inviter)
		if err != nil {
			return "", nil, err
		}
		return inviter, received, nil
	}

	// 1. Through the relays: the nameplate gives the inviting machine's ID.
	for _, r := range s.Host.Relays {
		c, cancel := context.WithTimeout(ctx, 20*time.Second)
		if err := s.Host.Connect(c, r); err != nil {
			cancel()
			continue
		}
		p, err := p2pnet.GetNameplate(c, s.Host, r.ID, code.Nameplate)
		cancel()
		if err != nil {
			continue
		}
		s.Host.AllowFor(p, InviteDuration)
		if err := s.Host.Reach(ctx, p, nil); err != nil {
			s.Host.Revoke(p)
			log.Printf("inviting machine unreachable through the relay: %v", err)
			continue
		}
		received, err := try(p)
		if err == nil {
			return p, received, nil
		}
		if errors.Is(err, pairing.ErrWrongCode) {
			return "", nil, err
		}
	}

	// 2. On the local network: mDNS connects the neighbors while the window is open.
	s.Host.AllowAnyFor(neighborWait)
	defer s.Host.RevokeAny()
	deadline := time.Now().Add(neighborWait)
	tried := map[peer.ID]bool{}
	for time.Now().Before(deadline) {
		for _, p := range s.Host.Network().Peers() {
			if tried[p] || s.Host.IsRelay(p) {
				continue
			}
			tried[p] = true
			received, err := try(p)
			if err == nil {
				return p, received, nil
			}
			if errors.Is(err, pairing.ErrWrongCode) {
				return "", nil, err
			}
		}
		select {
		case <-ctx.Done():
			return "", nil, ctx.Err()
		case <-time.After(time.Second):
		}
	}
	return "", nil, fmt.Errorf("no machine is waiting for this code (relays: %d, neighbors tried: %d)", len(s.Host.Relays), len(tried))
}
