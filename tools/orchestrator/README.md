# Orchestrator Worker Profiles

`run-agy` can dispatch one planned task to one of four worker profiles. The
profile decides which local CLI binary is launched, whether a `--model` flag is
passed, and which reasoning effort is applied by default.

Source of truth: `WORKER_PROFILE_SPECS` in
[`agy_runner.py`](agy_runner.py#L22-L59), profile resolution in
[`state.py`](state.py#L882-L940), and CLI help in
[`orchestrator.py`](orchestrator.py#L49-L56). This document mirrors that code;
if they disagree, the code wins.

## The four profiles

| Profile | Binary env var | Default binary | Model flag | Default effort |
| --- | --- | --- | --- | --- |
| `legacy` | `MOVIEPILOT_AGY` | `/opt/homebrew/bin/agy` | none passed | `medium` |
| `workbuddy_flash` | `MOVIEPILOT_AGY_WORKBUDDY` | `~/.local/bin/agy-ds` | none passed (model is session-pinned on the binary) | none (no `--effort` override) |
| `gemini4_high` | `MOVIEPILOT_AGY_GEMINI` | `~/.local/bin/agy-gemini` | `--model MOVIEPILOT_GEMINI_HIGH_MODEL` | `high` |
| `gemini4_xhigh` | `MOVIEPILOT_AGY_GEMINI` | `~/.local/bin/agy-gemini` | `--model MOVIEPILOT_GEMINI_XHIGH_MODEL` | `xhigh` |

Notes:

- `legacy` keeps the historical behavior: no forced `--model`, effort `medium`.
- `workbuddy_flash` never receives a `--model` or `--effort` flag by default.
  The profile records the expected session model `wb-deepseek-v4.1-flash` in
  state and events for observability only; it does not forward it to the binary.
- `gemini4_high` and `gemini4_xhigh` share one binary and differ only in the
  model they pass and their default effort.
- An explicit `--effort` overrides the profile default for any profile, and must
  be one of `low`, `medium`, `high`, `xhigh`, `max`.

## Environment variables

| Variable | Meaning | Default |
| --- | --- | --- |
| `MOVIEPILOT_AGY` | Legacy `agy` binary used by `legacy` | `/opt/homebrew/bin/agy` |
| `MOVIEPILOT_AGY_WORKBUDDY` | `agy-ds` binary used by `workbuddy_flash` | `~/.local/bin/agy-ds` |
| `MOVIEPILOT_AGY_GEMINI` | `agy-gemini` binary used by both Gemini profiles | `~/.local/bin/agy-gemini` |
| `MOVIEPILOT_GEMINI_HIGH_MODEL` | Model passed by `gemini4_high` | `gemini-4-hydrogen-high` |
| `MOVIEPILOT_GEMINI_XHIGH_MODEL` | Model passed by `gemini4_xhigh` | `gemini-4-hydrogen-xhigh` |
| `MOVIEPILOT_WORKBUDDY_HEALTH_URL` | WorkBuddy bridge health check URL (`http`/`https` only, no userinfo/fragments) | `http://192.168.50.81:8799/health` |
| `MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT` | WorkBuddy health check timeout in seconds (validated and clamped to `0.5..30`) | `3` |

Paths are `~`-expanded and read at dispatch time. `MOVIEPILOT_ORCHESTRATOR_DIR`
separately relocates the `.orchestrator/` runtime directory. Keep all of these
out of source control and out of logged output.

## Resolution precedence

`run-agy --worker-profile` resolves in this order:

1. explicit CLI `--worker-profile`
2. `task.worker_profile` from the plan
3. `legacy`

So when the CLI flag is omitted, `task.worker_profile` is used. If the plan task
also omits the field, the task is stored as `legacy` and runs as `legacy`.

The resolved profile is persisted on the task and repeated in launch events, so
the dashboard and `status --json` show which backend, model, and effort ran.

Guard rails enforced before launch:

- An explicit CLI profile that contradicts an explicitly routed non-legacy task
  profile is rejected with a `ValidationError`. An explicit flag may still
  override a task that left `worker_profile` at the `legacy` default.
- `fallback_profile` is plan metadata and must name a valid profile different
  from the task's own `worker_profile`; health failures are **not** silently
  downgraded or rerouted by default.

## WorkBuddy health preflight and controlled one-way fallback

### Read-only `health` command

Use the `health` subcommand to check the WorkBuddy bridge without requiring an
initialized run or task:

```bash
python3 tools/orchestrator/orchestrator.py health --worker-profile workbuddy_flash
```

- Sends a bounded HTTP `GET` request with `Accept: application/json` to
  `MOVIEPILOT_WORKBUDDY_HEALTH_URL` using `MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT`
  (default `3` seconds, clamped to `0.5..30`).
- Rejects non-`http`/`https` URLs, embedded userinfo credentials, fragments, and
  missing hosts; never attaches credentials, cookies, or bridge keys.
- Requires an HTTP `2xx` JSON object with `"ok": true`. Prints compact JSON
  with safe metadata (`ok`, `status_code`, `category`, `model` if present,
  `allowlist_count` if present) and never logs arbitrary response bodies. Exits
  nonzero when unhealthy or invalid.

### Preflight and `--fallback-on-health-failure`

- `run-agy` runs the WorkBuddy health preflight **only** when the resolved
  profile is `workbuddy_flash` (`gemini4_high`, `gemini4_xhigh`, and `legacy`
  never perform a WorkBuddy health check).
- **Default behavior (fail closed)**: without `--fallback-on-health-failure`, an
  unhealthy WorkBuddy bridge aborts before launching any worker binary and
  records a failed task event with a safe failure category and message. Health
  failures are never silently downgraded.
- **Opt-in fallback (`--fallback-on-health-failure`)**:
  - Allowed **only** when `task.fallback_profile` is configured on the task.
  - **One-way safety rule**: fallback is strictly one-way from
    `workbuddy_flash` to `gemini4_high` or `gemini4_xhigh`. Never falls back to
    `workbuddy_flash`, never falls back to `legacy`, and never downgrades a
    Gemini profile.
  - **Forbidden on resume**: never falls back when `--conversation` is
    present; cross-profile conversation resume remains forbidden.
  - **Single pre-launch attempt**: fallback occurs at most once before launch
    (no retry loops), safely updates the task's active `worker_profile`,
    `backend`, `model`, `fallback_from=workbuddy_flash`, and
    `health_failure_category`, and records both the fallback warning and launch
    events.

## Conversation resume is profile-bound

A conversation belongs to exactly one worker profile. Resuming with
`--conversation` is only allowed when the resolved profile equals the profile
stored on the task; any cross-profile resume is rejected before the binary is
launched. To change profiles for rework, start a fresh conversation on the new
profile instead of resuming the old one.

## When to use WorkBuddy

`workbuddy_flash` is for **low-risk, bounded work only**: small single-file
edits, mechanical refactors with explicit acceptance gates, and read-only
summaries of already-verified output. Its transport goes through a local bridge
that is intended for fast, narrow tasks, not for judgment calls.

Use `gemini4_high` (or `gemini4_xhigh` for the hardest reasoning) when any of
these apply: cross-cutting or multi-file changes, shared contract or protocol
changes, security or credential handling, ambiguous requirements, or anything
you would not want to redo if it were wrong. **Uncertainty defaults to Gemini 4
High** — routing to WorkBuddy is an explicit decision that must be justified in
`route_reason`, not a fallback for "looks simple".

## Safety defaults

- `--allow-all-tools` is opt-in and off by default. It forwards
  `--dangerously-skip-permissions` to the worker; never enable it globally, and
  never bake it into wrappers, plan fields, or CI defaults.
- Bridge keys, API keys, cookies, and Bearer tokens are never logged. Plans,
  events, stderr tails, and NDJSON logs pass through `redaction.py`, which
  strips secret-looking keys and token patterns before anything is written.
- Hidden reasoning and chain-of-thought text is suppressed rather than logged;
  only operational status, tool names, and final results are surfaced.
- Do not place credentials in prompts, plan fields, or `route_reason` —
  redaction is a safety net, not a substitute for keeping secrets out.

> **Caveat:** `workbuddy_flash` sends model context through the local
> bridge/NAS to its configured upstream model. Sensitive work — credentials,
> personal data, private instance URLs or tokens, unreleased security details —
> must not be routed to that profile.

## Example commands

One invocation per profile:

```bash
# legacy (default when no flag is passed)
python3 tools/orchestrator/orchestrator.py run-agy \
  --run-id RUN --task-id t-legacy --prompt-file prompt.txt

# workbuddy_flash
python3 tools/orchestrator/orchestrator.py run-agy \
  --run-id RUN --task-id t-wb --prompt-file prompt.txt \
  --worker-profile workbuddy_flash

# gemini4_high
python3 tools/orchestrator/orchestrator.py run-agy \
  --run-id RUN --task-id t-high --prompt-file prompt.txt \
  --worker-profile gemini4_high

# gemini4_xhigh
python3 tools/orchestrator/orchestrator.py run-agy \
  --run-id RUN --task-id t-xhigh --prompt-file prompt.txt \
  --worker-profile gemini4_xhigh
```

Omit `--worker-profile` to let the task's stored profile decide, and add
`--conversation <id>` only to resume a conversation created by that same
profile.

## Example plan

[`examples/plan-worker-profiles.json`](examples/plan-worker-profiles.json) shows
a two-task plan: a read-only `gemini4_high` audit followed by a read-only
`workbuddy_flash` summary that depends on it. Both scopes are empty, so nothing
implies a real file must change.

Profile fields accepted on a plan task, alongside the required `id`, `title`,
`depends_on`, `agent`, `write_scope`, `gates`, and `status`:

| Field | Type | Rules |
| --- | --- | --- |
| `worker_profile` | string | One of the four profiles; defaults to `legacy` |
| `fallback_profile` | string or null | Valid profile, must differ from `worker_profile` |
| `risk_flags` | list of strings | At most 32 entries, each 64 characters or fewer |
| `route_reason` | string or null | Trimmed to 240 characters, secrets redacted |

Only `agent: "agy"` tasks can be dispatched through `run-agy`; a non-empty
`write_scope` marks a writer and is serialized under the single-writer lock,
while an empty scope is treated as read-only.
