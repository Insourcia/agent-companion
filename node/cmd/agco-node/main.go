// Command agco-node: Agent Companion's peer-to-peer transport. The agcod daemon
// talks to it through its local socket; the commands other than "start" are
// clients of that socket, for testing.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/libp2p/go-libp2p/core/peer"
	ma "github.com/multiformats/go-multiaddr"

	"agentcompanion/node/internal/identity"
	"agentcompanion/node/internal/p2pnet"
	"agentcompanion/node/internal/pairing"
	"agentcompanion/node/internal/paths"
	"agentcompanion/node/internal/service"
	"agentcompanion/node/internal/socket"
	"agentcompanion/node/internal/teambus"
	"agentcompanion/node/internal/version"
)

const usage = `agco-node: Agent Companion's peer-to-peer transport

Usage:
  agco-node start [--name N] [--listen A]... [--no-mdns]   run the node (local socket and network)
  agco-node identity                    print this machine's peer ID
  agco-node version                     print the node and protocol versions

Clients of a running node (testing):
  agco-node status                      addresses, relays, connected peers
  agco-node allow <id>...               replace the list of allowed peers
  agco-node invite [--duration 10m] [--language en|fr]
                                        print an eight-word code and wait for the arrival
  agco-node join [--peer ID] <code>     join with the code of an inviting machine, in any language
  agco-node connect <id> [address]...   reach an allowed peer, say whether direct or relayed
  agco-node queue                       team bus items still waiting for a recipient

The daemon also uses: teams, send, queue, unsend, events, ack (team bus).

Locations: AGCO_NODE_DATA (data directory), AGCO_NODE_SOCKET (local socket).
Started with a pipe on standard input (by the daemon), the node stops when it closes.
Relays: AGCO_NODE_RELAYS (/.../p2p/<id> multiaddrs, comma-separated), else
relays.txt in the data directory (one per line), else the project's own
(relay.agentcompanion.app).
`

var commands = map[string]func([]string) error{
	"start":    cmdStart,
	"identity": cmdIdentity,
	"version":  cmdVersion,
	"status":   cmdStatus,
	"allow":    cmdAllow,
	"invite":   cmdInvite,
	"join":     cmdJoin,
	"connect":  cmdConnect,
	"queue":    cmdQueue,
	"help":     func([]string) error { fmt.Print(usage); return nil },
}

func main() {
	if len(os.Args) < 2 {
		fmt.Print(usage)
		os.Exit(2)
	}
	c, ok := commands[os.Args[1]]
	if !ok {
		fmt.Fprintf(os.Stderr, "unknown command: %s\n\n%s", os.Args[1], usage)
		os.Exit(2)
	}
	if err := c(os.Args[2:]); err != nil {
		fmt.Fprintln(os.Stderr, "agco-node:", err)
		os.Exit(1)
	}
}

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(v string) error { *m = append(*m, v); return nil }

func cmdVersion([]string) error {
	fmt.Printf("agco-node %s, protocol %d\n", version.Node, version.Protocol)
	return nil
}

func cmdIdentity([]string) error {
	d, err := paths.EnsureData()
	if err != nil {
		return err
	}
	id, err := identity.Load(d)
	if err != nil {
		return err
	}
	fmt.Println(id.ID)
	return nil
}

func cmdStart(args []string) error {
	fs := flag.NewFlagSet("start", flag.ContinueOnError)
	name := fs.String("name", "", "name of this machine (default: host name)")
	noMDNS := fs.Bool("no-mdns", os.Getenv("AGCO_NODE_NO_MDNS") != "", "do not look for neighbors on the local network (or AGCO_NODE_NO_MDNS=1)")
	var listen multi
	fs.Var(&listen, "listen", "multiaddr to listen on (repeatable)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	d, err := paths.EnsureData()
	if err != nil {
		return err
	}
	id, err := identity.Load(d)
	if err != nil {
		return err
	}
	sock, err := paths.Socket()
	if err != nil {
		return err
	}
	relays, err := p2pnet.LoadRelays(d)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	watchParent(stop)
	s, err := service.Start(ctx, id, service.Config{Name: *name, Listen: listen, Relays: relays, NoMDNS: *noMDNS, DataDir: d})
	if err != nil {
		return err
	}
	defer s.Close()
	log.Printf("node %s (%s): %d relays, socket %s", id.ID, version.Node, len(relays), sock)
	srv := socket.New()
	register(srv, s)
	return srv.Listen(ctx, sock)
}

// watchParent stops the node when its standard input closes, if it is a pipe:
// the daemon that starts it holds the other end, and its death, even by SIGKILL,
// closes the pipe. No orphan left holding the socket and the identity.
// Started from a terminal (interactive standard input), the node does not read it.
func watchParent(stop func()) {
	fi, err := os.Stdin.Stat()
	if err != nil || fi.Mode()&os.ModeNamedPipe == 0 {
		return
	}
	go func() {
		_, _ = io.Copy(io.Discard, os.Stdin)
		log.Printf("standard input closed: the daemon is gone, stopping the node")
		stop()
	}()
}

// register sets up the methods of the local API.
func register(srv *socket.Server, s *service.Service) {
	srv.Handle("status", func(context.Context, json.RawMessage) (any, error) { return s.Status(), nil })
	srv.Handle("allow", func(_ context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Peers []string `json:"peers"`
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		ids, err := decodePeers(q.Peers)
		if err != nil {
			return nil, err
		}
		s.SetAllowed(ids)
		return map[string]int{"allowed": len(ids)}, nil
	})
	srv.Handle("invite", func(ctx context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Payload []byte `json:"payload"` // base64: handed encrypted to the newcomer
			Seconds int    `json:"seconds"` // lifetime of the invitation (default 600)
			// Invitation link: nameplate and secret kept by the daemon, payload
			// prepared on arrival ("arrival" then "handover").
			Nameplate string `json:"nameplate,omitempty"`
			Secret    string `json:"secret,omitempty"`
			Deferred  bool   `json:"deferred,omitempty"`
			Link      bool   `json:"link,omitempty"`
			// Language of the eight words ("en" by default, "fr"). The joining
			// machine reads the words of every language.
			Language string `json:"language,omitempty"`
		}
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &q); err != nil {
				return nil, err
			}
		}
		lang, err := pairing.ParseLanguage(q.Language)
		if err != nil {
			return nil, err
		}
		code, err := s.Invite(ctx, service.Invitation{Nameplate: q.Nameplate, Secret: q.Secret, Payload: q.Payload,
			Deferred: q.Deferred, Link: q.Link, Duration: time.Duration(q.Seconds) * time.Second})
		if err != nil {
			return nil, err
		}
		out := map[string]string{"nameplate": code.Nameplate, "peer": s.ID.ID.String()}
		if words, ok := code.Words(lang); ok {
			out["code"] = words
		}
		return out, nil
	})
	registerBus(srv, s)
	srv.Handle("arrival", func(ctx context.Context, _ json.RawMessage) (any, error) { return s.NextArrival(ctx) })
	srv.Handle("handover", func(_ context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Nameplate string `json:"nameplate"`
			Payload   []byte `json:"payload"`
			Refusal   string `json:"refusal,omitempty"`
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		if len(q.Payload) == 0 && q.Refusal == "" {
			return nil, errors.New("expected a payload or a refusal")
		}
		return struct{}{}, s.Handover(q.Nameplate, q.Payload, q.Refusal)
	})
	srv.Handle("cancel", func(_ context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Nameplate string `json:"nameplate,omitempty"` // empty: all of them
		}
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &q); err != nil {
				return nil, err
			}
		}
		s.Cancel(q.Nameplate)
		return struct{}{}, nil
	})
	srv.Handle("join", func(ctx context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Code string `json:"code,omitempty"` // eight words
			// Invitation link: nameplate and secret instead of the code.
			Nameplate string   `json:"nameplate,omitempty"`
			Secret    string   `json:"secret,omitempty"`
			Peer      string   `json:"peer,omitempty"`      // the inviting machine's ID, when it comes from a link
			Addresses []string `json:"addresses,omitempty"` // where to reach it (the link's relayed addresses)
			Payload   []byte   `json:"payload,omitempty"`   // handed encrypted to the inviting machine
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		var code pairing.Code
		if q.Code != "" {
			c, err := pairing.ParseCode(q.Code)
			if err != nil {
				return nil, err
			}
			code = c
		} else {
			if q.Nameplate == "" || q.Secret == "" || q.Peer == "" {
				return nil, errors.New("expected a code, or a nameplate, a secret and a peer")
			}
			code = pairing.Code{Nameplate: q.Nameplate, Password: q.Secret}
		}
		var inviter peer.ID
		if q.Peer != "" {
			p, err := peer.Decode(q.Peer)
			if err != nil {
				return nil, fmt.Errorf("peer ID: %w", err)
			}
			inviter = p
		}
		addrs, err := decodeAddrs(q.Addresses)
		if err != nil {
			return nil, err
		}
		p, payload, err := s.Join(ctx, code, inviter, addrs, q.Payload)
		if err != nil {
			return nil, err
		}
		return struct {
			Peer    string `json:"peer"`
			Payload []byte `json:"payload"`
		}{p.String(), payload}, nil
	})
	srv.Handle("connect", func(ctx context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Peer      string   `json:"peer"`
			Addresses []string `json:"addresses,omitempty"`
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		p, err := peer.Decode(q.Peer)
		if err != nil {
			return nil, fmt.Errorf("peer ID: %w", err)
		}
		addrs, err := decodeAddrs(q.Addresses)
		if err != nil {
			return nil, err
		}
		k, err := s.Reach(ctx, p, addrs)
		if err != nil {
			return nil, err
		}
		return map[string]string{"kind": k}, nil
	})
}

func decodeAddrs(ss []string) ([]ma.Multiaddr, error) {
	var out []ma.Multiaddr
	for _, a := range ss {
		m, err := ma.NewMultiaddr(strings.TrimSpace(a))
		if err != nil {
			return nil, fmt.Errorf("address %q: %w", a, err)
		}
		out = append(out, m)
	}
	return out, nil
}

func decodePeers(ss []string) ([]peer.ID, error) {
	out := make([]peer.ID, 0, len(ss))
	for _, x := range ss {
		p, err := peer.Decode(strings.TrimSpace(x))
		if err != nil {
			return nil, fmt.Errorf("peer ID %q: %w", x, err)
		}
		out = append(out, p)
	}
	return out, nil
}

func call(method string, params, out any) error {
	sock, err := paths.Socket()
	if err != nil {
		return err
	}
	return socket.Call(sock, method, params, out)
}

func cmdStatus([]string) error {
	var st service.Status
	if err := call("status", nil, &st); err != nil {
		return err
	}
	fmt.Printf("node %s (%s), %s, protocol %d\n", st.ID, st.Name, st.Version, st.Protocol)
	for _, r := range st.Relays {
		slot := "no slot"
		if r.Reserved {
			slot = "slot held"
		}
		fmt.Printf("relay %s: %s\n", r.ID, slot)
	}
	for _, a := range st.Addrs {
		fmt.Println("address " + a)
	}
	fmt.Printf("allowed peers: %d\n", st.Allowed)
	for _, np := range st.Invitations {
		fmt.Println("open invitation " + np)
	}
	for _, p := range st.Peers {
		fmt.Printf("connected %s: %s\n", p.ID, p.Kind)
	}
	return nil
}

func cmdAllow(args []string) error {
	if _, err := decodePeers(args); err != nil {
		return err
	}
	return call("allow", map[string][]string{"peers": args}, nil)
}

func cmdInvite(args []string) error {
	fs := flag.NewFlagSet("invite", flag.ContinueOnError)
	duration := fs.Duration("duration", service.InviteDuration, "lifetime of the invitation")
	language := fs.String("language", string(environmentLanguage()), "language of the code words: en or fr")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if _, err := pairing.ParseLanguage(*language); err != nil {
		return err
	}
	var r struct{ Code, Peer string }
	if err := call("invite", map[string]any{"seconds": int(duration.Seconds()), "language": *language}, &r); err != nil {
		return err
	}
	fmt.Printf("code: %s\non the other machine:  agco-node join %s\n  or, through the link: agco-node join --peer %s %s\n", r.Code, r.Code, r.Peer, r.Code)
	var a service.Arrival
	if err := call("arrival", nil, &a); err != nil {
		return err
	}
	fmt.Printf("arrived: %s (%s, %s)\n", a.Name, a.ID, a.System)
	return nil
}

// environmentLanguage: the language of the code words when --language is not
// given. AGT_LANG forces it, as for the app, then the locale variables; English
// for any language other than French.
func environmentLanguage() pairing.Language {
	for _, v := range []string{"AGT_LANG", "LC_ALL", "LC_MESSAGES", "LANG"} {
		if tag := os.Getenv(v); tag != "" {
			l, _ := pairing.ParseLanguage(tag)
			return l
		}
	}
	return pairing.English
}

func cmdJoin(args []string) error {
	fs := flag.NewFlagSet("join", flag.ContinueOnError)
	inviter := fs.String("peer", "", "peer ID of the inviting machine (invitation link)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() == 0 {
		return errors.New("missing code")
	}
	var r struct {
		Peer    string
		Payload []byte
	}
	if err := call("join", map[string]string{"code": strings.Join(fs.Args(), " "), "peer": *inviter}, &r); err != nil {
		return err
	}
	fmt.Printf("joined %s (%d bytes handed over)\n", r.Peer, len(r.Payload))
	return nil
}

func cmdConnect(args []string) error {
	if len(args) == 0 {
		return errors.New("missing peer ID")
	}
	var r struct{ Kind string }
	if err := call("connect", map[string]any{"peer": args[0], "addresses": args[1:]}, &r); err != nil {
		return err
	}
	fmt.Println(r.Kind)
	return nil
}

// registerBus sets up the team bus methods: the daemon describes its teams,
// queues sealed items, and reads what comes in (events) until it acknowledges it.
func registerBus(srv *socket.Server, s *service.Service) {
	srv.Handle("teams", func(_ context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Teams []struct {
				ID       string   `json:"id"`
				Peers    []string `json:"peers"`
				Registry []byte   `json:"registry,omitempty"` // base64, opaque
			} `json:"teams"`
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		var teams []teambus.Team
		for _, t := range q.Teams {
			if t.ID == "" {
				return nil, errors.New("team without an id")
			}
			ids, err := decodePeers(t.Peers)
			if err != nil {
				return nil, err
			}
			if len(t.Registry) > teambus.MaxPayload {
				return nil, fmt.Errorf("registry of team %s too large", t.ID)
			}
			teams = append(teams, teambus.Team{ID: t.ID, Peers: ids, Registry: t.Registry})
		}
		s.SetTeams(teams)
		return map[string]int{"teams": len(teams)}, nil
	})
	srv.Handle("send", func(ctx context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			ID      string   `json:"id,omitempty"`
			Team    string   `json:"team"`
			Kind    string   `json:"kind"`
			To      []string `json:"to"`
			Payload []byte   `json:"payload"`
			TTL     int      `json:"ttl_seconds,omitempty"`
			// Wait: milliseconds to wait for the first receipts before answering
			// (the queue keeps going after that).
			Wait int `json:"wait_ms,omitempty"`
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		to, err := decodePeers(q.To)
		if err != nil {
			return nil, err
		}
		started := time.Now()
		o, err := s.Bus.Send(teambus.Item{ID: q.ID, Team: q.Team, Kind: q.Kind, Payload: q.Payload}, to, time.Duration(q.TTL)*time.Second)
		if err != nil {
			return nil, err
		}
		end := time.Now().Add(time.Duration(min(max(q.Wait, 0), 15000)) * time.Millisecond)
		for time.Now().Before(end) {
			st := sendStatus(s, o, started)
			// Stop waiting once every recipient either has the item or failed an
			// attempt made after this send: the answer will not change before the
			// next retry.
			if len(st["pending"].([]string)) == len(st["unreachable"].(map[string]string)) {
				break
			}
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(100 * time.Millisecond):
			}
		}
		return sendStatus(s, o, started), nil
	})
	srv.Handle("queue", func(_ context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Team string `json:"team,omitempty"`
		}
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &q); err != nil {
				return nil, err
			}
		}
		items := s.Bus.Queue(q.Team)
		if items == nil {
			items = []teambus.Outgoing{}
		}
		return map[string]any{"items": items}, nil
	})
	srv.Handle("unsend", func(_ context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			ID string `json:"id"`
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		return map[string]bool{"cancelled": s.Bus.Cancel(q.ID)}, nil
	})
	srv.Handle("events", func(ctx context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Wait int `json:"wait_seconds,omitempty"`
		}
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &q); err != nil {
				return nil, err
			}
		}
		ev := s.Bus.Events(ctx, time.Duration(min(max(q.Wait, 0), 300))*time.Second)
		if ev == nil {
			ev = []teambus.Event{}
		}
		return map[string]any{"events": ev}, nil
	})
	srv.Handle("ack", func(_ context.Context, raw json.RawMessage) (any, error) {
		var q struct {
			Seqs []int64 `json:"seqs"`
		}
		if err := json.Unmarshal(raw, &q); err != nil {
			return nil, err
		}
		return map[string]int{"acknowledged": s.Bus.Ack(q.Seqs)}, nil
	})
}

// sendStatus: who already has the item, who is still waited for, and among
// those, who failed an attempt made since the send (unreachable, with the error):
// a recipient pending without a failure is still being delivered to.
func sendStatus(s *service.Service, o *teambus.Outgoing, since time.Time) map[string]any {
	delivered, pending, unreachable := []string{}, []string{}, map[string]string{}
	cur, ok := s.Bus.Outgoing(o.Item.ID)
	if !ok {
		// Gone from the queue: every recipient has it (or was dropped).
		return map[string]any{"id": o.Item.ID, "delivered": o.To, "pending": pending, "unreachable": unreachable}
	}
	for _, p := range cur.To {
		if _, ok := cur.Delivered[p]; ok {
			delivered = append(delivered, p)
		} else if _, ok := cur.Dropped[p]; !ok {
			pending = append(pending, p)
			if id, err := peer.Decode(p); err == nil {
				if f, ok := s.Bus.LastFailure(id, since); ok {
					unreachable[p] = f.Err
				}
			}
		}
	}
	return map[string]any{"id": o.Item.ID, "delivered": delivered, "pending": pending, "unreachable": unreachable}
}

func cmdQueue([]string) error {
	var r struct {
		Items []teambus.Outgoing `json:"items"`
	}
	if err := call("queue", nil, &r); err != nil {
		return err
	}
	for _, o := range r.Items {
		fmt.Printf("%s %s team %s, %d/%d delivered, expires %s\n", o.Item.ID, o.Item.Kind, o.Item.Team, len(o.Delivered), len(o.To),
			time.UnixMilli(o.Expires).Format(time.RFC3339))
	}
	return nil
}
