package main

import (
	"context"
	"crypto/tls"
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/libp2p/go-libp2p"
	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/host"
	rcmgr "github.com/libp2p/go-libp2p/p2p/host/resource-manager"
	"github.com/libp2p/go-libp2p/p2p/net/connmgr"
	relayv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/relay"
	libp2pquic "github.com/libp2p/go-libp2p/p2p/transport/quic"
	"github.com/libp2p/go-libp2p/p2p/transport/tcp"
	"github.com/libp2p/go-libp2p/p2p/transport/websocket"
	ma "github.com/multiformats/go-multiaddr"
	"golang.org/x/crypto/acme/autocert"
)

// Config of the relay.
type Config struct {
	Key      crypto.PrivKey
	Listen   []string // listen multiaddrs
	Announce []string // public multiaddrs to announce (empty: derived from Domain, else the host's own)
	// Domain enables secure WebSocket (/tls/ws) with a Let's Encrypt certificate
	// obtained on port 443 (TLS-ALPN-01 challenge), cached in ACMEDir.
	Domain          string
	ACMEDir         string
	TLS             *tls.Config // replaces Let's Encrypt (tests)
	Allowlist       *Allowlist  // nil: open relay
	Limit           relayv2.RelayLimit
	Memory          int64 // bytes allotted to libp2p
	FileDescriptors int
}

// Default limits of a relayed circuit.
//
//   - Private relay: the allowed machines are the team's, a session of a few
//     hundred MB must get through when the direct connection fails.
//   - Open relay: far more than libp2p's 2 min and 128 KiB, which only cover the
//     upgrade to a direct connection, but not enough to make it a free proxy.
//     The node reopens a circuit when it expires.
var (
	PrivateLimit = relayv2.RelayLimit{Duration: time.Hour, Data: 2 << 30}
	OpenLimit    = relayv2.RelayLimit{Duration: 15 * time.Minute, Data: 64 << 20}
)

func resources(c Config) relayv2.Resources {
	r := relayv2.DefaultResources()
	lim := c.Limit
	r.Limit = &lim
	r.MaxCircuits = 16
	r.MaxReservationsPerPeer = 1
	if c.Allowlist != nil {
		r.MaxReservations = 256
		r.MaxReservationsPerIP = 16
		r.MaxReservationsPerASN = 128
		r.BufferSize = 64 << 10
	} else {
		r.MaxReservations = 2048
		r.MaxReservationsPerIP = 8
		r.MaxReservationsPerASN = 64
		r.BufferSize = 16 << 10
	}
	return r
}

// Relay is a running relay.
type Relay struct {
	Host    host.Host
	Metrics *Metrics
	relay   *relayv2.Relay
	rv      *rendezvous
	acme    *autocert.Manager
}

// New starts the relay.
func New(c Config) (*Relay, error) {
	limits := rcmgr.DefaultLimits
	libp2p.SetDefaultServiceLimits(&limits)
	rm, err := rcmgr.NewResourceManager(rcmgr.NewFixedLimiter(limits.Scale(c.Memory, c.FileDescriptors)))
	if err != nil {
		return nil, fmt.Errorf("resource manager: %w", err)
	}
	cm, err := connmgr.NewConnManager(256, 1024, connmgr.WithGracePeriod(time.Minute))
	if err != nil {
		return nil, err
	}

	r := &Relay{Metrics: &Metrics{}}
	tlsConf := c.TLS
	if tlsConf == nil && c.Domain != "" {
		r.acme = &autocert.Manager{
			Prompt:     autocert.AcceptTOS,
			HostPolicy: autocert.HostWhitelist(c.Domain),
			Cache:      autocert.DirCache(c.ACMEDir),
		}
		tlsConf = r.acme.TLSConfig()
		tlsConf.MinVersion = tls.VersionTLS12
	}
	ws := []any{websocket.WithHandshakeTimeout(10 * time.Second)}
	if tlsConf != nil {
		ws = append(ws, websocket.WithTLSConfig(tlsConf))
	}
	listen := c.Listen
	if tlsConf == nil {
		// Without a certificate, no /tls/ws: keep TCP and QUIC.
		listen = nil
		for _, a := range c.Listen {
			if !strings.Contains(a, "/tls/ws") {
				listen = append(listen, a)
			}
		}
	}

	opts := []libp2p.Option{
		libp2p.Identity(c.Key),
		libp2p.ListenAddrStrings(listen...),
		libp2p.ShareTCPListener(),
		libp2p.Transport(tcp.NewTCPTransport),
		libp2p.Transport(libp2pquic.NewTransport),
		libp2p.Transport(websocket.New, ws...),
		libp2p.ResourceManager(rm),
		libp2p.ConnectionManager(cm),
		libp2p.ForceReachabilityPublic(),
		// The relay itself goes through no relay.
		libp2p.DisableRelay(),
	}
	announce, err := announcedAddrs(c.Announce, c.Domain, listen)
	if err != nil {
		return nil, err
	}
	if len(announce) > 0 {
		opts = append(opts, libp2p.AddrsFactory(func([]ma.Multiaddr) []ma.Multiaddr { return announce }))
	}
	h, err := libp2p.New(opts...)
	if err != nil {
		return nil, err
	}
	ropts := []relayv2.Option{relayv2.WithResources(resources(c)), relayv2.WithMetricsTracer(r.Metrics)}
	if c.Allowlist != nil {
		ropts = append(ropts, relayv2.WithACL(c.Allowlist))
	}
	rel, err := relayv2.New(h, ropts...)
	if err != nil {
		h.Close()
		return nil, err
	}
	r.Host, r.relay, r.rv = h, rel, newRendezvous(c.Allowlist)
	h.SetStreamHandler(ProtoRendezvous, r.rv.serve)
	return r, nil
}

// announcedAddrs returns the given addresses, else the listen addresses with the
// wildcard address replaced by the domain name. Behind a hosting provider's
// address translation, the host only knows its private address.
func announcedAddrs(announce []string, domain string, listen []string) ([]ma.Multiaddr, error) {
	var out []ma.Multiaddr
	if len(announce) == 0 && domain != "" {
		for _, a := range listen {
			switch {
			case strings.HasPrefix(a, "/ip4/0.0.0.0/"):
				announce = append(announce, "/dns4/"+domain+strings.TrimPrefix(a, "/ip4/0.0.0.0"))
			case strings.HasPrefix(a, "/ip6/::/"):
				announce = append(announce, "/dns6/"+domain+strings.TrimPrefix(a, "/ip6/::"))
			}
		}
	}
	for _, a := range announce {
		m, err := ma.NewMultiaddr(a)
		if err != nil {
			return nil, fmt.Errorf("announced address %q: %w", a, err)
		}
		out = append(out, m)
	}
	return out, nil
}

// Certificate obtains or renews the domain's certificate. Let's Encrypt checks
// it on port 443: the call only succeeds once the relay is listening and the
// name points to the machine.
func (r *Relay) Certificate(ctx context.Context, domain string) (time.Time, error) {
	if r.acme == nil {
		return time.Time{}, nil
	}
	if err := ctx.Err(); err != nil {
		return time.Time{}, err
	}
	cert, err := r.acme.GetCertificate(&tls.ClientHelloInfo{ServerName: domain})
	if err != nil {
		return time.Time{}, err
	}
	if cert.Leaf != nil {
		return cert.Leaf.NotAfter, nil
	}
	return time.Time{}, nil
}

// Close stops the relay.
func (r *Relay) Close() {
	r.relay.Close()
	r.Host.Close()
}

// logAddrs logs the peer ID on a line of its own ("relay <peer ID>"), which the
// installer reads to check the identity, then every announced address.
func (r *Relay) logAddrs() {
	log.Printf("relay %s", r.Host.ID())
	for _, a := range r.Host.Addrs() {
		log.Printf("  %s/p2p/%s", a, r.Host.ID())
	}
}
