package p2pnet

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"time"

	"github.com/libp2p/go-libp2p/core/host"
	"github.com/libp2p/go-libp2p/core/peer"
)

// ProtoRendezvous is the rendezvous for pairing codes, served by the relay
// (server/agco-relay/rendezvous.go): it maps a "nameplate" (the first two words
// of the code) to the peer ID of the inviting machine for the duration of the
// pairing. A nameplate can be read only once.
const ProtoRendezvous = "/agco/rendezvous/1"

// Values of rendezvousRequest.Action.
const (
	actionPut = "put"
	actionGet = "get"
)

// Message format, the same as the relay's: one JSON request per stream, one
// JSON response.
type rendezvousRequest struct {
	Action    string `json:"action"` // actionPut or actionGet
	Nameplate string `json:"nameplate"`
	TTL       int    `json:"ttl,omitempty"` // seconds, between 60 and 600 (the relay clamps it)
}

type rendezvousResponse struct {
	ID    string `json:"id,omitempty"`
	Error string `json:"error,omitempty"`
}

const (
	rendezvousTimeout     = 15 * time.Second
	rendezvousMaxResponse = 1024 // bytes in a response
)

// PutNameplate registers our peer ID under a nameplate on a relay.
func PutNameplate(ctx context.Context, h host.Host, relay peer.ID, nameplate string, ttl time.Duration) error {
	_, err := rendezvous(ctx, h, relay, rendezvousRequest{Action: actionPut, Nameplate: nameplate, TTL: int(ttl.Seconds())})
	return err
}

// GetNameplate returns the peer ID registered under a nameplate.
func GetNameplate(ctx context.Context, h host.Host, relay peer.ID, nameplate string) (peer.ID, error) {
	s, err := rendezvous(ctx, h, relay, rendezvousRequest{Action: actionGet, Nameplate: nameplate})
	if err != nil {
		return "", err
	}
	return peer.Decode(s)
}

func rendezvous(ctx context.Context, h host.Host, relay peer.ID, q rendezvousRequest) (string, error) {
	s, err := h.NewStream(ctx, relay, ProtoRendezvous)
	if err != nil {
		return "", err
	}
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(rendezvousTimeout))
	if err := json.NewEncoder(s).Encode(q); err != nil {
		return "", err
	}
	var r rendezvousResponse
	if err := json.NewDecoder(io.LimitReader(s, rendezvousMaxResponse)).Decode(&r); err != nil {
		return "", err
	}
	if r.Error != "" {
		return "", errors.New(r.Error)
	}
	return r.ID, nil
}
