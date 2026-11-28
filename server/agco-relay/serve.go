package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(s string) error { *m = append(*m, s); return nil }

// defaultListen: 443 over TCP (raw TCP and secure WebSocket on the same port)
// and over QUIC, to get through networks that only let web traffic out. 4001 is
// the usual libp2p port.
var defaultListen = []string{
	"/ip4/0.0.0.0/tcp/443", "/ip4/0.0.0.0/tcp/443/tls/ws", "/ip4/0.0.0.0/udp/443/quic-v1",
	"/ip6/::/tcp/443", "/ip6/::/tcp/443/tls/ws", "/ip6/::/udp/443/quic-v1",
	"/ip4/0.0.0.0/tcp/4001", "/ip4/0.0.0.0/udp/4001/quic-v1",
	"/ip6/::/tcp/4001", "/ip6/::/udp/4001/quic-v1",
}

// defaultDataDir: systemd's (StateDirectory), else a local directory.
func defaultDataDir() string {
	if d := os.Getenv("STATE_DIRECTORY"); d != "" {
		return strings.Split(d, ":")[0]
	}
	return "agco-relay-data"
}

// cmdID prints the peer ID of an existing identity key. It never creates one, so
// that it can safely check a key before a migration.
func cmdID(args []string) error {
	fs := flag.NewFlagSet("id", flag.ContinueOnError)
	data := fs.String("data", defaultDataDir(), "directory holding the relay identity ("+identityFile+")")
	keyPath := fs.String("key", "", "identity key file (overrides --data)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	path := *keyPath
	if path == "" {
		path = filepath.Join(*data, identityFile)
	}
	k, err := readKey(path)
	if err != nil {
		return err
	}
	id, err := peerIDOf(k)
	if err != nil {
		return err
	}
	fmt.Println(id)
	return nil
}

func cmdServe(args []string) error {
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	var listen, announce multi
	fs.Var(&listen, "listen", "listen multiaddr, repeatable (default: 443 and 4001, TCP, secure WebSocket and QUIC, IPv4 and IPv6)")
	fs.Var(&announce, "announce", "public multiaddr to announce, repeatable (default: derived from --domain)")
	data := fs.String("data", defaultDataDir(), "directory holding the identity and the certificate")
	domain := fs.String("domain", "", "relay name: enables secure WebSocket with a Let's Encrypt certificate")
	allowlist := fs.String("allowlist", "", "file of allowed machines (private relay). Without it, the relay is open")
	duration := fs.Duration("circuit-duration", 0, "maximum duration of a relayed circuit (default: 1h private, 15m open)")
	volume := fs.Int64("circuit-data", 0, "maximum MiB per relayed circuit (default: 2048 private, 64 open)")
	memory := fs.Int64("memory", 256, "MiB of memory allotted to libp2p")
	fds := fs.Int("file-descriptors", 4096, "file descriptors allotted to libp2p")
	stats := fs.Duration("stats-interval", time.Hour, "interval of the stats line in the log")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if len(listen) == 0 {
		listen = defaultListen
	}
	if err := os.MkdirAll(*data, 0o700); err != nil {
		return err
	}
	key, err := loadOrCreateKey(filepath.Join(*data, identityFile))
	if err != nil {
		return err
	}
	c := Config{
		Key: key, Listen: listen, Announce: announce, Domain: *domain,
		ACMEDir: filepath.Join(*data, "acme"),
		Memory:  *memory << 20, FileDescriptors: *fds,
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	reload := make(chan struct{}, 1)
	if *allowlist != "" {
		if c.Allowlist, err = LoadAllowlist(*allowlist); err != nil {
			return fmt.Errorf("allowlist: %w", err)
		}
		c.Limit = PrivateLimit
		hup := make(chan os.Signal, 1)
		signal.Notify(hup, syscall.SIGHUP)
		go func() {
			for range hup {
				select {
				case reload <- struct{}{}:
				default:
				}
			}
		}()
		go c.Allowlist.Watch(ctx, 30*time.Second, reload)
		log.Printf("private relay, machines allowed: %d (%s)", c.Allowlist.Len(), *allowlist)
	} else {
		c.Limit = OpenLimit
		log.Printf("open relay: any machine can hold a slot, within the limits")
	}
	if *duration > 0 {
		c.Limit.Duration = *duration
	}
	if *volume > 0 {
		c.Limit.Data = *volume << 20
	}
	log.Printf("per-circuit limits: %v, %s", c.Limit.Duration, byteSize(c.Limit.Data))

	r, err := New(c)
	if err != nil {
		return err
	}
	defer r.Close()
	r.logAddrs()
	if *domain != "" {
		go func() {
			for attempt := 0; ctx.Err() == nil; attempt++ {
				until, err := r.Certificate(ctx, *domain)
				if err == nil {
					log.Printf("certificate for %s valid until %s", *domain, until.Format("2006-01-02"))
					return
				}
				log.Printf("certificate for %s not obtained yet: %v", *domain, err)
				select {
				case <-ctx.Done():
				case <-time.After(time.Duration(min(1+attempt, 30)) * time.Minute):
				}
			}
		}()
	}
	t := time.NewTicker(*stats)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			log.Printf("shutting down: %s", r.Metrics.Stats(len(r.Host.Network().Peers())))
			return nil
		case <-t.C:
			log.Print(r.Metrics.Stats(len(r.Host.Network().Peers())))
		}
	}
}
