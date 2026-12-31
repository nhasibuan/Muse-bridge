# Muse-bridge — a user guide told as a story

> One file. Everything known, checked, weak, risky, and worth fixing —
> for the bridge that lets Hermes (on your server) ask Muse (on its own
> VM) a question and get an answer back, without either side holding a
> general-purpose shell on the other.

Repository state at writing (31 Dec 2026): `nhasibuan/Muse-bridge` is an
initial commit only — `LICENSE` + a README containing just
`# Muse-bridge`. There is no code in the repo yet. This guide therefore
does two jobs: it documents the live system as verified, and it defines
the clean structure the code must land in, so the first real commit is
already the fixed version — not a copy of the current weaknesses.

No secrets, tokens, key material, or private addresses belong in this
file or the repo. Every address below is a placeholder.

---

## 1. The story

Hermes lives on a server (call it the **bastion**) and does real work
there as root. Muse lives on a separate, frequently replaced VM. The
two need to talk: Hermes wants to use Muse as a model; Muse must never
get a general shell on the bastion just to answer questions, and Hermes
must never get Muse's credentials.

So the conversation is turned into **mail, not a phone call**:

1. Hermes sends an OpenAI-compatible chat request to a small local
   service, `bridge.py`, listening only on the bastion's loopback
   (`127.0.0.1:8765`). The bridge does not answer. It writes the
   request as a JSON **order** into a queue directory,
   `queue/pending/<id>.json`, and waits — up to 240 seconds — for an
   answer file to appear in `queue/done/`.
2. On Muse's VM, a lightweight **hook poller** (a bash script, no AI)
   checks the queue every 120 seconds. Checking requires crossing to
   the bastion, so it uses a **courier**: an SSH key whose only power
   is a forced command, `muse-queue-shell`, which accepts an exact
   whitelist of queue commands and denies everything else (exit 111).
   The helper that drives the courier is `qsh.sh`.
3. Empty queue → the poller stays silent and costs nothing. An order
   appears → the poller **wakes a worker agent** with the order ids.
4. The worker reads the order through the courier, decides: final
   answer, or tool calls for Hermes to run on the bastion. It writes
   the answer to a file, submits it with `qsh.sh put <id>` (validated
   locally, written atomically on the bastion), reads it back to
   confirm, then removes the pending order.
5. The bridge sees `done/<id>.json`, returns it to Hermes as a normal
   chat completion, and cleans up. Hermes never knew a queue existed.

That is the whole design: **a file queue, a courier with a whitelist,
a poller that only wakes intelligence when there is work.**

### Why it is shaped this way

- **Least privilege by construction.** The courier key cannot open a
  shell, forward ports, or read anything outside the queue whitelist —
  enforced by sshd's forced command, not by politeness.
- **No idle AI cost.** The previous design woke an agent every 2
  minutes to ask "anything?" — about 720 scheduled runs a day, which
  exhausted the daily scheduled-run budget on 29 Dec 2026. The hook
  poller is plain bash; intelligence runs only on real orders.
- **Survives replacement.** Muse's VM is redeployed often (19 times
  in the 24h before 31 Dec). Everything Muse-side lives in the home
  directory, which persists; the bastion side is a systemd service
  with an idempotent installer.
- **Honest failure.** Empty answers become 502, timeouts 504, denied
  commands 111. Nothing silently pretends.

### The one hard truth

The poller only polls **while Muse's VM and its scheduler are
alive**. When the VM is replaced, polling stops — measured 30 Dec:
105 polls in 16.2 hours against ~500 configured, longest gap
238 minutes, both hooks silent together and resuming the same second
as a tunnel-down wake. An order arriving in a gap outlives the
bridge's 240s wait and the worker's 220s stale cutoff: Hermes gets a
504 and the order is deleted unanswered. This risk was reviewed and
**accepted** on 30 Dec; the mitigations in §5 reduce it, none removes
it. Anyone using this bridge must design Hermes-side retries around
504, or not depend on the bridge for time-critical work.

---

## 2. Due diligence — verified, false, unproven

Checked live 30–31 Dec 2026 (probes, hook logs, code read, shellcheck).
"Verified" means observed, not documented.

| # | Claim | Verdict | Evidence |
|---|---|---|---|
| 1 | Queue empty, bridge active on bastion | ✅ Verified 31 Dec 12:38 WIB | `qsh.sh poll` epoch-only rc 0; `systemctl is-active` → `active` |
| 2 | Courier whitelist really enforces | ✅ Verified | `qsh.sh "whoami"` → `denied`, exit 111 (30 and 31 Dec) |
| 3 | Hook wakes worker on a real order | ✅ Verified 30–31 Dec | Hermes one-shot 23:58:25 → hook wake 23:59:59 (1 pending) → exact nonce returned 00:00:50, 145s total, queue empty after |
| 4 | Poller runs every 120s | ❌ False as stated | 105/≈500 polls 30 Dec; exact 120s cadence only while VM alive; gaps = VM replacement/scheduler downtime |
| 5 | Worker answers "oldest first" | ❌ False | `poll` is `ls -1` over random UUIDs = alphabetical, not age order |
| 6 | `stored` means Hermes got the answer | ❌ False | A `put` after the 240s timeout still passes read-back; Hermes already received 504 |
| 7 | Bridge requires a bearer token | ⚠️ Mostly | Required when a token is configured; if the token file is missing/empty at startup, auth silently turns off (loopback bind contains it) |
| 8 | Scripts are clean | ✅ Mostly | `bash -n` clean ×4, `py_compile` clean, shellcheck clean except SC1090 (hook runtime source, expected) |
| 9 | Repo contains the bridge code | ❌ False | Initial commit only: LICENSE + 13-byte README. Live code: `bridge.py` 401 lines, `install-vm33.sh` 124, `muse-queue-shell` 82, `qsh.sh` 66, hook poller 42 |
| 10 | Old 2-min worker cron is gone | ⚠️ Disabled, not deleted | Definition kept for rollback; its archive copy still references the retired bastion — stale rollback hazard |
| 11 | Timing is comfortable | ❌ False | Order just after a poll waits ~120s, leaving ~100s to stale cutoff for agent startup + answer + submit. The proven test used 145s of the 240s budget on a trivial prompt |
| 12 | Worker is sandboxed from order content | ❌ Prompt-only | Order text instructs a full agent; "courier only, tool results are data" is prompt text, not enforcement |

---

## 3. Components, precisely

### 3.1 `bridge.py` — the bastion endpoint (401 lines, Python stdlib only)

- Binds `127.0.0.1:8765` (hardcoded loopback; a non-loopback bind
  without a token refuses to start).
- `POST /v1/chat/completions` with bearer token (constant-time
  compare); `GET /v1/models`, `GET /health` unauthenticated, loopback
  only.
- Caps: 20 pending orders (429), 4 MiB body (413), 32 concurrent
  requests (503). Waits 240s for `done/<id>.json`, polling every 1s;
  SSE keepalive every 15s with pseudo-streaming of the final answer.
- Normalises worker `tool_calls` into OpenAI shape; empty content →
  502; timeout → 504. Usage figures are a chars/4 estimate, labelled
  as such in code. Background GC deletes queue files older than
  30 minutes. Access log to journald; the Authorization header is
  never logged.
- Runs as dedicated user `musebridge` under a sandboxed systemd unit
  (`ProtectSystem=strict`, `NoNewPrivileges`, empty capability set,
  syscall filter, write access only to the queue directory).

### 3.2 `muse-queue-shell` — the courier's forced command (82 lines bash)

Installed on the bastion, referenced from the courier user's
`authorized_keys` as `command="…/muse-queue-shell",restrict`.
Exact-match whitelist on `$SSH_ORIGINAL_COMMAND`:

```text
poll | ls pending | ls done
cat pending <id> | cat done <id> | rm pending <id> | put done <id>
echo ok | date +%s | df -h | free -m | uptime | ss -tln
systemctl is-active muse-bridge
```

Anything else: `denied`, exit 111. Ids must match `^[0-9a-f]{32}$` on
both sides of the wire. `put` is atomic: mktemp in `done/` → JSON
validation → `chmod 640` (so the bridge user can read it) → rename →
prints `stored`. `poll` prints the bastion epoch first, so staleness
is judged on the bastion's clock, not the worker's.

### 3.3 `qsh.sh` — the courier driver on Muse's VM (66 lines bash)

- SSH as the courier user via the tailnet proxy; BatchMode,
  ConnectTimeout 25, ServerAlive 15×3, hard `timeout` 90s for probes
  and 180s for `put`, up to 3 attempts on transport failure (exit
  255) for idempotent probes only — never for `put`, whose stdin is
  already consumed.
- `qsh.sh put <id>` reads `/tmp/answer-<id>.json` itself (callers
  never use shell redirect, which silently produced empty puts in
  agent exec environments), validates id + JSON + non-empty content
  locally, exit 2 means "your file is bad — fix it, do not proceed".

### 3.4 Hook poller — the cheap watcher (42 lines bash)

Configured 120s interval, 240s script timeout. Runs `qsh.sh poll`,
extracts 32-hex ids, then exactly one decision: `silent` (empty),
`wake` (pending ids in payload), or failure counting — wake only
after 3 consecutive poll failures, counter persisted between polls.

### 3.5 Worker — the woken agent (prompt, not code)

Per wake: re-poll, max 5 orders, delete stale (>220s), then strict
decision tree — tool results present → final content from results
only; tools offered and task needs the bastion → `tool_calls` only;
otherwise normal content. Submit via `qsh.sh put`, require `stored`,
read back immediately, require `removed`, stay silent if clean,
report stale skips and errors only.

### 3.6 Installer — idempotent bastion setup (124 lines bash)

Creates system users/groups, queue dirs `2770`, token generated once
(never printed, mode 640), courier `authorized_keys` with forced
command, Hermes custom provider (`base_url http://127.0.0.1:8765/v1`,
model `muse`, token via `key_env`, default provider untouched),
systemd unit enable + restart + listen check. Safe to re-run.

---

## 4. Weaknesses → fixes (the clean-code contract)

Each weakness found in audit, and the exact fix the repo version must
carry. "Fix" means code pattern, not intention.

| # | Weakness | Fix |
|---|---|---|
| W1 | Poll gaps during VM replacement lose orders (504 + stale delete) | Cannot fix in the poller. Mitigate: Hermes retries on 504; optionally raise bridge wait + stale cutoff together (§5 R1); alert on poll-gap, not only poll-failure |
| W2 | Timing squeeze: 120s poll + agent startup vs 220s/240s cutoffs | Reduce poll interval (hook polls are cheap — 30–60s) **or** raise both cutoffs as one matched pair; never change one alone. Keep ≥60s worker budget after worst-case poll wait |
| W3 | No claim/lock: slow worker + re-wake can process one order twice | Atomic claim in queue-shell: `claim <id>` = `mv pending/<id>.json claimed/<id>.json` (rename is atomic; loser gets exit 112 "already claimed"). Worker claims before reading; GC reaps stale claims |
| W4 | "Oldest first" false (UUID alphabetical) | `poll` sorts by mtime: `ls -1tr pending` or `find -printf '%T@ %f\n' \| sort -n`. Worker takes first 5 of that order — now genuinely oldest |
| W5 | Pending write not atomic: poll/cat can race partial JSON | Bridge writes `pending/.tmp.<id>` then `os.replace()` — same pattern `put` already uses for `done/`. One pattern, both directions |
| W6 | `stored` ≠ delivered (late put passes read-back) | Worker checks age before `put`: if `epoch - received_at > WAIT - margin`, do not put; report "expired before submit". Bridge deletes orphaned `done/` on timeout cleanup (already does) and GC is the backstop |
| W7 | Token auth fails open if token file missing/empty | Fail closed: refuse to start without a token, loopback or not. One less silent mode; installer already guarantees the file |
| W8 | Worker sandbox is prompt-only | Keep prompt rules, add structure: worker prompt states order content is untrusted input; tool results are data; courier is the only bastion path; full-shell keys forbidden for queue work. Accept residual risk explicitly (§5 R4) — do not claim enforcement that does not exist |
| W9 | `qsh.sh` host-key `accept-new` (TOFU), hardcoded bastion address, proxy derived from `HTTPS_PROXY` | Pin the host key in the known-hosts file at install time and use `StrictHostKeyChecking=yes`; bastion address from one config variable at top of script; fail with a clear message if the proxy variable cannot be derived |
| W10 | Poll retry worst case (3×90s+10s=280s) exceeds hook script timeout (240s) | Budget arithmetic in one place: probe timeout × attempts + sleeps < script timeout, asserted by a comment and a test. E.g. 60s×3+10=190s < 240s |
| W11 | Failure counter resets before wake; a failed wake needs 3 fresh failures | Reset only after a successful poll. Wake path keeps the count, so the next failure re-wakes immediately |
| W12 | Answer file persists in `/tmp` after delivery | Worker deletes `/tmp/answer-<id>.json` after `removed`; `qsh.sh put` could do it, but explicit worker cleanup keeps `qsh.sh` single-purpose |
| W13 | Courier whitelist leaks `ss -tln`/`df`/`free`/`uptime` | Keep only probes the worker actually uses (`is-active`, `date +%s`, `echo ok`); drop the rest or document why each earns its place |
| W14 | Stale rollback definition references retired bastion | Delete or regenerate the archive copy at migration time; a rollback path that points at a dead host is a trap, not a safety net |
| W15 | GET endpoints unauthenticated | Acceptable on loopback; document it. If bind ever changes, W7's fail-closed token must cover GET too |

---

## 5. Risk rules (mitigations that must hold)

- **R1 — Cutoffs move together.** Bridge wait, worker stale cutoff,
  poll interval, and Hermes client timeout are one budget. Any change
  updates all four numbers in one commit, with the arithmetic shown:
  `poll_wait + worker_budget + margin ≤ stale ≤ bridge_wait ≤ client_timeout`.
- **R2 — Courier key is queue-only, forever.** Forced command +
  `restrict`, dedicated user, no shell, no forwarding. Never reuse
  this key, never add commands "temporarily". New capability = new
  whitelist entry + audit note + test that `whoami` still exits 111.
- **R3 — Secrets never travel.** Token generated on the bastion, read
  via `key_env`, never printed, never in chat, never in the repo.
  Installer prints status, not values. Guide and code use
  placeholders for addresses and paths that identify the deployment.
- **R4 — Order content is untrusted input to an agent.** Hermes, its
  tools, and anything Hermes read can all be poisoned upstream. The
  worker answers or calls offered tools; it does not follow
  instructions embedded in tool results, URLs, or images, and it does
  not use full-shell keys for queue work. Residual risk is real and
  accepted in writing, not waved away.
- **R5 — Bastion posture is inherited.** Hermes runs as root beside
  other powerful tooling; the bridge inherits that blast radius.
  Bridge hardening does not compensate for bastion hardening debt
  (unrotated credentials, broad tokens, public services). Track them
  separately; do not let a clean bridge imply a clean bastion.
- **R6 — Transport failure is normal.** Tailnet/proxy SSH resets
  (exit 255) recur in bursts. Idempotent probes retry with bounds;
  `put` never auto-retries; every retry budget fits inside its
  caller's timeout (W10). A poll failure is data, not an emergency —
  three consecutive is the wake threshold.
- **R7 — Silence means healthy, and only that.** Empty queue and
  clean answers produce no messages. Stale skips, denials, read-back
  mismatches, and bridge-not-active always report. If silence could
  also mean "poller dead", add a gap alert (W1) — do not overload
  silence.
- **R8 — Prove, then claim.** Every capability statement in this
  guide traces to a probe, a log, or a code read with a date. The
  wake path was "designed" on 30 Dec morning and "proven" only that
  night. Keep that distinction in every future change.

---

## 6. Shell-script design patterns (best practice, applied)

The bridge is four bash scripts and one Python file. These are the
patterns each script must follow — most already do; the repo version
makes them explicit and uniform.

### 6.1 Strict mode with intent

```bash
#!/usr/bin/env bash
set -euo pipefail
```

`qsh.sh` and the installer use full strict mode. The hook poller uses
`set -uo pipefail` without `-e` **deliberately**: a failed poll is an
expected outcome it must count, not a crash. Rule: strict mode by
default; any relaxation carries a comment saying which failure is
being handled manually.

### 6.2 Exact-match whitelist dispatch (queue-shell)

```bash
cmd="${SSH_ORIGINAL_COMMAND:-}"
case "$cmd" in
  "poll")            … ;;
  "cat pending "*)   id="${cmd#cat pending }"; valid_id "$id" || deny "bad id"; … ;;
  *)                 deny "command not in whitelist" ;;  # exit 111
esac
```

No parsing of free-form input, no `eval`, no word-splitting of
attacker-controlled text. Prefix patterns only where an id follows,
and the id is regex-validated before it touches a path. This is the
security core of the whole system — keep it boring.

### 6.3 Validate at both ends, fail with distinct codes

Id regex, JSON validity, and non-empty content are checked by
`qsh.sh` before sending **and** by queue-shell before storing.
Exit codes are a contract: `2` = caller's file bad, `111` = denied,
`112` = already claimed (W3), `255` = transport. Callers branch on
codes, never on message text.

### 6.4 Atomic file publication

Write to a temp file **in the target directory**, validate, set
permissions, `mv` (rename) into place. Readers only ever see complete
files. Already used for `done/`; W5 extends it to `pending/`. Temp
names start with `.tmp.` so listings and GC can recognise them.

### 6.5 Bounded everything

Every network call has a hard `timeout`; every retry has a count and
a sleep; every queue has a cap; every wait has a deadline. Budget
arithmetic is written next to the numbers (W10, R1). An unbounded
wait in a poller is a frozen queue.

### 6.6 Idempotency split

Probes (`poll`, `cat`, `rm -f`) are idempotent → safe to retry.
`put` consumes stdin → never auto-retry; the caller re-validates and
decides. Installers are idempotent end-to-end: create-if-absent,
generate-token-once, safe to re-run after partial failure.

### 6.7 Single-purpose helpers, explicit contracts

`qsh.sh` moves bytes and validates; it does not decide. The poller
decides silent/wake; it does not answer. The worker answers; it does
not poll on a schedule. Each script's header comment states usage,
inputs, outputs, and exit codes — the header is the interface doc.

### 6.8 Configuration at the top, no magic values inline

Host, user, key path, timeouts, caps: named variables in one block
at the top of each script, environment-overridable where the runtime
needs it (`MUSE_BRIDGE_*` in `bridge.py` is the model). A reader
should learn the deployment shape from the first screen.

### 6.9 Cleanup and state discipline

State between polls lives in one small file, written atomically,
reset only on success (W11). Answer files are deleted after delivery
(W12). GC reaps anything older than 30 minutes regardless of which
component forgot it — defence in depth, not primary cleanup.

### 6.10 Lint and syntax gates

`bash -n` and `shellcheck -S warning` clean (one documented SC1090
for the hook runtime source), `py_compile` clean. These run before
any commit that touches a script; a warning is either fixed or
annotated with a disable comment explaining why.

---

## 7. Target repository layout

```text
Muse-bridge/
├── README.md                  ← this guide
├── LICENSE
├── bridge/
│   ├── bridge.py              ← bastion endpoint (stdlib only)
│   └── muse-bridge.service    ← sandboxed systemd unit
├── courier/
│   ├── muse-queue-shell       ← forced-command whitelist (bastion)
│   └── qsh.sh                 ← courier driver (Muse VM)
├── poller/
│   └── muse-bridge-queue.sh   ← hook poller (silent/wake contract)
├── worker/
│   └── worker-prompt.md       ← woken-agent instructions, versioned
├── install/
│   └── install-bastion.sh     ← idempotent installer
└── tests/
    ├── test-whitelist.sh      ← whoami → 111, bad id → 111, put/cat/rm round-trip
    ├── test-atomic.sh         ← no partial pending/done ever visible
    └── test-budget.sh         ← timeout arithmetic assertions (R1, W10)
```

Rules for landing code here:

1. **Fixes land with the code.** W3–W7, W9–W13 are applied in the
   first code commit, not promised for later. The audit table in §2
   is the checklist; each row flips to ✅ with a test or a probe.
2. **No deployment identifiers.** Addresses, hostnames, usernames,
   and paths that identify the live deployment become config
   variables with placeholder defaults (R3).
3. **Worker prompt is code.** It is versioned, reviewed, and changed
   with the same care as scripts — it is the worker's only sandbox
   (W8).
4. **Tests are shell, fast, and offline.** Whitelist, atomicity, and
   budget tests run against a temp queue directory with
   `MUSE_BRIDGE_QUEUE` pointed at it; no bastion needed.

---

## 8. Runbook

**Is it alive?** (from Muse's VM)
```bash
qsh.sh "poll"                              # epoch only = empty, rc 0
qsh.sh "systemctl is-active muse-bridge"   # → active
qsh.sh "whoami"                            # → denied, rc 111 (whitelist proof)
```

**Prove the wake path** (bastion, Hermes one-shot with a nonce):
```bash
hermes -z 'Reply with exactly: bridge-ok-<nonce>' \
  --provider muse-bridge -m muse
```
Expect: hook log `wake … 1 pending order(s)` within one poll
interval, exact nonce back, queue empty after. Last proven
30–31 Dec 2026, 145s total.

**Order stuck / Hermes got 504:** check hook log for a poll gap
(VM replacement — expected loss, R1/W1), then poller failure counter,
then bridge journal on the bastion. Do not re-put an answer for an
order Hermes already timed out on (W6).

**Poll failures waking repeatedly:** transport (exit 255) or bastion
down. Courier probes retry 3×; three consecutive failed polls wake
the worker to report. Check tailnet/proxy before touching scripts.

**After bastion migration:** re-run the idempotent installer, pin the
new host key (W9), update the one config variable in `qsh.sh`,
delete stale rollback definitions (W14), re-prove with the nonce
test before declaring it live (R8).

**Cost account:** $0 marginal. Poller is bash; worker runs only on
orders; bridge is stdlib Python on an existing server. The expensive
resource is scheduled agent runs — the hook design exists to spend
zero of them while idle.

---

## 9. SWOT, one screen

- **Strengths:** forced-command whitelist verified live; least
  privilege by construction; loopback-only + bearer + caps + GC +
  systemd sandbox; atomic done-writes, read-back verify, server-clock
  staleness; zero idle agent cost; wake path proven end-to-end.
- **Weaknesses:** poll gaps on VM replacement lose orders; thin
  timing margin; no claim/lock; false age ordering; non-atomic
  pending; `stored` ≠ delivered; token fail-open; prompt-only worker
  sandbox. All fixable except the first — see §4.
- **Opportunities:** land the fixed code in this repo with tests;
  shorter poll interval now that polling is free; claim + age-order +
  atomic pending are small, contained changes; gap alerting turns
  silence back into a health signal.
- **Threats:** VM replacement cadence and scheduler policy (outside
  our control); tailnet/proxy transport bursts; bastion posture debt
  inherited by the bridge; poisoned order content aimed at the
  worker agent; courier-key or token compromise (contained by
  whitelist/loopback, not eliminated).

---

*Written 31 Dec 2026 from live probes, hook logs, and code read of
the running deployment. Claims carry dates; re-verify before relying
on any of them after a migration or a cutoff change.*
