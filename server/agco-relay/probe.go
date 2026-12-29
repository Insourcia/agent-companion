package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/libp2p/go-libp2p"
	"github.com/libp2p/go-libp2p/core/crypto"
	"github.com/libp2p/go-libp2p/core/host"
	"github.com/libp2p/go-libp2p/core/network"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/libp2p/go-libp2p/core/peerstore"
	"github.com/libp2p/go-libp2p/p2p/host/observedaddrs"
	"github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/client"
	ma "github.com/multiformats/go-multiaddr"
	manet "github.com/multiformats/go-multiaddr/net"
)

// protoProbe echoes back what it receives: enough to measure the round trip.
const protoProbe = "/agco/probe/1"

func cmdProbe(args []string) error {
	if len(args) == 0 {
		return errors.New(`"listen" or "dial" expected`)
	}
	fs := flag.NewFlagSet("probe "+args[0], flag.ContinueOnError)
	relay := fs.String("relay", "", "full relay address, /…/p2p/<peer ID> (required)")
	keyPath := fs.String("key", "", "identity key of this machine (default: in the user config directory)")
	directWait := fs.Duration("direct-wait", 45*time.Second, "dial: time allowed for the upgrade to a direct connection")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if *relay == "" {
		return errors.New("--relay missing")
	}
	ra, err := ma.NewMultiaddr(*relay)
	if err != nil {
		return fmt.Errorf("relay address: %w", err)
	}
	ri, err := peer.AddrInfoFromP2pAddr(ra)
	if err != nil {
		return fmt.Errorf("relay address (missing /p2p/<peer ID>?): %w", err)
	}
	if *keyPath == "" {
		d, err := os.UserConfigDir()
		if err != nil {
			return err
		}
		*keyPath = filepath.Join(d, "agco-relay", "probe.key")
	}
	k, err := loadOrCreateKey(*keyPath)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	h, err := probeHost(k)
	if err != nil {
		return err
	}
	defer h.Close()
	h.Peerstore().AddAddrs(ri.ID, ri.Addrs, peerstore.PermanentAddrTTL)
	fmt.Printf("this machine: %s\n", h.ID())

	switch args[0] {
	case "listen":
		return probeListen(ctx, h, *ri)
	case "dial":
		if fs.NArg() != 1 {
			return errors.New("peer ID of the waiting machine missing")
		}
		target, err := peer.Decode(fs.Arg(0))
		if err != nil {
			return fmt.Errorf("peer ID: %w", err)
		}
		return probeDial(ctx, h, *ri, target, *directWait)
	}
	return fmt.Errorf(`%q: "listen" or "dial" expected`, args[0])
}

func probeHost(k crypto.PrivKey) (host.Host, error) {
	// By default, a public address reported by other peers only counts after four
	// distinct observers. With a single relay, the Mac never confirms it and DCUtR
	// has nothing to offer: everything stays relayed. The relay is ours, its
	// observation is enough (the node does the same).
	observedaddrs.ActivationThresh = 1
	h, err := libp2p.New(
		libp2p.Identity(k),
		libp2p.ListenAddrStrings("/ip4/0.0.0.0/udp/0/quic-v1", "/ip6/::/udp/0/quic-v1", "/ip4/0.0.0.0/tcp/0", "/ip6/::/tcp/0"),
		libp2p.NATPortMap(),
		libp2p.EnableHolePunching(),
		libp2p.EnableRelay(),
	)
	if err != nil {
		return nil, err
	}
	h.SetStreamHandler(protoProbe, func(s network.Stream) {
		defer s.Close()
		_ = s.SetDeadline(time.Now().Add(30 * time.Second))
		_, _ = io.Copy(s, io.LimitReader(s, 1<<16))
	})
	h.Network().Notify(&network.NotifyBundle{ConnectedF: func(_ network.Network, c network.Conn) {
		if c.Stat().Direction != network.DirInbound {
			return
		}
		fmt.Printf("%s  inbound connection from %s: %s\n", time.Now().Format("15:04:05"), c.RemotePeer().ShortString(), connKind(c))
	}})
	return h, nil
}

func connKind(c network.Conn) string {
	if c.Stat().Limited {
		return "relayed (" + c.RemoteMultiaddr().String() + ")"
	}
	return "direct (" + c.RemoteMultiaddr().String() + ")"
}

func probeListen(ctx context.Context, h host.Host, ri peer.AddrInfo) error {
	c, cancel := context.WithTimeout(ctx, 30*time.Second)
	err := h.Connect(c, ri)
	cancel()
	if err != nil {
		return fmt.Errorf("relay unreachable: %w", err)
	}
	fmt.Printf("relay reached: %s\n", remoteAddr(h, ri.ID))
	for {
		c, cancel := context.WithTimeout(ctx, 30*time.Second)
		res, err := client.Reserve(c, h, ri)
		cancel()
		if err != nil {
			var re client.ReservationError
			if errors.As(err, &re) {
				return fmt.Errorf("the relay refuses the reservation (%v): on a private relay, add %s to its allowlist", re.Status, h.ID())
			}
			return fmt.Errorf("reservation: %w", err)
		}
		fmt.Printf("slot held until %s. On the other machine:\n\n  agco-relay probe dial --relay %s/p2p/%s %s\n\n",
			res.Expiration.Format("15:04"), ri.Addrs[0], ri.ID, h.ID())
		printPublicAddrs(h)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(time.Until(res.Expiration) - 2*time.Minute):
		}
	}
}

// printPublicAddrs says what DCUtR can offer the other machine: the public
// addresses learned from the relay (or opened on the router through UPnP).
func printPublicAddrs(h host.Host) {
	time.Sleep(2 * time.Second)
	var pub []string
	for _, a := range h.Addrs() {
		if manet.IsPublicAddr(a) {
			pub = append(pub, a.String())
		}
	}
	if len(pub) == 0 {
		fmt.Println("no known public address: the direct upgrade will have nothing to offer")
		return
	}
	fmt.Println("public addresses of this machine:")
	for _, a := range pub {
		fmt.Println("  " + a)
	}
}

func remoteAddr(h host.Host, p peer.ID) string {
	for _, c := range h.Network().ConnsToPeer(p) {
		return c.RemoteMultiaddr().String()
	}
	return "?"
}

func probeDial(ctx context.Context, h host.Host, ri peer.AddrInfo, target peer.ID, directWait time.Duration) error {
	c, cancel := context.WithTimeout(ctx, 30*time.Second)
	err := h.Connect(c, ri)
	cancel()
	if err != nil {
		return fmt.Errorf("relay unreachable: %w", err)
	}
	fmt.Printf("relay reached: %s\n", remoteAddr(h, ri.ID))
	var circuits []ma.Multiaddr
	for _, a := range ri.Addrs {
		circ, err := ma.NewMultiaddr("/p2p/" + ri.ID.String() + "/p2p-circuit")
		if err != nil {
			return err
		}
		circuits = append(circuits, a.Encapsulate(circ))
	}
	h.Peerstore().AddAddrs(target, circuits, time.Hour)
	start := time.Now()
	c, cancel = context.WithTimeout(ctx, 30*time.Second)
	err = h.Connect(network.WithAllowLimitedConn(c, "probe"), peer.AddrInfo{ID: target})
	cancel()
	if err != nil {
		return fmt.Errorf("machine unreachable through the relay: %w", err)
	}
	fmt.Printf("reached in %v through the relay\n", time.Since(start).Round(time.Millisecond))
	printPublicAddrs(h)
	if d, err := roundTrip(network.WithAllowLimitedConn(ctx, "probe"), h, target); err != nil {
		return fmt.Errorf("relayed exchange: %w", err)
	} else {
		fmt.Printf("relayed round trip: %v\n", d.Round(time.Millisecond))
	}
	fmt.Printf("waiting for the direct upgrade (%v at most)…\n", directWait)
	deadline := time.Now().Add(directWait)
	for time.Now().Before(deadline) && ctx.Err() == nil {
		for _, cx := range h.Network().ConnsToPeer(target) {
			if cx.Stat().Limited {
				continue
			}
			fmt.Printf("direct connection after %v: %s\n", time.Since(start).Round(time.Millisecond), cx.RemoteMultiaddr())
			if d, err := roundTrip(ctx, h, target); err == nil {
				fmt.Printf("direct round trip: %v\n", d.Round(time.Millisecond))
			}
			fmt.Println("result: DIRECT")
			return nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	if d, err := roundTrip(network.WithAllowLimitedConn(ctx, "probe"), h, target); err == nil {
		fmt.Printf("relayed round trip: %v\n", d.Round(time.Millisecond))
	}
	fmt.Println("result: RELAYED (the direct upgrade did not succeed, traffic still gets through)")
	return nil
}

func roundTrip(ctx context.Context, h host.Host, p peer.ID) (time.Duration, error) {
	c, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	s, err := h.NewStream(c, p, protoProbe)
	if err != nil {
		return 0, err
	}
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(15 * time.Second))
	sent := make([]byte, 32)
	_, _ = rand.Read(sent)
	start := time.Now()
	if _, err := s.Write(sent); err != nil {
		return 0, err
	}
	if err := s.CloseWrite(); err != nil {
		return 0, err
	}
	back, err := io.ReadAll(io.LimitReader(s, 64))
	if err != nil {
		return 0, err
	}
	if !bytes.Equal(back, sent) {
		return 0, errors.New("altered response")
	}
	return time.Since(start), nil
}
