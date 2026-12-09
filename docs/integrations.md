# Integrations: events, webhook, socket stream and ntfy

Agent Companion publishes what happens to your Claude Code sessions as small, versioned JSON events. You can
receive them three ways:

- a **webhook**: an HTTP POST to a URL you choose (Home Assistant, n8n, Node-RED, Zapier, your own script);
- the daemon's **socket**, with `events.subscribe`;
- the command line, with `agco events --follow`.

Separately, the notifications the app shows on the Mac can be mirrored to a phone through [ntfy](#ntfy-phone-notifications).

Events are derived by the daemon from state changes it already watches (live sessions, quota readings, bus,
LLM tasks). Nothing polls the database from outside, and the database schema itself is internal: build on the
events, not on the tables.

## Envelope

Every event has the same envelope:

```json
{
  "schema": 1,
  "id": "0b6f3c1e-6f0e-4a57-9a51-2f8f0a3e4c11",
  "type": "session.waiting_input",
  "occurred_at": "2026-11-28T09:41:07.500Z",
  "privacy": "metadata",
  "data": { "...": "..." }
}
```

| Field | Meaning |
|---|---|
| `schema` | Envelope and field version. It changes only if an existing field changes meaning or disappears. |
| `id` | Unique event id (UUID). Also sent as the `X-AgentCompanion-Delivery` header: use it to drop duplicates after a retry. |
| `type` | Event type, see the catalog. New types may appear without a schema change: ignore the ones you do not know. |
| `occurred_at` | When the daemon saw the change, ISO 8601 in UTC with milliseconds. |
| `privacy` | Privacy level the event was rendered at (`metadata` or `titles`). |
| `data` | Type-specific fields. New fields may be added; existing ones keep their meaning. |

Type filters accept an exact type (`quota.reset`), a family (`session.*`) or everything (`*`).

## Event catalog

### `session.started`

A Claude Code session appeared in the live list (after the daemon started: sessions already running at startup
are a baseline and emit nothing).

```json
{"session_id": "147e53b3-c4de-5e0f-8454-bd0273a36eb5", "project": "recipe-box", "profile": "work", "state": "working"}
```

### `session.state_changed`

The public state of a live session changed. States: `working`, `idle`, `waiting`, `unknown`.

```json
{"session_id": "147e53b3-…", "project": "recipe-box", "profile": "work", "from": "working", "to": "waiting"}
```

There is no separate "resumed work" event: `to: "working"` is that event. One generic transition event with
`from` and `to` lets a receiver react to any pair without new types, while `session.waiting_input` below covers
the one transition most people want on its own.

### `session.waiting_input`

A session needs you: a permission prompt, a question, a dialog. Sent once per wait. The same wait seen again
(Claude Code repeats its idle notification, the daemon refreshes every few seconds) is not sent again; a wait
for something else, or a new wait after the session worked again, is.

```json
{"session_id": "147e53b3-…", "project": "recipe-box", "profile": "work",
 "waiting_for": "permission_prompt", "since": "2026-11-28T09:41:06.025Z"}
```

`waiting_for`: `permission_prompt`, `input_needed`, `dialog_open`, `sandbox_request`, `worker_request`, or another
lowercase word if Claude Code adds one.

### `session.ended`

A session left the live list.

```json
{"session_id": "db0ae7e6-…", "project": "storefront", "profile": "work", "last_state": "working", "reason": "exited"}
```

`reason`: `slept` when Agent Companion put it to sleep (it can be woken up), `exited` otherwise.

### `quota.threshold_crossed`

A usage window went over a threshold. Default thresholds: 50, 75, 90 and 100 %, configurable. Each threshold
fires at most once per window cycle, and a reading that jumps over several thresholds fires only the highest.
The first reading after the daemon starts is a baseline.

Quotas belong to a Claude account, not to a profile folder: two profiles signed in to the same account share
their limits and give one event, identified by `account_id` (the account's UUID). A profile whose account has
not been read yet stands for itself, with `profile_id` instead.

```json
{"account_id": "7d0c2f4e-2b9a-4c61-9d3e-0f5a8b1c2d3e", "window": "5h", "percent": 91.4, "threshold": 90,
 "resets_at": "2026-11-28T14:00:00.000Z"}
```

`window`: `5h`, `weekly`, or `weekly:<model>` for a model-specific weekly limit.

### `quota.reset`

A window's reset time moved to a new cycle: the limit was reset.

```json
{"account_id": "7d0c2f4e-2b9a-4c61-9d3e-0f5a8b1c2d3e", "window": "5h", "percent": 3,
 "resets_at": "2026-11-28T19:00:00.000Z", "previous_resets_at": "2026-11-28T14:00:00.000Z"}
```

Same identity as above: one reset per account.

### `bus.message_received`

A message from a colleague or another session arrived on the bus. The message text is never included.

```json
{"bus": "team", "thread_id": "300852b3", "sender": "bob", "kind": "direct"}
```

`kind`: `direct` or `room`.

### `task.failed`

An LLM task (title, journal, retrospective…) failed on every provider of its chain. A task you stopped yourself
is not a failure.

```json
{"task": "journal", "provider": "openrouter", "session_id": "147e53b3-…", "trigger": "background"}
```

`task`: `title`, `journal`, `retrospective`, `report`, `cleanup`, `duplicates`, `export_draft`, `search`.
`provider`: `openrouter`, `claude_cli`, `anthropic`, `openai_compatible`. `trigger`: `background` or `user`.

### `integration.test`

Sent only by "Send test event" (or `agco integrations webhook test`), whatever the filter.

```json
{"message": "Test event from Agent Companion"}
```

## Privacy levels

| Level | Contains |
|---|---|
| `metadata` (default) | Ids (session, Claude account), project folder name (last path component only), profile label, states, numbers, sender display name on the bus. |
| `titles` | Everything above, plus `title` on session events: the name set in Claude Code or in the app, or the generated title. |

Never sent, at any level: prompt text (not even the first prompt, which the app shows for a session with no
title), message bodies, transcript content, file paths beyond the project folder name, tokens, email addresses.

## Webhook

Settings › Integrations › Webhook, or the command line:

```sh
agco integrations webhook set --url https://example.com/hooks/agent --on
agco integrations webhook set --types 'session.waiting_input,quota.*' --privacy metadata
agco integrations webhook set --quota-thresholds 80,95
agco integrations webhook test
agco integrations webhook show          # settings and last delivery, --json for scripts
agco integrations webhook secret        # signing secret; --rotate to replace it
```

- **URL**: `https://` anywhere. Plain `http://` only to this Mac or the local network: `localhost`, loopback,
  private IPv4 ranges (10/8, 172.16/12, the 192.168/16 range), link-local, 100.64/10 (Tailscale), IPv6 unique-local
  and link-local, single-label host names, and names ending in `.local`, `.lan`, `.home.arpa`, `.internal`.
- **Filter**: by default `session.waiting_input`, `session.ended`, `quota.threshold_crossed`, `quota.reset`, `task.failed`.
- **Secret**: created in the macOS Keychain when you turn the webhook on. Never stored in the database or a file.

### Request

```
POST /hooks/agent HTTP/1.1
Content-Type: application/json
User-Agent: AgentCompanion/<version>
X-AgentCompanion-Event: session.waiting_input
X-AgentCompanion-Delivery: 0b6f3c1e-6f0e-4a57-9a51-2f8f0a3e4c11
X-AgentCompanion-Timestamp: 1764322867
X-AgentCompanion-Signature: sha256=4d58…

{"data":{…},"id":"0b6f3c1e-…","occurred_at":"…","privacy":"metadata","schema":1,"type":"session.waiting_input"}
```

Delivery: one event at a time, in order, 5 s timeout. A network error, a timeout or an HTTP 408, 429 or 5xx is
retried after 2 s, then 10 s (three attempts). Other 4xx answers and redirects are not retried and redirects are
not followed. At most 100 events wait in memory; past that the oldest is dropped and counted. Answer with any
2xx status. The settings pane shows the last delivery and its error.

### Verifying the signature

`X-AgentCompanion-Signature` is `sha256=` followed by the hex HMAC-SHA256, keyed with the signing secret, of
the string `<timestamp>.<raw body>`: the value of `X-AgentCompanion-Timestamp` (Unix seconds of the attempt), a
dot, then the request body exactly as received (the scheme Stripe uses). To verify:

1. Read the timestamp header and the raw body bytes, before any JSON parsing.
2. Compute the HMAC of `timestamp + "." + body` and compare it with the header in constant time.
3. Refuse the request if the timestamp is more than **5 minutes** away from your clock. Retries carry a fresh
   timestamp, so a legitimate delivery always fits; a captured request replayed later does not, and changing
   its timestamp breaks the signature.
4. Optionally, drop an event `id` you have already processed (a retry after a lost answer sends it again).

Test vector: timestamp `1700000000`, body `hello`, secret `key` give
`sha256=4d583a269f4f276a3fa80ff31b5a01879a848096983222a17893d198418939aa`.

Python:

```python
import hashlib, hmac, time

TOLERANCE = 300  # seconds

def verify(secret: str, body: bytes, timestamp: str, signature: str) -> bool:
    if not timestamp.isdigit() or abs(time.time() - int(timestamp)) > TOLERANCE:
        return False
    signed = timestamp.encode() + b"." + body
    expected = "sha256=" + hmac.new(secret.encode(), signed, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, signature or "")
```

Node.js:

```js
const crypto = require("node:crypto");
const TOLERANCE = 300; // seconds

function verify(secret, rawBody, timestamp, signature) {
  const ts = Number(timestamp);
  if (!Number.isInteger(ts) || Math.abs(Date.now() / 1000 - ts) > TOLERANCE) return false;
  const expected = "sha256=" + crypto.createHmac("sha256", secret)
    .update(`${timestamp}.`).update(rawBody).digest("hex");
  const a = Buffer.from(expected), b = Buffer.from(signature || "");
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}
```

`rawBody` must be the bytes received (in Express, `express.raw({ type: "application/json" })`), not a
re-serialized object.

## ntfy: phone notifications

[ntfy](https://ntfy.sh) delivers push notifications to its iOS and Android apps. Agent Companion can send it the
notifications it shows on the Mac, so a quota coming back or a session waiting for an answer reaches you away
from the desk. Unlike the webhook, this sends the Mac's notification text, not events.

Settings › Integrations › ntfy, or the command line:

```sh
agco integrations ntfy set --url https://ntfy.sh/agco-k3v9x2m7q4w8p5r6t2z --on
agco integrations ntfy test
agco integrations ntfy show
```

Then subscribe to the same topic in the ntfy app.

| Category | What it covers | Default |
|---|---|---|
| `quota` | quota alerts, an account available again after its limit reset | on |
| `attention` | a session waiting for an answer or a permission, a turn finished | on |
| `resume` | a session woken up, resumed after a usage limit, or ready to resume | on |
| `messages` | bus messages, auto-replies, room budgets | off |
| `team` | team space and kit updates | off |

**Content.** `--detail full` (default) sends the title and text as shown on the Mac: session titles, account
labels and, for `messages`, the start of the message. `--detail category` sends one generic line per category
and nothing else.

**Topic names are the only protection on ntfy.sh**: anyone who knows the name can read the topic. The settings
offer a long random name; or run your own ntfy server, protect the topic, and store an access token with
`--token` (kept in the keychain, sent as `Authorization: Bearer`). As for the webhook, plain `http` is only
accepted for this Mac and the local network.

Delivery uses ntfy's JSON publishing (`POST` of `{topic, title, message, priority, tags}` to the server root),
one notification at a time, retried after 5 s and 30 s on a network error or a 5xx; at most 50 wait. Priority is
4 (high) for `attention`, 3 otherwise.

## Home Assistant

Home Assistant's webhook trigger cannot check an HMAC: its webhook id is the secret. Pick a long random id, keep
`local_only: true`, and point Agent Companion at it:

```sh
agco integrations webhook set --url http://homeassistant.local:8123/api/webhook/agent-companion-<random> \
  --types 'session.waiting_input,session.state_changed,quota.threshold_crossed' --on
```

Turn a light orange while a session waits for you, and back to normal when it works again:

```yaml
- alias: "Agent Companion: session waiting"
  triggers:
    - trigger: webhook
      webhook_id: agent-companion-<random>
      allowed_methods: [POST]
      local_only: true
  actions:
    - choose:
        - conditions: "{{ trigger.json.type == 'session.waiting_input' }}"
          sequence:
            - action: light.turn_on
              target: { entity_id: light.desk }
              data: { color_name: orange, brightness_pct: 80 }
        - conditions: >
            {{ trigger.json.type == 'session.state_changed'
               and trigger.json.data.from == 'waiting' }}
          sequence:
            - action: light.turn_on
              target: { entity_id: light.desk }
              data: { color_temp_kelvin: 4000, brightness_pct: 60 }
    - choose:
        - conditions: "{{ trigger.json.type == 'quota.threshold_crossed' }}"
          sequence:
            - action: notify.mobile_app_my_phone
              data:
                title: "Claude quota {{ trigger.json.data.percent }} %"
                message: >
                  {{ trigger.json.data.profile }}: {{ trigger.json.data.window }} window over
                  {{ trigger.json.data.threshold }} %, resets {{ trigger.json.data.resets_at }}.
  mode: queued
```

Replace `light.desk` and `notify.mobile_app_my_phone` with your entities. In n8n or Node-RED, use a Webhook node,
check the signature with the snippet above in a Function/Code node, then route on `type`.

## Socket stream

The daemon listens on `~/Library/Application Support/AgentCompanion/daemon.sock` (mode 0600, your user only):
one JSON object per line, requests `{"v":1,"id":<n>,"method":"…","params":{…}}`.

```json
{"v":1,"id":1,"method":"events.subscribe","params":{"types":["session.*","quota.*"],"privacy":"metadata"}}
```

The answer confirms the filter, then each matching event arrives as one envelope per line. Without `types`,
`events.subscribe` keeps its internal behaviour (database change notices for the app), which is not a public
contract. An unknown type or pattern is refused.

Other methods: `events.recent` (`types`, `privacy`, `limit`: the last 100 events kept since the daemon started),
`events.types`, `integrations.webhook.get|set|status|test|secret`.

Command line:

```sh
agco events --follow                              # every event, live
agco events --follow --type 'session.*' | jq -c 'select(.type == "session.waiting_input") | .data.project'
agco events --type quota.threshold_crossed        # recent events, then exit
```
