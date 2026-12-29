package main

import (
	"encoding/json"
	"io"
	"net"
	"sync"
	"time"

	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	ma "github.com/multiformats/go-multiaddr"
	manet "github.com/multiformats/go-multiaddr/net"
)

// ProtoRendezvous is the rendezvous for pairing codes: it maps a "nameplate"
// (the first two words of the code) to the peer ID of the inviting machine, for
// the duration of the pairing. Same protocol as node/internal/p2pnet.
//
// One JSON request per stream, one JSON response:
//
//	{"action":"put","nameplate":"moon-red","ttl":120} -> {"id":"12D3KooW…"}
//	{"action":"get","nameplate":"moon-red"}           -> {"id":"12D3KooW…"}
//	                                                  or {"error":"unknown nameplate"}
const ProtoRendezvous = "/agco/rendezvous/1"

// Values of rendezvousRequest.Action.
const (
	actionPut = "put"
	actionGet = "get"
)

const (
	rvMaxNameplates   = 10000 // pending nameplates, all peers together
	rvPerPeer         = 4     // pending nameplates for a single peer
	rvPerMinute       = 30    // requests per minute and per IP address (IPv6: per /64)
	rvMaxRequest      = 1024  // bytes in a request
	rvMaxNameplateLen = 64    // characters in a nameplate
	rvMinTTL          = 60
	rvMaxTTL          = 600
	rvStreamTimeout   = 15 * time.Second
	rvTrackAddress    = 2 * time.Minute
)

type nameplate struct {
	ID      peer.ID
	Expires time.Time
}

type window struct {
	start time.Time
	n     int
}

type rendezvous struct {
	allow      *Allowlist // nil: open relay, any peer puts a nameplate
	mu         sync.Mutex
	nameplates map[string]nameplate
	rate       map[string]*window
}

func newRendezvous(allow *Allowlist) *rendezvous {
	return &rendezvous{allow: allow, nameplates: map[string]nameplate{}, rate: map[string]*window{}}
}

type rendezvousRequest struct {
	Action    string `json:"action"` // actionPut or actionGet
	Nameplate string `json:"nameplate"`
	TTL       int    `json:"ttl,omitempty"` // seconds, clamped to [60, 600]
}

type rendezvousResponse struct {
	ID    string `json:"id,omitempty"`
	Error string `json:"error,omitempty"`
}

// Error messages sent to the client.
const (
	errRateLimited      = "too many requests, retry in a minute"
	errInvalidNameplate = "invalid nameplate"
	errNotAllowed       = "machine not allowed on this relay"
	errTaken            = "nameplate already taken"
	errFull             = "rendezvous full"
	errPerPeer          = "too many pending nameplates for this machine"
	errUnknownNameplate = "unknown nameplate"
	errUnknownAction    = "unknown action"
)

func (rv *rendezvous) serve(s network.Stream) {
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(rvStreamTimeout))
	var q rendezvousRequest
	if err := json.NewDecoder(io.LimitReader(s, rvMaxRequest)).Decode(&q); err != nil {
		_ = s.Reset()
		return
	}
	r := rv.handle(s.Conn().RemotePeer(), rateKey(s.Conn().RemoteMultiaddr()), q, time.Now())
	_ = json.NewEncoder(s).Encode(r)
}

// rateKey groups requests by IP address, and by /64 for IPv6: changing peer ID
// costs nothing, changing address does.
func rateKey(a ma.Multiaddr) string {
	ip, err := manet.ToIP(a)
	if err != nil {
		return a.String()
	}
	if ip.To4() == nil {
		return ip.Mask(net.CIDRMask(64, 128)).String()
	}
	return ip.String()
}

func (rv *rendezvous) handle(p peer.ID, origin string, q rendezvousRequest, now time.Time) rendezvousResponse {
	rv.mu.Lock()
	defer rv.mu.Unlock()
	for k, np := range rv.nameplates {
		if now.After(np.Expires) {
			delete(rv.nameplates, k)
		}
	}
	for k, w := range rv.rate {
		if now.Sub(w.start) > rvTrackAddress {
			delete(rv.rate, k)
		}
	}
	w := rv.rate[origin]
	if w == nil || now.Sub(w.start) >= time.Minute {
		w = &window{start: now}
		rv.rate[origin] = w
	}
	w.n++
	if w.n > rvPerMinute {
		return rendezvousResponse{Error: errRateLimited}
	}
	if q.Nameplate == "" || len(q.Nameplate) > rvMaxNameplateLen {
		return rendezvousResponse{Error: errInvalidNameplate}
	}
	switch q.Action {
	case actionPut:
		if rv.allow != nil && !rv.allow.Contains(p) {
			return rendezvousResponse{Error: errNotAllowed}
		}
		if np, ok := rv.nameplates[q.Nameplate]; ok && np.ID != p {
			return rendezvousResponse{Error: errTaken}
		}
		if _, ok := rv.nameplates[q.Nameplate]; !ok {
			if len(rv.nameplates) >= rvMaxNameplates {
				return rendezvousResponse{Error: errFull}
			}
			n := 0
			for _, np := range rv.nameplates {
				if np.ID == p {
					n++
				}
			}
			if n >= rvPerPeer {
				return rendezvousResponse{Error: errPerPeer}
			}
		}
		ttl := time.Duration(min(max(q.TTL, rvMinTTL), rvMaxTTL)) * time.Second
		rv.nameplates[q.Nameplate] = nameplate{ID: p, Expires: now.Add(ttl)}
		return rendezvousResponse{ID: p.String()}
	case actionGet:
		np, ok := rv.nameplates[q.Nameplate]
		if !ok {
			return rendezvousResponse{Error: errUnknownNameplate}
		}
		delete(rv.nameplates, q.Nameplate) // read once: a nameplate cannot be guessed twice
		return rendezvousResponse{ID: np.ID.String()}
	default:
		return rendezvousResponse{Error: errUnknownAction}
	}
}
