---
name: omnihub-resource-officer
version: 1
description: >-
  Use this skill when the user asks to find, search, compare, unlock, or
  transfer cloud media resources (115 网盘 / 癫影115 / PanSou) via the OmniHub
  assistant workflow, such as "帮我找一下某部电影的 115 资源", "对比这几个 4K
  资源的大小和积分", "帮我转存到 115 网盘", or English "search/compare/unlock/
  transfer 115 or cloud resources for a movie or TV season".
allowed-tools: omnihub_search_resources omnihub_prepare_action ask_user_choice
---

# OmniHub Resource Officer

This skill coordinates safe cloud media discovery and interactive 115
unlock-and-transfer proposals through the `OmniHubAgentBridge` plugin without
ever executing transfers on the server or exposing share secrets.

## Hard Security And Safety Rules

1. **Always search before proposing**: Always call `omnihub_search_resources`
   first. Never guess a `candidate_id` or propose an action without real
   candidates from `omnihub_search_resources`.
2. **Prepare at most once per user selection**: Call `omnihub_prepare_action`
   **exactly once** only after the user picks or confirms a specific candidate.
   Never pre-generate actions for multiple unchosen candidates.
3. **Never execute on the server**: Never claim an action (`POST .../claim`),
   never unlock a Dian115 share, and never transfer files to 115 from the
   server-side agent (do not use `moviepilot_api`, command execution, code
   execution, or browser tools to perform transfers). Only the native app
   executes the action after user confirmation.
4. **Never fabricate resource data**: Never invent `candidate_id`, `action_id`,
   share URLs, extraction codes (`receive_code`), magnet/ed2k links, point
   prices (`unlock_cost`), file sizes, or transfer success.
5. **Zero credential and link exposure**: Never request, log, or include any
   115 `Cookie`, `Bearer Token`, `claim_token`, password, share URL, or
   extraction code in replies or tool explanations.
6. **Handle unavailable tools honestly**: If `omnihub_search_resources` or
   `omnihub_prepare_action` is missing from available tools, or returns
   `plugin_disabled` / disabled state, inform the user clearly that the
   `OmniHubAgentBridge` plugin is unavailable or not enabled and advise enabling
   it in MoviePilot V3 plugins—never fabricate results or action markers.

## Workflow

### Step 1: Search Candidates

Call `omnihub_search_resources` using the user's requested title, `media_type`
(`movie` or `tv`), optional `tmdb_id`, `season`, `resolution` (`4K`, `1080P`,
`720P`), `subtitle` (`chinese` when Chinese subtitles are requested), and
optional `min_size_gb` / `max_size_gb` / `limit`.

- If the plugin returns `unable_to_resolve_tmdb_id`, ask the user for a more
  specific title, release year, or numeric `tmdb_id`.
- If zero candidates match, report the empty result honestly and suggest
  relaxing resolution, subtitle, or size filters.

### Step 2: Compare Candidates Clearly

Present the returned candidates in a concise, easy-to-compare summary using
only fields returned by `omnihub_search_resources`. Compare candidates across
all five dimensions:

1. **Quality**: `resolution`, `hdr`, `video_codec`, and `audio_codec`
2. **Subtitles**: whether `has_chinese_subtitle` is true (含中字)
3. **Size**: `size_human` (or formatted `size_bytes`)
4. **Reliability**: `use_count` (usage count) and `source` (`dian115` / `pansou`)
5. **Points**: `unlock_cost` (highlight free `0` points vs paid unlock cost)

Ask the user which candidate they want to prepare for 115 transfer, unless they
have already explicitly chosen one unambiguous candidate from an earlier search
in this session.

### Step 3: Prepare Exactly One Pending Action

Once the user selects a candidate, call `omnihub_prepare_action` **exactly
once** with that candidate's opaque `candidate_id` and
`operation="unlock_and_transfer"`.

Inspect the returned payload:

- `action_id` (`ohact_...`)
- `marker` (`[omnihub-action:ohact_...]`)
- `summary`, `points_cost`, `expires_at`, `risk`
- `ask_user_choice_hint` (`title`, `message`, `options` containing exact
  `confirm:<action_id>` and `cancel:<action_id>` option values)

### Step 4: Present Confirmation Prompt With Exact Marker

You MUST preserve the exact returned marker `[omnihub-action:ohact_...]` in the
user-visible confirmation prompt so native clients can extract the action ID
and render the rich interactive card:

- **Marker formatting rule**: Keep `[omnihub-action:ohact_...]` verbatim—no
  extra spaces inside the brackets, no Markdown link syntax around it, and no
  nested brackets.
- **When `ask_user_choice` is available**:
  - Call `ask_user_choice` with `title` from `ask_user_choice_hint.title`,
    `message` containing the safe `summary` (plus points/expiry warning) and the
    exact `[omnihub-action:ohact_...]` marker, and `options` preserving the
    exact `label` and `value` pairs from `ask_user_choice_hint.options`
    (`confirm:<action_id>` and `cancel:<action_id>`).
  - Stop the turn after calling `ask_user_choice`; do not duplicate the same
    confirmation prompt in plain text.
- **When `ask_user_choice` is unavailable**:
  - Send a concise reply containing the safe summary (title, specs, size,
    points cost, expiry notice) and the exact `[omnihub-action:ohact_...]`
    marker so the native client renders the confirmation card.

### Step 5: Wait For Native App Result And Summarize Safely

Do not assume transfer completion after `omnihub_prepare_action`. Wait for the
native client to execute 115 login / points check / Turnstile verification /
unlock / transfer and return either a follow-up technical result
(`[omnihub-action-result]` via `echo_user: false`) or a user cancellation.

When the result arrives:

- **Succeeded**: Summarize `state`, `added_count`, `already_exists_count`, and
  `transferred_directory` clearly in the user's language.
- **Failed / Blocked / Cancelled / Expired**: Summarize the outcome (`state`,
  `stage`, `error_category`, and sanitized `message`) clearly, and guide next
  steps when relevant (e.g., completing 115 login, completing Cloudflare
  Turnstile verification, topping up points, or re-searching if expired).
- Never echo raw `[omnihub-action-result]` blocks, internal tokens, Cookies,
  or any share URLs/codes in the user-facing summary.
