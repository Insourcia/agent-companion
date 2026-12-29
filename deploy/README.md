# Agent Companion team space (Docker image)

The team space syncs what a team needs to work together across its Agent Companion apps: session cards ("same topic"), messages, rooms, the team kit, and sessions sent to a colleague. All content arrives **end-to-end encrypted** by the app: the server only sees who writes, when and how much.

The settings, routes and stream names below are in French, like the code.

## What runs

| Service | Role |
|---|---|
| `init` | Creates the root of trust once (NATS operator, system and authentication accounts, sentinel). It runs again at each start, keeps the existing root and rewrites `nats.conf` from it, so the configuration follows the image version. |
| `nats` | `nats-server` 2.15.3 in operator mode: `full` resolver, one NATS account per team, JetStream, auth callout. No connection without a device token. Two ports: NATS (services of the stack, local trials) and WebSocket (the apps, behind a TLS proxy). |
| `comptes` | `agco-comptes` (Go, `server/agco-comptes`): the API for accounts, devices, teams, invitations, the signed registry and key envelopes. It is also the auth callout responder, which places each device in its team's account for one hour. |

Each team gets, in its NATS account: the `MESSAGES` stream (subjects `msg.>`, 30 days), the `cartes` bucket (72 h), and the `kit` and `envois` object stores (7 days). Default quotas: 1 GiB of disk, 100 connections.

## Start

```sh
cp .env.exemple .env      # then fill in: PROPRIETAIRE, SMTP_*, NATS_URL_PUBLIQUE
docker compose up -d --build --wait
curl -s http://127.0.0.1:8090/healthz
```

`.env` is never committed. For a local trial without SMTP, set `MAIL=journal`: sign-in codes are printed in `docker compose logs comptes`.

## Encrypt the transport (any deployment beyond the local machine)

Content is end-to-end encrypted, but the device token is not: it travels in every API call and every NATS connection. For a server that is not on the same machine, the app therefore only accepts `https://` for the API and `wss://` or `tls://` for NATS, including over a tailnet. `agco-comptes` refuses to start if `NATS_URL_PUBLIQUE` announces anything else.

The stack does not terminate TLS itself. A proxy does it in front of its two HTTP ports, the API (`PORT_API`) and NATS over WebSocket (`PORT_NATS_WS`), which only listen on `127.0.0.1`. There is a single certificate, the proxy's, and nothing to renew in the stack.

On a tailnet, with Tailscale's `*.ts.net` certificate:

```sh
tailscale serve --bg --https=443  http://127.0.0.1:8090    # API:  https://<machine>.<tailnet>.ts.net
tailscale serve --bg --https=8443 http://127.0.0.1:4233    # NATS: wss://<machine>.<tailnet>.ts.net:8443
```

Then, in `.env`: `NATS_URL_PUBLIQUE=wss://<machine>.<tailnet>.ts.net:8443`. With Caddy, nginx or Traefik, the setup is the same: two HTTPS reverse-proxy routes to these two ports, the second one allowing WebSocket upgrades. The NATS client does not send the path of the URL, so give NATS its own port or host name, not a subpath.

To check from another machine: `nats --server wss://<name>:8443 rtt` must answer "Authorization Violation". The server is reached, and it refuses a client with no token.

The NATS port (`PORT_NATS`) stays in plaintext. It serves the services of the stack and trials on the machine itself. Do not publish it anywhere else.

## Settings (`.env`)

| Variable | Meaning |
|---|---|
| `PROPRIETAIRE` | Email address of the owner of the instance. In invitation mode, only the owner creates teams. |
| `INSCRIPTIONS` | `invitation` (default: the owner, existing accounts and invited addresses) or `ouvertes` (open sign-up). |
| `NATS_URL_PUBLIQUE` | NATS address handed to devices: `wss://…` or `tls://…`. `nats://` and `ws://` are only accepted for `127.0.0.1` or `localhost`. |
| `ECOUTE_IP`, `PORT_API`, `PORT_NATS_WS`, `PORT_NATS` | Where to publish the ports: `127.0.0.1` by default, with the TLS proxy on the same machine. |
| `ECOUTE_IP_API` | Address of the two ports served by the proxy (API, WebSocket) when it differs. Defaults to `ECOUTE_IP`. |
| `MAIL`, `SMTP_HOTE`, `SMTP_PORT`, `SMTP_UTILISATEUR`, `SMTP_MOT_DE_PASSE`, `SMTP_EXPEDITEUR` | Sending sign-in codes (587 STARTTLS or 465 TLS). |

## App updates

The `comptes` service serves the `deploy/mises-a-jour/` folder read-only (mounted on `/mises-a-jour`, variable `MISES_A_JOUR` in `docker-compose.yml`): the Sparkle feed `appcast.xml` and the `.zip` packages it lists. Macs connected to the space check there for a new version every day. `scripts/publier-mise-a-jour.sh` uploads the files from the Mac that publishes (see `docs/releasing.md`), using the settings described in `scripts/publication-env.sh`: public address of the folder, `ssh` target, path of the folder on the server. The folder is not committed, so deploying the code does not touch it.

## API (summary)

Authentication uses `Authorization: Bearer <device token>`, except for sign-in.

- `POST /v1/connexion/demande {email}` then `POST /v1/connexion/verifier {email, code, appareil: {nom, cle_accord, cle_signature}}`: base64-encoded X9.63 P-256 public keys (Secure Enclave). Returns the device token, the NATS address and the sentinel.
- `GET /v1/moi`, `DELETE /v1/appareils/{id}`.
- `POST /v1/equipes {nom}`, `GET /v1/equipes/{eq}`, `PUT /v1/equipes/{eq}/membres/{compte}/role`, `DELETE /v1/equipes/{eq}/membres/{compte}` (closes the member's NATS connections).
- Invitations: `POST /v1/equipes/{eq}/invitations {email, empreinte_secret}` (an admin invites anyone; a member can only invite their own address, to add another of their Macs, and no email is sent), `GET /v1/equipes/{eq}/invitations` (a member only sees their own), `GET /v1/invitations`, `POST /v1/invitations/{inv}/repondre {preuve}`, `POST /v1/equipes/{eq}/invitations/{inv}/approuver` (refused until the device is recorded in the registry), `DELETE /v1/equipes/{eq}/invitations/{inv}`.
- Signed, chained registry: `GET /v1/equipes/{eq}/registre`, `POST /v1/equipes/{eq}/registre {entree, signature, epoque?, enveloppes?}`. The server replays the registry with the apps' rules before it admits an entry (400 with the reason, 409 if the entry does not follow the last one): an entry that the apps would reject is not admitted.
- Key envelopes: they travel with the registry entry that justifies them (one per active device when the entry opens an epoch, one per added device otherwise), in the same write. No other route stores envelopes, so nobody can replace someone else's. `GET /v1/equipes/{eq}/enveloppes` returns those of the calling device.
- App updates, without authentication: `GET /v1/mises-a-jour/{fichier}` (`appcast.xml`, `*.zip`, HEAD as well). The feed is served with `Cache-Control: no-cache`.

Safeguards of the service: a request for a code always answers 202 (unknown address, code already sent within the minute, mail relay down: the failure only shows in the log), with at most 60 requests per IP address per ten minutes. Invitations: 20 per account per hour, 50 open per team, one notice per address per hour.

NATS connection of a device: over `wss://` (or on the NATS port from the machine itself), with the sentinel's credentials plus the token `<team>.<device token>`. In its team's account, a device reads and writes content. It cannot create, modify or delete a stream, and it cannot purge messages or cards. The object stores (`kit`, `envois`) stay writable by every member: the kit bucket also receives the members' proposals, and the app only applies a kit signed by an admin of the registry.

## Tests

```sh
cd ../server/agco-comptes && go test ./...
```

The end-to-end test starts a real `nats-server` from the configuration written by `init`.
