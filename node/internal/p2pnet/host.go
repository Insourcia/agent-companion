// Package p2pnet is the node's peer-to-peer layer: a libp2p host (QUIC, TCP and
// WebSocket, encrypted and authenticated by peer ID) that accepts only allowed
// peers, finds them on the local network over mDNS and across the internet
// through our relays (circuit v2, then DCUtR to go direct when the router allows it).
//
// The relay itself lives elsewhere (server/agco-relay): the node is only its client.
package p2pnet

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/libp2p/go-libp2p"
	"github.com/libp2p/go-libp2p/core/control"
	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/event"
	"github.com/libp2p/go-libp2p/core/host"
	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/libp2p/go-libp2p/core/peerstore"
	"github.com/libp2p/go-libp2p/p2p/discovery/mdns"
	"github.com/libp2p/go-libp2p/p2p/host/observedaddrs"
	"github.com/libp2p/go-libp2p/p2p/net/swarm"
	"github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/client"
	pbv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/pb"
	"github.com/libp2p/go-libp2p/p2p/protocol/identify"
	ma "github.com/multiformats/go-multiaddr"
)

// MDNSService is the DNS-SD type announced on the local network, in the
// _name._udp form that macOS requires apps to declare (NSBonjourServices) for
// local network access.
const MDNSService = "_agco-node._udp"

// anyPeer is the key of allowances open to any peer (pairing).
const anyPeer peer.ID = "*"

// Allowlist says whether a peer may connect (team member, second Mac of the
// same person).
type Allowlist func(peer.ID) bool

// Kinds of connection to a peer, as returned by ConnKind.
const (
	KindDirect  = "direct"
	KindRelayed = "relayed"
)

// Host is the node's libp2p host.
type Host struct {
	host.Host
	Relays    []peer.AddrInfo
	allowlist Allowlist
	mu        sync.Mutex
	temporary map[peer.ID]time.Time // peers allowed for a while (pairing)
	reserved  map[peer.ID]bool      // relays where a slot is held
	// lostSince: when the slot on a relay was lost (or first refused), while it is not held.
	lostSince map[peer.ID]time.Time
	// renew wakes a relay's reservation loop as soon as the connection to it drops.
	renew map[peer.ID]chan struct{}
}

// relayCheckEvery: how often the reservation loop checks that the connection to
// the relay still holds, between two renewals. The disconnection event normally
// wakes it first; this check covers a missed event.
var relayCheckEvery = time.Minute

// Options of the host.
type Options struct {
	Key    crypto.PrivKey
	Listen []string // multiaddrs; by default QUIC and TCP on a free port, IPv4 and IPv6
	Relays []peer.AddrInfo
	Allow  Allowlist
	NoMDNS bool
}

// New starts the host.
func New(ctx context.Context, o Options) (*Host, error) {
	// By default, libp2p only trusts the public address that other peers report
	// after four distinct observers. With a single relay it is never confirmed,
	// and DCUtR has nothing to offer: everything stays relayed. The observers are
	// our relays and the allowed peers, so one is enough. This is a libp2p
	// package variable, so it applies to the whole process.
	observedaddrs.ActivationThresh = 1

	h := &Host{Relays: o.Relays, allowlist: o.Allow, temporary: map[peer.ID]time.Time{}, reserved: map[peer.ID]bool{},
		lostSince: map[peer.ID]time.Time{}, renew: map[peer.ID]chan struct{}{}}
	listen := o.Listen
	if len(listen) == 0 {
		listen = []string{
			"/ip4/0.0.0.0/udp/0/quic-v1", "/ip6/::/udp/0/quic-v1",
			"/ip4/0.0.0.0/tcp/0", "/ip6/::/tcp/0",
		}
	}
	hh, err := libp2p.New(
		libp2p.Identity(o.Key),
		libp2p.ListenAddrStrings(listen...),
		libp2p.ConnectionGater(&gater{h}),
		libp2p.NATPortMap(),
		libp2p.EnableHolePunching(),
		libp2p.EnableRelay(),
		// Nothing outside the team needs to ping a node: one protocol fewer
		// served to whoever is let in for pairing.
		libp2p.Ping(false),
	)
	if err != nil {
		return nil, err
	}
	h.Host = hh
	for _, r := range o.Relays {
		h.renew[r.ID] = make(chan struct{}, 1)
	}
	if len(o.Relays) > 0 {
		if err := h.watchRelays(ctx); err != nil {
			hh.Close()
			return nil, err
		}
	}
	for _, r := range o.Relays {
		hh.Peerstore().AddAddrs(r.ID, r.Addrs, peerstore.PermanentAddrTTL)
		go h.keepReservation(ctx, r)
	}
	if !o.NoMDNS {
		svc := mdns.NewMdnsService(hh, MDNSService, &neighbor{h: h, ctx: ctx})
		if err := svc.Start(); err != nil {
			log.Printf("mDNS unavailable: %v", err)
		}
	}
	return h, nil
}

// AllowFor lets a peer outside the team in for a while (the time of a pairing).
func (h *Host) AllowFor(p peer.ID, d time.Duration) {
	h.mu.Lock()
	h.temporary[p] = time.Now().Add(d)
	h.mu.Unlock()
}

// AllowAnyFor lets any peer in for d, for pairing: the joining machine does not
// know our peer ID yet, only the code. The PAKE then sorts them out.
func (h *Host) AllowAnyFor(d time.Duration) { h.AllowFor(anyPeer, d) }

// Revoke ends a temporary allowance, as soon as the pairing is over.
func (h *Host) Revoke(p peer.ID) {
	h.mu.Lock()
	delete(h.temporary, p)
	h.mu.Unlock()
}

// RevokeAny ends the allowance for any peer opened by AllowAnyFor.
func (h *Host) RevokeAny() { h.Revoke(anyPeer) }

// Allowed says whether the peer may stay connected: relay, allowed peer, or a
// temporary allowance still running.
func (h *Host) Allowed(p peer.ID) bool { return h.allowed(p) }

func (h *Host) allowed(p peer.ID) bool {
	if h.IsRelay(p) {
		return true
	}
	if h.allowlist != nil && h.allowlist(p) {
		return true
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, k := range []peer.ID{p, anyPeer} {
		if t, ok := h.temporary[k]; ok {
			if time.Now().Before(t) {
				return true
			}
			delete(h.temporary, k)
		}
	}
	return false
}

// IsRelay says whether the peer is one of our relays.
func (h *Host) IsRelay(p peer.ID) bool {
	for _, r := range h.Relays {
		if r.ID == p {
			return true
		}
	}
	return false
}

// Reach opens a connection to a peer: known addresses, then through each relay.
func (h *Host) Reach(ctx context.Context, p peer.ID, addrs []ma.Multiaddr) error {
	if h.IsConnected(p) {
		return nil
	}
	// An explicit request overrides the backoff imposed after a failure (the peer
	// may have just allowed us).
	if sw, ok := h.Network().(*swarm.Swarm); ok {
		sw.Backoff().Clear(p)
	}
	if len(addrs) > 0 {
		h.Peerstore().AddAddrs(p, addrs, time.Hour)
	}
	for _, r := range h.Relays {
		circ, err := ma.NewMultiaddr("/p2p/" + r.ID.String() + "/p2p-circuit")
		if err != nil {
			continue
		}
		var base []ma.Multiaddr
		for _, a := range r.Addrs {
			base = append(base, a.Encapsulate(circ))
		}
		h.Peerstore().AddAddrs(p, base, time.Hour)
	}
	c, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := h.Connect(network.WithAllowLimitedConn(c, "node"), peer.AddrInfo{ID: p}); err != nil {
		return err
	}
	return h.confirmAccepted(c, p)
}

// confirmAccepted waits for identify to finish on the connections to the peer.
// A peer that does not allow us closes the connection after the encrypted
// handshake: on our side Connect succeeded, only what follows shows the refusal.
func (h *Host) confirmAccepted(ctx context.Context, p peer.ID) error {
	ids, ok := h.Host.(interface{ IDService() identify.IDService })
	for _, c := range h.Network().ConnsToPeer(p) {
		if ok {
			select {
			case <-ids.IDService().IdentifyWait(c):
			case <-ctx.Done():
				return ctx.Err()
			}
		}
		if !c.IsClosed() {
			return nil
		}
	}
	return errors.New("connection refused by the peer: it does not allow us")
}

// keepReservation holds a slot on the relay, renewed before it expires: this is
// what makes the machine reachable behind a home router. We always reserve,
// without waiting for AutoNAT to judge the machine private: a machine directly
// reachable one day (hotel Wi-Fi) is not the next.
//
// The relay forgets the slot as soon as the connection to it drops (network
// outage, sleep, a router that resets idle connections), long before the slot's
// expiry. So the loop does not sleep until the renewal: it wakes up when the
// connection drops (watchRelays), and checks it every relayCheckEvery anyway.
func (h *Host) keepReservation(ctx context.Context, r peer.AddrInfo) {
	wait := time.Duration(0)
	reported := false
	var renewAt time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		case <-h.renew[r.ID]:
		}
		if h.Reserved(r.ID) {
			if h.Network().Connectedness(r.ID) == network.Connected && time.Now().Before(renewAt) {
				wait = min(time.Until(renewAt), relayCheckEvery)
				continue
			}
			if h.Network().Connectedness(r.ID) != network.Connected {
				h.setReserved(r.ID, false)
				if ctx.Err() == nil {
					log.Printf("relay %s: connection lost, reserving the slot again", r.ID.ShortString())
					reported = true
				}
			}
		}
		c, cancel := context.WithTimeout(ctx, 20*time.Second)
		err := h.Connect(c, r)
		var res *client.Reservation
		if err == nil {
			res, err = client.Reserve(c, h.Host, r)
		}
		cancel()
		if err != nil {
			h.setReserved(r.ID, false)
			wait = 30 * time.Second
			if refusedByRelay(err) {
				// A private relay that does not know this machine: retrying every
				// 30 s would change nothing, so retry only now and then.
				wait = 10 * time.Minute
			}
			if !reported && ctx.Err() == nil {
				if refusedByRelay(err) {
					log.Printf("relay %s: slot refused (%v); on a private relay, add %s to its access list", r.ID.ShortString(), err, h.ID())
				} else {
					log.Printf("relay %s unreachable: %v", r.ID.ShortString(), err)
				}
				reported = true
			}
			continue
		}
		if reported {
			log.Printf("relay %s reachable again", r.ID.ShortString())
			reported = false
		}
		h.setReserved(r.ID, true)
		renewAt = res.Expiration.Add(-2 * time.Minute)
		if time.Until(renewAt) < 30*time.Second {
			renewAt = time.Now().Add(30 * time.Second)
		}
		wait = min(time.Until(renewAt), relayCheckEvery)
	}
}

// watchRelays wakes a relay's reservation loop as soon as the last connection
// to that relay closes.
func (h *Host) watchRelays(ctx context.Context) error {
	sub, err := h.EventBus().Subscribe(new(event.EvtPeerConnectednessChanged))
	if err != nil {
		return fmt.Errorf("relay watch: %w", err)
	}
	go func() {
		defer sub.Close()
		for {
			select {
			case <-ctx.Done():
				return
			case e, ok := <-sub.Out():
				if !ok {
					return
				}
				ev := e.(event.EvtPeerConnectednessChanged)
				if ev.Connectedness == network.Connected {
					continue
				}
				if ch, ok := h.renew[ev.Peer]; ok {
					select {
					case ch <- struct{}{}:
					default:
					}
				}
			}
		}
	}()
	return nil
}

func refusedByRelay(err error) bool {
	var re client.ReservationError
	if !errors.As(err, &re) {
		return false
	}
	return re.Status == pbv2.Status_PERMISSION_DENIED || re.Status == pbv2.Status_RESERVATION_REFUSED
}

func (h *Host) setReserved(r peer.ID, ok bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if ok {
		delete(h.lostSince, r)
	} else if _, already := h.lostSince[r]; !already {
		h.lostSince[r] = time.Now()
	}
	h.reserved[r] = ok
}

// LostSince says since when no slot is held on this relay (zero while one is).
func (h *Host) LostSince(r peer.ID) time.Time {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.lostSince[r]
}

// Reserved says whether a slot is held on this relay.
func (h *Host) Reserved(r peer.ID) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.reserved[r]
}

// PublicAddrs returns the addresses to give other peers (direct and relayed).
func (h *Host) PublicAddrs() []string {
	var out []string
	for _, a := range h.Addrs() {
		s := a.String()
		if strings.HasPrefix(s, "/ip4/127.") || strings.HasPrefix(s, "/ip6/::1/") {
			continue
		}
		out = append(out, s)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, r := range h.Relays {
		if !h.reserved[r.ID] {
			continue
		}
		for _, a := range r.Addrs {
			out = append(out, a.String()+"/p2p/"+r.ID.String()+"/p2p-circuit")
		}
	}
	return out
}

type gater struct{ h *Host }

func (g *gater) InterceptPeerDial(peer.ID) bool               { return true }
func (g *gater) InterceptAddrDial(peer.ID, ma.Multiaddr) bool { return true }
func (g *gater) InterceptAccept(network.ConnMultiaddrs) bool  { return true }
func (g *gater) InterceptSecured(_ network.Direction, p peer.ID, _ network.ConnMultiaddrs) bool {
	return g.h.allowed(p)
}
func (g *gater) InterceptUpgraded(network.Conn) (bool, control.DisconnectReason) { return true, 0 }

type neighbor struct {
	h   *Host
	ctx context.Context
}

func (n *neighbor) HandlePeerFound(ai peer.AddrInfo) {
	if ai.ID == n.h.ID() || !n.h.allowed(ai.ID) {
		return
	}
	c, cancel := context.WithTimeout(n.ctx, 10*time.Second)
	defer cancel()
	_ = n.h.Connect(c, ai)
}

// LoadRelays reads the relay list: AGCO_NODE_RELAYS (comma-separated), else the
// relays.txt file in the data directory (one /p2p/... multiaddr per line), else
// the default relays built into the node. Addresses of the same relay (TCP,
// WebSocket, QUIC) are grouped under its ID.
func LoadRelays(dir string) ([]peer.AddrInfo, error) {
	var lines []string
	if e := os.Getenv("AGCO_NODE_RELAYS"); e != "" {
		lines = strings.Split(e, ",")
	} else if b, err := os.ReadFile(filepath.Join(dir, "relays.txt")); err == nil {
		lines = strings.Split(string(b), "\n")
	} else {
		lines = DefaultRelays
	}
	var out []peer.AddrInfo
	byID := map[peer.ID]int{}
	for _, l := range lines {
		l = strings.TrimSpace(l)
		if l == "" || strings.HasPrefix(l, "#") {
			continue
		}
		a, err := ma.NewMultiaddr(l)
		if err != nil {
			return nil, fmt.Errorf("relay %q: %w", l, err)
		}
		ai, err := peer.AddrInfoFromP2pAddr(a)
		if err != nil {
			return nil, fmt.Errorf("relay %q: %w", l, err)
		}
		if i, ok := byID[ai.ID]; ok {
			out[i].Addrs = append(out[i].Addrs, ai.Addrs...)
			continue
		}
		byID[ai.ID] = len(out)
		out = append(out, *ai)
	}
	return out, nil
}

// DefaultRelays are the relays hosted by the project (server/agco-relay,
// deploy/relay): QUIC first, secure WebSocket on 443 for networks that only let
// web traffic out, and the usual libp2p port.
//
// Raw TCP on 443 is left out on purpose. The swarm drops a /ws or /wss address
// when a /tcp address shares its IP and port, so listing both meant the
// WebSocket was never dialled. Networks that only let web traffic out cut raw
// TCP on 443 (measured on 2026-12-17), so the relay was unreachable there. AGCO_NODE_RELAYS or relays.txt replace them (app settings,
// a company's own relay).
var DefaultRelays = relayAddrs("relay.agentcompanion.app", "12D3KooWHriTZsJadiPQKTRfWZuMMMHSJ1w65dk6M1kTR7yB9wW5")

func relayAddrs(name, id string) []string {
	var out []string
	for _, family := range []string{"dns4", "dns6"} {
		for _, t := range []string{"udp/443/quic-v1", "tcp/443/tls/ws", "udp/4001/quic-v1", "tcp/4001"} {
			out = append(out, "/"+family+"/"+name+"/"+t+"/p2p/"+id)
		}
	}
	return out
}

// IsConnected says whether a connection exists with the peer, direct or through
// a relay (libp2p files relayed connections separately, as "Limited").
func (h *Host) IsConnected(p peer.ID) bool {
	c := h.Network().Connectedness(p)
	return c == network.Connected || c == network.Limited
}

// ConnKind returns KindDirect if a direct connection exists with the peer,
// KindRelayed if there are only relayed connections, and an empty string otherwise.
func (h *Host) ConnKind(p peer.ID) string {
	k := ""
	for _, c := range h.Network().ConnsToPeer(p) {
		if !c.Stat().Limited {
			return KindDirect
		}
		k = KindRelayed
	}
	return k
}
