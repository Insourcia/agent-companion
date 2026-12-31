#!/usr/bin/env python3
"""Données de démonstration pour les captures du README.

Aucune vraie session ne doit apparaître dans une capture publiée. Ce script fabrique un faux dossier personnel
(deux profils Claude Code, des transcripts inventés), puis garnit la base du démon d'essai avec ce que le moteur
LLM et les relevés de quotas y auraient mis. `scripts/demo-screenshots.sh` l'appelle dans cet ordre :

    demo-data.py home <dossier>            crée le dossier personnel de démonstration
    demo-data.py registre <dossier> <pid>…  déclare les sessions vivantes, une par processus donné
    demo-data.py base <dossier>            après l'ingestion : fiches, sessions endormies, relevés
    demo-data.py profils <dossier>         dossiers des profils, séparés par « : » (valeur d'AGT_PROFILES)
    demo-data.py vivantes                  mémoire (Mo) de chaque session vivante, une par ligne
    demo-data.py id <slug>                 identifiant d'une session
    demo-data.py rogner <png> [hauteur]    retire le bas uni d'une capture rendue dans une fenêtre trop haute ; avec
                                           une hauteur en pixels, coupe au dernier intervalle entre deux blocs avant elle
"""
import json
import math
import os
import random
import re
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path

CC_VERSION = "2.1.332"
NAMESPACE = uuid.UUID("6f1d2c0a-5b7e-4c3a-9a51-0d0c0ffee000")

# Le compte de travail est dans `~/.claude` : premier profil, c'est lui que montrent les quotas à l'ouverture.
PROFILES = {
    "work": dict(dir=".claude", email="alice@acme.example", account="a11ce000-0000-4000-8000-000000000002",
                 tier="default_claude_max_20x"),
    "perso": dict(dir=".claude-home", email="alice@example.com", account="a11ce000-0000-4000-8000-000000000001",
                  tier="default_claude_max_5x"),
}

# état : busy, waiting:<raison>, idle (vivantes) ; asleep:manual, asleep:auto ; closed.
# ago : minutes depuis le dernier message. mem : mémoire du processus de démonstration, en Mo.
SESSIONS = [
    dict(slug="checkout-address", profile="work", project="storefront", branch="feat/checkout-redesign",
         model="claude-opus-5-5", state="busy", ago=1, turns=58, mem=380, pinned=True,
         title="Checkout redesign: address form validation",
         prompt="The new checkout address form accepts postcodes that the carrier API rejects later. Validate them per "
                "country before the user can continue, and show the error under the field.",
         files=["src/checkout/AddressForm.tsx", "src/checkout/validation/postcode.ts", "src/checkout/validation/postcode.test.ts",
                "src/checkout/useCheckoutState.ts", "src/i18n/en/checkout.json", "src/api/carrier.ts"],
         cmds=["pnpm vitest run src/checkout", "pnpm tsc --noEmit", "pnpm lint src/checkout"],
         follow=["Good. Ireland has no postcode requirement for some rural addresses, keep it optional there.",
                 "The error should clear as soon as the field is valid again, not on blur.",
                 "Add the Dutch format too (1234 AB), we ship there since last month."],
         summary="Per-country postcode validation added to the checkout address form, with the error shown under the "
                 "field as the user types. Twelve countries covered, Ireland optional.",
         journal=["Read AddressForm.tsx and the carrier client to find where postcodes were first checked",
                  "Added validation/postcode.ts with one pattern per shipping country",
                  "Wired the validator into useCheckoutState, error cleared as soon as the value is valid",
                  "Added 31 test cases, including Irish addresses without a postcode",
                  "Running the checkout test suite after adding the Dutch format"],
         tags=["checkout", "forms", "validation"],
         points=["Confirm the list of shipping countries with the logistics team",
                 "Translate the new error strings (de, fr, nl)",
                 "Carrier API still rejects PO boxes: separate ticket?"],
         checked=["Find where postcodes are first checked today",
                  "Write one pattern per shipping country",
                  "Wire the validator into useCheckoutState",
                  "Clear the error as soon as the value is valid",
                  "Make the postcode optional for Ireland",
                  "Cover Irish addresses without a postcode in the tests",
                  "Add the Dutch format (1234 AB)"]),
    dict(slug="webhook-retries", profile="work", project="payments-api", branch="fix/webhook-retries",
         model="claude-opus-5-5", state="waiting:permission prompt", ago=4, turns=41, mem=290,
         title="Webhook retries with exponential backoff",
         prompt="Our webhook sender gives up after one failed delivery. Retry with exponential backoff and jitter, cap at "
                "24 hours, and make sure a redeploy does not lose pending retries.",
         files=["internal/webhooks/sender.go", "internal/webhooks/retry.go", "internal/webhooks/retry_test.go",
                "internal/store/outbox.go", "migrations/0042_webhook_attempts.sql"],
         cmds=["go test ./internal/webhooks/...", "go vet ./...", "make migrate-up"],
         follow=["Store the next attempt time in the outbox table rather than in memory.",
                 "What happens when the receiver answers 410 Gone?"],
         summary="Webhook deliveries now retry with exponential backoff and jitter for up to 24 hours. Pending retries "
                 "live in the outbox table, so a redeploy picks them up.",
         journal=["Traced the single-attempt path in sender.go",
                  "Added retry.go: backoff schedule with full jitter, capped at 24 h",
                  "Migration 0042 adds attempts and next_attempt_at to the outbox",
                  "410 Gone disables the endpoint instead of retrying",
                  "Waiting for permission to run the migration on the dev database"],
         tags=["webhooks", "reliability", "go"],
         points=["Alert when an endpoint has been failing for more than 6 hours",
                 "Document the retry schedule in the public API reference"]),
    dict(slug="offline-sync", profile="perso", project="recipe-box", branch="feat/offline-sync",
         model="claude-fable-5-2", state="busy", ago=2, turns=37, mem=240,
         title="Offline sync conflict resolution",
         prompt="Two devices can edit the same recipe offline. Right now the last upload wins and the other edit is lost. "
                "Merge field by field and keep both versions of the steps when they diverge.",
         files=["Sources/Sync/MergeEngine.swift", "Sources/Sync/RecipeDiff.swift", "Tests/SyncTests/MergeEngineTests.swift",
                "Sources/Model/Recipe.swift"],
         cmds=["swift test --filter SyncTests", "swift build"],
         follow=["Ingredients should merge as a set keyed by name, not by position."],
         summary="Field-by-field merge for recipes edited on two devices. Diverging steps are kept side by side for "
                 "the user to pick.",
         journal=["Reproduced the lost edit with two simulated devices",
                  "RecipeDiff computes per-field changes against the common ancestor",
                  "Ingredients merge as a set keyed by name",
                  "Writing the conflict view model for diverging steps"],
         tags=["sync", "swift", "offline"],
         points=["Decide what to do when one device deletes a recipe the other edited"]),
    dict(slug="fts-post", profile="perso", project="blog", branch="main",
         model="claude-sonnet-5-5", state="waiting:input needed", ago=12, turns=19, mem=170,
         title="Draft post on SQLite full-text search",
         prompt="Help me turn my notes on SQLite FTS5 into a blog post: tokenizers, prefix queries, ranking with bm25, and "
                "the trap with external content tables.",
         files=["content/posts/sqlite-fts5.md", "notes/fts5.txt", "content/posts/_template.md"],
         cmds=["hugo --buildDrafts", "vale content/posts/sqlite-fts5.md"],
         follow=["Shorter intro. Start with the query that surprised me."],
         summary="First full draft of the FTS5 post, built from the notes. Intro rewritten around the surprising "
                 "prefix query.",
         journal=["Outlined the post from notes/fts5.txt", "Wrote the tokenizer and prefix query sections",
                  "Asked which benchmark numbers to quote"],
         tags=["writing", "sqlite"],
         points=["Pick the benchmark to quote in the ranking section"]),
    dict(slug="terraform-upgrade", profile="work", project="infra", branch="chore/terraform-upgrade",
         model="claude-opus-5-5", state="idle", ago=35, turns=33, mem=120,
         title="Terraform 1.9 upgrade plan",
         prompt="Plan the upgrade of our Terraform modules from 1.5 to 1.9. List the breaking changes that touch us and "
                "the order in which to upgrade the workspaces.",
         files=["modules/network/main.tf", "modules/database/variables.tf", "envs/staging/versions.tf",
                "envs/production/versions.tf", "docs/upgrade-1.9.md"],
         cmds=["terraform -chdir=envs/staging init -upgrade", "terraform -chdir=envs/staging plan", "tflint --recursive"],
         follow=["Staging first, then production a week later. Write that down in the doc."],
         summary="Upgrade plan from Terraform 1.5 to 1.9 written in docs/upgrade-1.9.md. Staging plan is clean after "
                 "two variable validation fixes.",
         journal=["Listed provider constraints across the four workspaces",
                  "Fixed two variable validations that 1.9 rejects",
                  "Staging plan shows no resource changes", "Wrote the rollout order and the rollback steps"],
         tags=["terraform", "infra", "upgrade"],
         points=["Book the production window", "Pin the AWS provider before upgrading production"]),
    dict(slug="batch-inserts", profile="work", project="data-pipeline", branch="perf/batch-inserts",
         model="claude-opus-5-5", state="asleep:manual", ago=310, turns=52, mem=0, freed=412, wake=165,
         title="Batch inserts: 4x faster nightly load",
         prompt="The nightly load takes 50 minutes, most of it in row-by-row inserts. Batch them and measure.",
         files=["pipeline/load/writer.py", "pipeline/load/batching.py", "tests/load/test_batching.py", "bench/nightly.py"],
         cmds=["pytest tests/load -q", "python bench/nightly.py --rows 2000000"],
         follow=["Keep the per-row error reporting, we need to know which row failed."],
         summary="Nightly load goes from 50 to 12 minutes with COPY in batches of 5,000 rows. A failed batch is replayed "
                 "row by row to name the bad row.",
         journal=["Profiled the load: 83% of the time in single-row inserts", "Switched the writer to COPY in batches",
                  "Failed batches fall back to row-by-row to report the bad row", "Benchmark on 2M rows: 4.1x faster"],
         tags=["performance", "postgres", "python"],
         points=["Run the new loader on the staging warehouse for a week"]),
    dict(slug="dark-tokens", profile="work", project="storefront", branch="feat/dark-mode-tokens",
         model="claude-sonnet-5-5", state="asleep:auto", ago=1500, turns=28, mem=0, freed=356,
         title="Dark mode tokens for product cards",
         prompt="Product cards use hard-coded greys. Move them to design tokens and add the dark values.",
         files=["src/components/ProductCard.tsx", "src/theme/tokens.css", "src/theme/dark.css"],
         cmds=["pnpm storybook:test", "pnpm lint src/components"],
         follow=["The sale badge needs more contrast in dark mode."],
         summary="Product cards read their colors from design tokens, with a dark palette. Sale badge contrast raised to 4.7:1.",
         journal=["Replaced 14 hard-coded greys with tokens", "Added dark values and checked contrast"],
         tags=["design-system", "dark-mode"], points=["Review with design before merging"]),
    dict(slug="zsh-startup", profile="perso", project="dotfiles", branch="main",
         model="claude-haiku-5-5", state="asleep:auto", ago=2900, turns=16, mem=0, freed=198,
         title="Zsh startup time: profile and trim plugins",
         prompt="My shell takes 1.4 s to start. Profile it and tell me what to cut.",
         files=["zsh/.zshrc", "zsh/plugins.zsh", "zsh/completions.zsh"],
         cmds=["zsh -i -c exit", "zprof | head -20"],
         follow=["Lazy-load nvm instead of removing it."],
         summary="Shell startup down from 1.4 s to 0.3 s: nvm lazy-loaded, completions cached, two unused plugins removed.",
         journal=["zprof shows nvm and compinit as the two main costs", "Lazy-loaded nvm, cached compinit for a day"],
         tags=["shell", "performance"], points=[]),
    dict(slug="cart-flaky", profile="work", project="storefront", branch="fix/cart-total-flaky",
         model="claude-sonnet-5-5", state="closed", ago=190, turns=24,
         title="Fix flaky cart total test",
         prompt="cart-total.test.ts fails about one run in ten on CI. Find out why.",
         files=["src/cart/total.ts", "src/cart/total.test.ts", "src/cart/currency.ts"],
         cmds=["pnpm vitest run src/cart --retry=0", "for i in $(seq 20); do pnpm vitest run src/cart/total.test.ts; done"],
         follow=["Fix the rounding, do not loosen the assertion."],
         summary="The flaky test came from summing floats before rounding. Totals are now computed in cents.",
         journal=["Reproduced the failure locally in 3 runs out of 20", "Totals computed in integer cents"],
         tags=["tests", "bug"], points=[]),
    dict(slug="backfill-orders", profile="work", project="data-pipeline", branch="chore/backfill-q3",
         model="claude-opus-5-5", state="closed", ago=2700, turns=31,
         title="Backfill orders table for Q3",
         prompt="The orders table misses the currency column for rows before September. Write a resumable backfill.",
         files=["pipeline/backfill/orders_currency.py", "tests/backfill/test_orders_currency.py"],
         cmds=["pytest tests/backfill -q", "python -m pipeline.backfill.orders_currency --dry-run"],
         follow=["Make it safe to interrupt."],
         summary="Resumable backfill of the currency column, in chunks of 10,000 rows with a checkpoint table.",
         journal=["Dry run on a copy: 4.2M rows to update", "Checkpoint after each chunk"],
         tags=["postgres", "backfill"], points=["Schedule the production run"]),
    dict(slug="rate-limiter", profile="work", project="payments-api", branch="feat/rate-limiter",
         model="claude-opus-5-5", state="closed", ago=4400, turns=47,
         title="Rate limiter for the public API",
         prompt="Add a per-key rate limiter to the public API: token bucket in Redis, limits per plan, and the standard "
                "RateLimit headers.",
         files=["internal/ratelimit/bucket.go", "internal/ratelimit/bucket_test.go", "internal/http/middleware.go",
                "config/plans.yaml"],
         cmds=["go test ./internal/ratelimit/...", "go test -race ./internal/http/..."],
         follow=["Fail open if Redis is down, and log it."],
         summary="Token bucket rate limiter in Redis with per-plan limits and RateLimit headers. Fails open when Redis is unreachable.",
         journal=["Lua script for the atomic refill and take", "Middleware sets the RateLimit headers",
                  "Fails open and logs when Redis is down"],
         tags=["api", "redis", "go"], points=["Load test at 5k requests per second"]),
    dict(slug="recipes-import", profile="perso", project="recipe-box", branch="feat/markdown-import",
         model="claude-sonnet-5-5", state="closed", ago=5900, turns=22,
         title="Import recipes from Markdown files",
         prompt="I have 200 recipes as Markdown files with front matter. Write the importer.",
         files=["Sources/Import/MarkdownImporter.swift", "Tests/ImportTests/MarkdownImporterTests.swift"],
         cmds=["swift test --filter ImportTests"],
         follow=["Quantities like 1 1/2 cups should parse as 1.5."],
         summary="Markdown importer with front matter, ingredient quantities parsed as numbers. 197 of 200 files import cleanly.",
         journal=["Parser for front matter and ingredient lines", "Mixed fractions parse as decimals"],
         tags=["import", "swift"], points=["Three files have no ingredient list"]),
    dict(slug="idempotency-refunds", profile="work", project="payments-api", branch="feat/refund-idempotency",
         model="claude-opus-5-5", state="closed", ago=7300, turns=36,
         title="Idempotency keys for the refund endpoint",
         prompt="A client retried a refund after a timeout and the customer was refunded twice. Add idempotency keys to "
                "POST /refunds.",
         files=["internal/refunds/handler.go", "internal/refunds/idempotency.go", "internal/refunds/handler_test.go",
                "migrations/0041_idempotency_keys.sql"],
         cmds=["go test ./internal/refunds/...", "make migrate-up"],
         follow=["Keys expire after 24 hours."],
         summary="POST /refunds accepts an Idempotency-Key header. A repeated key returns the first response for 24 hours.",
         journal=["Stored the response with the key in one transaction", "Concurrent duplicates wait for the first request"],
         tags=["payments", "api"], points=[]),
    dict(slug="rotate-credentials", profile="work", project="infra", branch="chore/rotate-staging-db",
         model="claude-sonnet-5-5", state="closed", ago=8800, turns=14,
         title="Rotate staging database credentials",
         prompt="Rotate the staging database password and update the secrets in the three services that use it.",
         files=["envs/staging/secrets.tf", "docs/runbooks/rotate-db-password.md"],
         cmds=["terraform -chdir=envs/staging plan -target=module.database"],
         follow=["Write the runbook as you go."],
         summary="Staging database password rotated with no downtime, runbook written.",
         journal=["Dual-password window, then the old one revoked"], tags=["infra", "security"], points=[]),
    dict(slug="blog-sidebar", archived=True, profile="perso", project="blog", branch="feat/new-sidebar",
         model="claude-sonnet-5-5", state="closed", ago=10300, turns=18,
         title="Migrate blog to the new sidebar layout",
         prompt="Move the blog to the two-column layout with a sticky table of contents.",
         files=["layouts/_default/single.html", "assets/css/layout.css", "layouts/partials/toc.html"],
         cmds=["hugo server --buildDrafts"],
         follow=["Hide the table of contents under 900 px."],
         summary="Two-column layout with a sticky table of contents, hidden on narrow screens.",
         journal=["Grid layout, sticky table of contents"], tags=["css", "hugo"], points=[]),
    dict(slug="aoc-day12", archived=True, profile="perso", project="advent-of-code", branch="main",
         model="claude-haiku-5-5", state="closed", ago=11600, turns=12,
         title="Day 12 part 2: memoize the arrangement count",
         prompt="Part 2 of day 12 never finishes. Explain why and help me memoize it.",
         files=["2025/day12.py", "2025/test_day12.py"],
         cmds=["pytest 2025/test_day12.py -q", "python 2025/day12.py < input/12.txt"],
         follow=["Now explain the recurrence in a comment."],
         summary="Part 2 finishes in 0.4 s with a memoized recurrence on (position, group, run length).",
         journal=["Exponential branching explained, then memoized"], tags=["puzzle", "python"], points=[]),
]

# Historique des trente derniers jours : des sessions fermées, sans fiche détaillée, pour que l'activité par jour,
# le coût par projet et la liste des archives ressemblent à un usage réel.
HISTORY = {
    ("work", "storefront"): [
        "Product gallery: lazy-load images below the fold", "Cart drawer keyboard navigation",
        "Search results: highlight matched terms", "Migrate product page to server components",
        "Fix price flicker on currency switch", "Wishlist: optimistic add and remove",
        "Checkout: Apple Pay button states", "Accessibility pass on the filters panel"],
    ("work", "payments-api"): [
        "Ledger export: stream CSV instead of buffering", "Refund endpoint: partial refunds",
        "Reconcile settlement files nightly", "Structured logging for the payment state machine",
        "Fix timezone bug in daily payout cutoff", "Add OpenTelemetry spans to the charge path",
        "Payment provider API version bump"],
    ("work", "infra"): [
        "Autoscaling policy for the worker pool", "Move CI runners to arm64", "Alerting rules for queue depth",
        "Trim the API Docker image from 1.2 GB to 310 MB", "Blue-green deploy script for staging",
        "Postgres minor upgrade runbook"],
    ("work", "data-pipeline"): [
        "Deduplicate events on ingestion", "Schema registry check in CI", "Late-arriving data: reprocess window",
        "dbt models for the revenue dashboard", "Partition the events table by month",
        "Fix null handling in the customers snapshot"],
    ("perso", "recipe-box"): [
        "Shopping list from selected recipes", "Scale ingredients by servings", "Full-text search over recipes",
        "Share extension for Safari", "Photo cropping for recipe covers"],
    ("perso", "blog"): [
        "RSS feed with full content", "Open Graph images at build time",
        "Post: what I learned running Postgres at home", "Fix code block overflow on mobile"],
    ("perso", "dotfiles"): ["Neovim: switch to lazy.nvim", "tmux status line cleanup", "Git aliases and a better log format"],
    ("perso", "advent-of-code"): [
        "Day 7: parse the hands and rank them", "Day 10: flood fill inside the loop",
        "Day 17: Dijkstra with run-length state"],
}

# Prix par million de tokens (entrée, sortie, lecture du cache), pour la ligne de coût que Claude Code écrit.
PRICES = {"claude-fable-5-2": (8, 40, 0.20), "claude-opus-5-5": (4, 20, 0.20), "claude-sonnet-5-5": (2, 10, 0.10),
          "claude-haiku-5-5": (1, 5, 0.10)}


def history():
    rng = random.Random("historique")
    out = []
    for (profile, project), titles in HISTORY.items():
        pool = [s for s in SESSIONS if s["project"] == project]
        files = sorted({f for s in pool for f in s["files"]})
        cmds = sorted({c for s in pool for c in s["cmds"]})
        for title in titles:
            words = re.sub(r"[^a-z0-9 ]", "", title.lower()).split()
            work = profile == "work"
            out.append(dict(
                slug="h-" + "-".join(words[:6]), profile=profile, project=project, title=title, state="closed",
                branch=("fix/" if words[0] == "fix" else "feat/") + "-".join(words[:4]) if work else "main",
                model=rng.choices(list(PRICES), weights=[2, 6, 3, 1] if work else [2, 2, 5, 2])[0],
                turns=rng.randint(60, 190) if work else rng.randint(25, 90),
                # De 16 h à 29 jours, plus dense sur la dernière semaine.
                ago=int(960 + (29 * 1440 - 960) * rng.random() ** 1.6),
                prompt=f"{title}. Read the code involved first, then tell me your plan before you change anything.",
                files=files, cmds=cmds, follow=["Go ahead.", "Run the whole suite before you call it done."],
                summary=f"{title}: done, tests green."))
    return out


def all_sessions():
    return SESSIONS + history()


def sid(slug):
    return str(uuid.uuid5(NAMESPACE, slug))


def iso(ms):
    return datetime.fromtimestamp(ms / 1000, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.") + f"{ms % 1000:03d}Z"


def cwd_of(home, s):
    return str(home / "Code" / s["project"])


def project_dir(cwd):
    """Nom du dossier de projet de Claude Code : le chemin, chaque caractère hors [A-Za-z0-9] remplacé par un tiret."""
    return "".join(c if c.isalnum() else "-" for c in cwd)


def transcript(home, s, now_ms):
    rng = random.Random(s["slug"])
    session, cwd = sid(s["slug"]), cwd_of(home, s)
    turns = s["turns"]
    end = now_ms - s["ago"] * 60_000
    start = end - int(turns * rng.uniform(55, 95)) * 1000

    def tick():
        return None   # posé à la fin, une fois le nombre de lignes connu : la dernière tombe à l'heure voulue

    def uid():
        return str(uuid.UUID(int=rng.getrandbits(128), version=4))

    base = dict(sessionId=session, cwd=cwd, gitBranch=s["branch"], version=CC_VERSION)
    lines = []

    def user(text):
        lines.append(dict(base, type="user", uuid=uid(), timestamp=tick(), isMeta=False,
                          message=dict(role="user", content=text)))

    cached = [rng.randint(40_000, 90_000)]
    total = dict(inputTokens=0, outputTokens=0, cacheReadInputTokens=0, cacheCreationInputTokens=0)

    def assistant(text, tool=None):
        content = [dict(type="text", text=text)]
        tool_id = None
        if tool:
            tool_id = "toolu_" + uid().replace("-", "")[:24]
            content.append(dict(type="tool_use", id=tool_id, name=tool[0], input=tool[1]))
        created = rng.randint(1200, 7800)
        usage = dict(input_tokens=rng.randint(6, 40), output_tokens=rng.randint(250, 2600),
                     cache_read_input_tokens=cached[0], cache_creation_input_tokens=created)
        cached[0] = min(cached[0] + created + rng.randint(200, 1500), 380_000)
        for k, u in zip(total, usage.values()):
            total[k] += u
        lines.append(dict(base, type="assistant", uuid=uid(), timestamp=tick(),
                          message=dict(id="msg_" + uid().replace("-", "")[:24], role="assistant", model=s["model"],
                                       content=content, usage=usage)))
        return tool_id

    def result(tool_id, out):
        lines.append(dict(base, type="user", uuid=uid(), timestamp=tick(),
                          message=dict(role="user", content=[dict(type="tool_result", tool_use_id=tool_id, content=out,
                                                                  is_error=False)])))

    files, cmds = s["files"], s["cmds"]
    follow_at = {int(turns * (i + 1) / (len(s["follow"]) + 1)): f for i, f in enumerate(s["follow"])}
    user(s["prompt"])
    for i in range(turns):
        if i in follow_at:
            assistant(rng.choice(["Done. Tell me if you want it handled differently.",
                                  "That part is in place and the tests pass."]))
            user(follow_at[i])
        f = files[i % len(files)]
        path = f"{cwd}/{f}"
        kind = rng.choices(["read", "edit", "bash", "grep"], weights=[4, 4, 3, 1])[0] if i > 1 else "read"
        if kind == "read":
            t = assistant(f"Reading {f} to see how it fits with the rest.", ("Read", dict(file_path=path)))
            result(t, f"(contents of {f})")
        elif kind == "edit":
            t = assistant(f"Updating {f}.", ("Edit", dict(file_path=path, old_string="…", new_string="…")))
            result(t, f"The file {f} has been updated.")
        elif kind == "grep":
            word = Path(f).stem.split(".")[0]
            t = assistant(f"Looking for other uses of {word}.", ("Grep", dict(pattern=word, path=cwd)))
            result(t, f"{f}:12: {word}\n{files[0]}:48: {word}")
        else:
            c = cmds[i % len(cmds)]
            t = assistant("Running the checks.", ("Bash", dict(command=c, description="Run the checks")))
            result(t, "ok")
    if s["state"] != "busy":
        assistant(s["summary"])
    for i, line in enumerate(lines):
        line["timestamp"] = iso(int(start + (end - start) * i / (len(lines) - 1)))
    pin, pout, pread = PRICES[s["model"]]
    cost = (total["inputTokens"] * pin + total["outputTokens"] * pout + total["cacheReadInputTokens"] * pread
            + total["cacheCreationInputTokens"] * pin * 1.25) / 1e6
    lines.append(dict(type="ai-title", sessionId=session, aiTitle=s["title"]))
    lines.append(dict(type="cost-state", sessionId=session, totalCostUSD=round(cost, 4), modelUsage={s["model"]: total}))
    out = home / PROFILES[s["profile"]]["dir"] / "projects" / project_dir(cwd) / f"{session}.jsonl"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("".join(json.dumps(l, ensure_ascii=False) + "\n" for l in lines))


def make_home(home):
    now_ms = int(time.time() * 1000)
    for key, p in PROFILES.items():
        d = home / p["dir"]
        (d / "projects").mkdir(parents=True, exist_ok=True)
        (d / "sessions").mkdir(exist_ok=True)
        account = dict(oauthAccount=dict(accountUuid=p["account"], emailAddress=p["email"], userRateLimitTier=p["tier"],
                                         organizationName="Acme" if key == "work" else "Personal"))
        # `~/.claude` garde son compte dans `~/.claude.json`, les autres profils dans leur dossier.
        (home / ".claude.json" if p["dir"] == ".claude" else d / ".claude.json").write_text(json.dumps(account, indent=2))
    for s in all_sessions():
        Path(cwd_of(home, s)).mkdir(parents=True, exist_ok=True)
        transcript(home, s, now_ms)
    print(f"{len(all_sessions())} sessions dans {home}")


def live_sessions():
    return [s for s in SESSIONS if s["state"] in ("busy", "idle") or s["state"].startswith("waiting")]


def make_registry(home, pids):
    live = live_sessions()
    if len(pids) != len(live):
        sys.exit(f"{len(live)} processus attendus, {len(pids)} donnés")
    now_ms = int(time.time() * 1000)
    for s, pid in zip(live, pids):
        status, _, reason = s["state"].partition(":")
        entry = dict(pid=int(pid), sessionId=sid(s["slug"]), cwd=cwd_of(home, s), status=status, kind="interactive",
                     version=CC_VERSION, updatedAt=now_ms, statusUpdatedAt=now_ms - s["ago"] * 60_000)
        if reason:
            entry["waitingFor"] = reason
        (home / PROFILES[s["profile"]]["dir"] / "sessions" / f"{pid}.json").write_text(json.dumps(entry))
        # Une veille par session : sans elle, la fiche propose de rouvrir la session.
        watches = home / "Library/Application Support/AgentCompanion/rewake"
        watches.mkdir(parents=True, exist_ok=True)
        (watches / str(pid)).write_text(f"{pid} {sid(s['slug'])}")


def quota_curve(rng, now_ms, days, weekly_now, session_now, weekly_reset_in_h, session_reset_in_min):
    """Relevés toutes les dix minutes : la fenêtre de 5 h monte pendant le travail puis repart de zéro, la semaine
    monte par paliers jusqu'à sa valeur du moment."""
    step = 600_000
    n = days * 24 * 6
    weekly_reset = now_ms + weekly_reset_in_h * 3_600_000
    week_ms = 7 * 24 * 3_600_000
    rows, five = [], 0.0
    five_reset = now_ms + session_reset_in_min * 60_000 - (n * step // (5 * 3_600_000) + 1) * 5 * 3_600_000
    for i in range(n + 1):
        at = now_ms - (n - i) * step
        while at >= five_reset:
            five_reset += 5 * 3_600_000
            five = 0.0
        hour = datetime.fromtimestamp(at / 1000).hour
        working = 9 <= hour < 19 and datetime.fromtimestamp(at / 1000).weekday() < 5
        five = min(96.0, five + (rng.uniform(0.4, 2.6) if working else rng.uniform(0, 0.15)))
        cycle_start = weekly_reset - week_ms
        while at < cycle_start:
            cycle_start -= week_ms
        elapsed = (at - cycle_start) / week_ms
        now_elapsed = (now_ms - (weekly_reset - week_ms)) / week_ms
        in_current = at >= weekly_reset - week_ms
        target = weekly_now * (elapsed / now_elapsed) ** 1.15 if in_current else 78.0 * elapsed ** 1.1
        weekly = max(0.0, min(99.0, target + math.sin(i / 9) * 0.6))
        rows.append((at, "five_hour", five, five_reset))
        rows.append((at, "seven_day", weekly, cycle_start + week_ms))
    # Le cycle de 5 h en cours finit sur la valeur voulue à l'écran : ses relevés sont mis à l'échelle.
    current = [i for i, r in enumerate(rows) if r[1] == "five_hour" and r[3] == rows[-2][3]]
    scale = session_now / max(rows[current[-1]][2], 0.1)
    for i in current:
        at, w, u, reset = rows[i]
        rows[i] = (at, w, min(99.0, u * scale), now_ms + session_reset_in_min * 60_000)
    rows[-1] = (now_ms, "seven_day", weekly_now, weekly_reset)
    return rows


def seed_db(home):
    db = sqlite3.connect(home / "Library/Application Support/AgentCompanion/agent-companion.sqlite", timeout=30)
    now_ms = int(time.time() * 1000)
    profile_id = {}
    for key, p in PROFILES.items():
        row = db.execute("SELECT id FROM profiles WHERE config_dir LIKE ?", ("%/" + p["dir"],)).fetchone()
        if not row:
            sys.exit(f"profil {p['dir']} absent de la base : le démon a-t-il fini son premier passage ?")
        profile_id[key] = row[0]
    missing = [s["slug"] for s in all_sessions()
               if not db.execute("SELECT 1 FROM sessions WHERE id=? AND message_count > 0", (sid(s["slug"]),)).fetchone()]
    if missing:
        sys.exit(f"{len(missing)} sessions pas encore ingérées, dont {missing[0]}")
    with db:
        for s in SESSIONS:
            session, at = sid(s["slug"]), now_ms - s["ago"] * 60_000
            fields = dict(summary=s["summary"], journal="\n".join(s["journal"]), tags=", ".join(s["tags"]))
            for field, value in fields.items():
                db.execute("INSERT OR REPLACE INTO text_fields(session_id, field, generated_value, generated_at) VALUES(?,?,?,?)",
                           (session, field, value, at))
            db.execute("DELETE FROM open_points WHERE session_id=?", (session,))
            for text in s.get("checked", []):
                db.execute("INSERT INTO open_points(session_id, text, origin, done, created_at, done_at) VALUES(?,?,'machine',1,?,?)",
                           (session, text, at, at))
            for text in s["points"]:
                db.execute("INSERT INTO open_points(session_id, text, origin, created_at) VALUES(?,?,'machine',?)",
                           (session, text, at))
            if s.get("archived"):
                db.execute("UPDATE sessions SET archived_at=? WHERE id=?", (at + 60 * 60_000, session))
            if s.get("pinned"):
                db.execute("UPDATE sessions SET pinned=1 WHERE id=?", (session,))
            if s["state"].startswith("asleep"):
                cwd, config = cwd_of(home, s), str(home / PROFILES[s["profile"]]["dir"])
                db.execute("""INSERT OR REPLACE INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id, reason, freed_bytes)
                              VALUES(?,?,?,?,?,?,?)""",
                           (session, at + 20 * 60_000, f"cd '{cwd}' && CLAUDE_CONFIG_DIR='{config}' claude --resume '{session}'",
                            cwd, profile_id[s["profile"]], s["state"].split(":")[1], s["freed"] * 1_000_000))
        # Réveil programmé d'une session endormie (`ScheduledWake`) : dans `wake` minutes.
        plans = [dict(session=sid(s["slug"]), at=now_ms + s["wake"] * 60_000, createdAt=now_ms) for s in SESSIONS if s.get("wake")]
        db.execute("INSERT OR REPLACE INTO settings(key, value) VALUES('sessions.scheduled_wakeups', ?)", (json.dumps(plans),))
        # Heure de fermeture : les transcripts viennent d'être écrits, leur date dirait « à l'instant » partout.
        for s in all_sessions():
            if s["state"] == "closed" or s["state"].startswith("asleep"):
                last = now_ms - s["ago"] * 60_000
                db.execute("UPDATE sessions SET ended_at=? WHERE id=?", (last + (4 + s["turns"] % 9 * 17) * 60_000, sid(s["slug"])))
        seed_week(db, now_ms)
        db.execute("DELETE FROM quota_readings")
        rng = random.Random("quotas")
        curves = dict(work=quota_curve(rng, now_ms, 9, weekly_now=61.0, session_now=72.0, weekly_reset_in_h=64, session_reset_in_min=96),
                      perso=quota_curve(rng, now_ms, 9, weekly_now=23.0, session_now=18.0, weekly_reset_in_h=118, session_reset_in_min=203))
        for key, rows in curves.items():
            db.executemany("""INSERT INTO quota_readings(profile_id, "window", utilization, resets_at, source, read_at, account_uuid)
                              VALUES(?,?,?,?,'endpoint',?,?)""",
                           [(profile_id[key], w, round(u, 1), reset, at, PROFILES[key]["account"]) for at, w, u, reset in rows])
    print(f"base garnie : {len(SESSIONS)} fiches, {sum(len(r) for r in curves.values())} relevés")


def seed_week(db, now_ms):
    """Récap de la semaine : endormissements, réveils et processus restants arrêtés, inventés sur sept jours."""
    tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if not {"sleep_history", "leftover_kills"} <= tables:
        return
    day = 86_400_000
    rng = random.Random("semaine")
    db.execute("DELETE FROM sleep_history")
    db.execute("DELETE FROM leftover_kills")
    db.execute("INSERT OR REPLACE INTO settings(key, value) VALUES('sleep_history.since', ?)", (str(now_ms - 30 * day),))
    ids = [sid(s["slug"]) for s in all_sessions()]
    for i in range(14):
        at = now_ms - int(rng.uniform(0.1, 6.8) * day)
        reason = "manual" if i % 3 == 0 else "auto"
        db.execute("INSERT INTO sleep_history(at, session_id, event, reason, freed_bytes) VALUES(?,?,'sleep',?,?)",
                   (at, ids[i % len(ids)], reason, int(rng.uniform(0.9, 3.4) * 1024 ** 3)))
    for i in range(9):
        db.execute("INSERT INTO sleep_history(at, session_id, event) VALUES(?,?,'wake')",
                   (now_ms - int(rng.uniform(0.1, 6.5) * day), ids[i % len(ids)]))
    for i, (name, procs, mb) in enumerate([("node", 4, 1450), ("vite", 3, 620), ("chrome-headless-shell", 9, 2100),
                                            ("python3", 1, 180), ("esbuild", 2, 240), ("next-server", 4, 1310)]):
        db.execute("""INSERT INTO leftover_kills(at, pid, proc_start, name, command, session_id, freed_bytes, rss_bytes, processes, reason)
                      VALUES(?,?,?,?,?,?,?,?,?,?)""",
                   (now_ms - int(rng.uniform(0.2, 6.6) * day), 41000 + i, 1000 + i, name, name, ids[i % len(ids)],
                    mb * 1024 ** 2, mb * 1024 ** 2, procs, "manual" if i % 2 else "auto"))


def trim(png, limit=None):
    """Retire le bas uni d'une capture : `sips` la rend en BMP (lignes brutes), la première ligne en partant du bas
    qui n'est pas d'une seule couleur donne la hauteur à garder. Avec `limit`, la capture est coupée plus haut, à la
    dernière ligne unie avant cette hauteur : entre deux blocs, jamais au travers de l'un d'eux."""
    with tempfile.TemporaryDirectory() as tmp:
        bmp = os.path.join(tmp, "capture.bmp")
        subprocess.run(["sips", "-s", "format", "bmp", png, "--out", bmp], check=True, capture_output=True)
        data = open(bmp, "rb").read()
    offset, = struct.unpack_from("<I", data, 10)
    width, height = struct.unpack_from("<ii", data, 18)
    bpp, = struct.unpack_from("<H", data, 28)
    if bpp not in (24, 32):
        sys.exit(f"{png} : format BMP inattendu ({bpp} bits)")
    # Hauteur négative : les lignes sont rangées de haut en bas.
    top_down, height = height < 0, abs(height)
    px = bpp // 8
    row = (width * px + 3) // 4 * 4

    def uniform(from_top):
        y = from_top if top_down else height - 1 - from_top
        line = data[offset + y * row: offset + y * row + width * px]
        return line == line[:px] * width

    blank = 0
    while blank < height and uniform(height - 1 - blank):
        blank += 1
    keep = min(height, height - blank + 48)   # 24 points de marge sous le contenu
    if limit and limit < keep:
        keep = next((y for y in range(limit, 0, -1) if uniform(y - 1)), limit)
    if keep < height:
        # Un décalage de 0 veut dire « centré » pour sips : 1 garde le haut de l'image.
        subprocess.run(["sips", "-c", str(keep), str(width), "--cropOffset", "1", "0", png], check=True, capture_output=True)
    print(f"{os.path.basename(png)} : {width} x {keep}")


def main():
    args = sys.argv[1:]
    if args[:1] == ["vivantes"]:
        print("\n".join(str(s["mem"]) for s in live_sessions()))
    elif args[:1] == ["id"] and len(args) == 2:
        print(sid(args[1]))
    # Chemins tels que donnés, sans résoudre les liens : l'app abrège en « ~ » ce qui commence par le dossier personnel.
    elif args[:1] == ["home"] and len(args) == 2:
        make_home(Path(os.path.abspath(args[1])))
    elif args[:1] == ["registre"] and len(args) >= 2:
        make_registry(Path(os.path.abspath(args[1])), args[2:])
    elif args[:1] == ["base"] and len(args) == 2:
        seed_db(Path(os.path.abspath(args[1])))
    elif args[:1] == ["profils"] and len(args) == 2:
        print(":".join(os.path.join(os.path.abspath(args[1]), p["dir"]) for p in PROFILES.values()))
    elif args[:1] == ["rogner"] and len(args) in (2, 3):
        trim(args[1], int(args[2]) if len(args) == 3 else None)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
