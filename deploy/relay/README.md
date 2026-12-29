# Peer-to-peer relay: `agco-relay`

The relay connects two Macs when neither can reach the other directly. It holds a slot for them (a libp2p
circuit v2 reservation) and relays their traffic, end-to-end encrypted, while DCUtR attempts a direct
connection. It is also the rendezvous point for pairing codes. It keeps nothing: no account, no message, no
database.

The source is in [`server/agco-relay`](../../server/agco-relay). It builds to a single static binary with no
runtime dependency.

- [What the relay sees](#what-the-relay-sees)
- [Modes](#modes)
- [Ports](#ports)
- [Host hardening](#host-hardening)
- [Install or update](#install-or-update)
- [Allow a machine](#allow-a-machine)
- [Verify](#verify)
- [Backup and restore](#backup-and-restore)
- [Rendezvous protocol](#rendezvous-protocol)

## What the relay sees

- It sees peer IDs, IP addresses, and the time and volume of exchanges.
- It does not see content: every exchange is encrypted between the two Macs (Noise or TLS 1.3), and the relay
  only forwards bytes.
- It logs no identifier: only an hourly stats line (slots held, circuits, bytes relayed, connected peers).

## Modes

| | Private (`--allowlist FILE`) | Open (no `--allowlist`) |
|---|---|---|
| Who holds a slot | Only machines on the list | Any machine |
| Who can open a circuit | Anyone, to a listed machine | Anyone |
| Who puts a rendezvous nameplate | Only machines on the list | Any machine |
| Circuit limits | 1 h and 2 GiB | 15 min and 64 MiB (the node reopens one when it expires) |
| Slots per IP address / per network (ASN) | 16 / 128 | 8 / 64 |
| Use | Closed testing | Current deployment, public release |

**Private** was used during closed testing. Since only listed machines hold a slot, only they can be reached through the
relay. Anyone can open a circuit to them: this is what lets a new, still unknown Mac join with a code. The node
that receives the circuit admits only its fleet or a pairing in progress, so a stranger gets no further than
the handshake.

**Open** is the current mode (since 2026-11-28) and the one of the public release. Any machine holds a slot, and the limits above are what protect the relay. A new user installs the app, follows an invitation link, and needs no step on the relay.

In both modes: libp2p memory is capped (256 MiB by default), the rendezvous accepts 30 requests per minute and
per address (per /64 for IPv6), 4 pending nameplates per machine, and a nameplate can be read only once.

### Options

`agco-relay serve -h` lists them all.

| Option | Default | Meaning |
|---|---|---|
| `--allowlist FILE` | none (open relay) | Machines allowed on a private relay, one peer ID per line |
| `--domain NAME` | none | Relay name: enables secure WebSocket with a Let's Encrypt certificate |
| `--listen MULTIADDR` | 443 and 4001, see [Ports](#ports) | Listen address, repeatable |
| `--announce MULTIADDR` | derived from `--domain` | Public address to announce, repeatable |
| `--data DIR` | `$STATE_DIRECTORY` under systemd | Identity key and certificate cache |
| `--circuit-duration`, `--circuit-data` | per mode, see above | Per-circuit limits (duration, MiB) |
| `--memory`, `--file-descriptors` | 256 MiB, 4096 | Resources allotted to libp2p |
| `--stats-interval` | 1h | Interval of the stats line in the log |

## Ports

| Port | Use |
|---|---|
| 443 TCP | libp2p raw TCP and secure WebSocket (`/tls/ws`) on the same port, for networks that only let web traffic out |
| 443 UDP | QUIC |
| 4001 TCP and UDP | the usual libp2p port |

Secure WebSocket requires `--domain`: the relay then obtains its Let's Encrypt certificate on port 443
(TLS-ALPN-01 challenge) and renews it on its own. The name must point to the machine before the first start,
and the DNS record must not go through the Cloudflare proxy (grey cloud, DNS only), which carries neither QUIC
nor libp2p.

### Without a domain name, or behind address translation

The relay announces to the Macs the addresses it listens on. When the machine does not have its public address
on an interface (a container behind NAT, a cloud VM with an attached public IP), tell it which one to
announce, once per port and protocol. Without `--domain` there is no secure WebSocket: raw TCP and QUIC are
enough. Example from the temporary relay of 2026-11-28, in a container whose host forwards 443 and 4001 to it:

```sh
AGCO_RELAY_OPTIONS="--allowlist /etc/agco-relay/allowlist.txt \
  --listen /ip4/0.0.0.0/tcp/443 --listen /ip4/0.0.0.0/udp/443/quic-v1 \
  --listen /ip4/0.0.0.0/tcp/4001 --listen /ip4/0.0.0.0/udp/4001/quic-v1 \
  --announce /ip4/<public address>/tcp/443 --announce /ip4/<public address>/udp/443/quic-v1 \
  --announce /ip4/<public address>/tcp/4001 --announce /ip4/<public address>/udp/4001/quic-v1"
```

Without `--announce`, the relay still holds slots, but the relayed addresses it hands to the Macs carry its
private address, and nobody reaches it through them.

## Host hardening

In layers, each one enough to block what the previous one would let through:

1. **Hosting provider firewall**: inbound 443 and 4001 (TCP and UDP) from anywhere, SSH only from the
   administrator's address.
2. **Host firewall**, IPv4 **and** IPv6 (`host-setup.sh`, chain `AGCO-RELAY`): SSH, 443, 4001, nothing else.
   A firewall written for IPv4 only silently leaves IPv6 open. Check from outside, on both stacks.
3. **SSH**: keys only, no root, no tunnels or agent forwarding.
4. **systemd service** (`agco-relay.service`): throwaway account (`DynamicUser`), the only privilege is
   listening on 443, read-only file system outside its state directory, filtered system calls, the provider's
   metadata service out of reach, 400 MB of memory at most.
5. **Automatic security updates**, with a reboot at 04:30 when the kernel requires it.

The machine joins no private network (VPN, tailnet): a machine exposed to the Internet by design must open no
path to the others.

## Install or update

From a Mac with an up-to-date checkout and Go installed:

```sh
deploy/relay/install.sh ubuntu@<address> relay.agentcompanion.app [expected peer ID]
```

The script builds the binary for the machine's architecture, uploads it, then runs `host-setup.sh` as root:
packages, SSH, firewall, service. It is safe to rerun. It leaves `/etc/agco-relay/relay.env` and
`/etc/agco-relay/allowlist.txt` alone when they exist.

With an expected peer ID, the script checks the identity key before switching services, and the peer ID the
relay logs once started (`relay <peer ID>`). On a mismatch it stops the new service and exits with an error.

| Path | Content |
|---|---|
| `/usr/local/bin/agco-relay` | the binary |
| `/etc/systemd/system/agco-relay.service` | the unit |
| `/etc/agco-relay/relay.env` | `AGCO_RELAY_OPTIONS="…"`, the relay options |
| `/etc/agco-relay/allowlist.txt` | allowed machines |
| `/var/lib/private/agco-relay/identity.key` | the relay identity (see [Backup and restore](#backup-and-restore)) |
| `/var/lib/private/agco-relay/acme/` | Let's Encrypt certificate cache |

### Migrating from `agco-relais`

Earlier versions used French names: service `agco-relais`, `/etc/agco-relais/relais.env`,
`/etc/agco-relais/autorises.txt`, `/var/lib/private/agco-relais/identite.key`, firewall chain `AGCO-RELAIS`.
`host-setup.sh` migrates such a machine on its own:

1. Copies the allowlist and the environment file under the new names, translating option names
   (`--domaine` to `--domain`, `--autorises` to `--allowlist`, and so on). It stops before touching the old
   service if an old name remains.
2. Reads the peer ID of the old key and compares it with the expected one, if given.
3. Copies the key, as `identity.key` (0600), and the certificate cache into the new state directory before the
   first start. systemd hands the directory to the new service account when it starts.
4. Replaces the firewall chain with `AGCO-RELAY` (same rules, added before the old one is removed).
5. Stops and disables `agco-relais`, starts `agco-relay`, and checks the logged peer ID. On failure, it
   disables `agco-relay` and starts `agco-relais` again.
6. On success, moves the old unit, binary, settings and state (old key included) to
   `/root/agco-relais.retired-<date>/`. Nothing is deleted.

## Allow a machine

Each Mac has a peer ID. `agco-relay probe listen` prints it, along with the relay's refusal when it is missing
from the list:

```sh
ssh ubuntu@<address>
echo '12D3KooW…  # Mac of Alice' | sudo tee -a /etc/agco-relay/allowlist.txt
sudo systemctl reload agco-relay
```

The relay also rereads the list on its own every 30 seconds. A removed machine can no longer be reached through
a new circuit. Its slot lasts until it expires (one hour at most).

## Verify

```sh
ssh ubuntu@<address> 'sudo journalctl -u agco-relay -n 30 --no-pager -o cat'
```

End-to-end test, between two machines on two different networks (a home router and a 4G hotspot, for
example):

```sh
# allowed machine, behind its router
agco-relay probe listen --relay /dns4/relay.agentcompanion.app/udp/443/quic-v1/p2p/<relay peer ID>
# other machine: the first one prints the exact command
agco-relay probe dial --relay … <printed peer ID>
```

`dial` measures the relayed round trip, then watches for 45 seconds (`--direct-wait`) for a direct connection,
and concludes `DIRECT` or `RELAYED`. Both results are successes: when relayed, traffic still gets through.

Result of 2026-11-28, one machine behind a home router and a Mac on a 4G hotspot: reached through the relay in
301 ms (relayed round trip 86 ms), direct connection over QUIC after 2.4 s (direct round trip 35 ms). Two
probes on the same machine always conclude `RELAYED`: there is nothing to punch through.

A direct connection requires each Mac to know its public address. libp2p only trusts an address reported by
other peers after 4 distinct observers: with a single relay, it would never be confirmed. The probe, and the
app's node, lower this threshold to 1 (`observedaddrs.ActivationThresh`).

## Backup and restore

The relay identity (`/var/lib/agco-relay/identity.key`, stored by systemd under
`/var/lib/private/agco-relay/` because of `DynamicUser`) sets its peer ID, which is built into every app.
Losing it means redistributing the relay address. Nothing else needs a backup.

`agco-relay id --key <file>` prints the peer ID of a key without starting anything, and never creates one.

To rebuild the machine: new VM, put the key in place before the first start, then install with the expected
peer ID, and point the name to the new address:

```sh
ssh ubuntu@<address> 'sudo install -d -m 0700 /var/lib/private/agco-relay'
# copy identity.key to the machine, then:
ssh ubuntu@<address> 'sudo install -m 0600 identity.key /var/lib/private/agco-relay/identity.key'
deploy/relay/install.sh ubuntu@<address> relay.agentcompanion.app <peer ID>
```

The key can stay owned by root: systemd hands the directory to the service account when it starts.

## Rendezvous protocol

libp2p protocol `/agco/rendezvous/1`. One JSON request per stream, one JSON response, 1 KiB at most each way.

| Request | Response |
|---|---|
| `{"action":"put","nameplate":"<name>","ttl":<seconds>}` | `{"id":"<peer ID of the caller>"}` |
| `{"action":"get","nameplate":"<name>"}` | `{"id":"<peer ID registered under the name>"}` |

On failure the response is `{"error":"<message>"}`, for example `unknown nameplate` or
`too many requests, retry in a minute`.

- `put` registers the caller's peer ID under the nameplate for `ttl` seconds, clamped to 60–600. On a private
  relay, only listed machines can put. A nameplate taken by another peer is refused.
- `get` returns the peer ID and deletes the nameplate: it can be read only once.
- A nameplate is 1 to 64 bytes. The client is the app's node.
