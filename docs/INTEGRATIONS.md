# Integrations

## Omnigent conversation status

Run `bin/rex-omni status --server http://127.0.0.1:6767 <conversation-id>` with Python 3 on Linux or macOS. Supply the local Omnigent server's port and a full conversation ID. The command checks the server's OpenAPI document for the snapshot flags, then reads cached or persisted session status and runner reachability with a bounded GET. It makes direct loopback requests and rejects redirects.

Success prints one JSON object with `id`, `harness`, `status`, `runner_online`, `updated_at`, `checked_at`, and `source`. `runner_online` is `true`, `false`, or `null` (unknown). `updated_at` is the server's Unix timestamp in seconds or `null`. `checked_at` is the local check time in UTC and `source` is `omnigent`. Exit codes are 0 for success, 1 for a missing conversation, 2 for invalid arguments, and 3 for an unavailable or incompatible server. Errors use stderr.

## Pigeon session status

`bin/rex-pigeon-status` inspects local Rex sessions and posts content-free HMAC-SHA256-signed status transitions (`rex.session.working`, `rex.session.idle`, `rex.session.limit_hit`, `rex.session.limit_reset`, `rex.session.exited`) and periodic heartbeats (`rex.session.heartbeat`) to a Pigeon webhook source. Payloads are strictly schema-allowlisted to `host`, `session_id`, `harness`, `state`, and UTC timestamps (`observed_at`, `state_changed_at`, optional `previous_state`/`reset_at`), and never transmit screen text, session labels, titles, repo names, or PR metadata.

## Local agent triage, away-note, and TOCTOU-safe dispatch

`bin/rex-pigeon-status` also provides local-only triage and dispatch modes (no Pigeon secret required, nothing posted over the network, and content-free `triage-state.json` kept separate from `pigeon-state.json`):

- `bin/rex-pigeon-status --triage [--format json|text] [--away-min-seconds 300] [--stale-days 2]`: classifies agent panes into attention-sorted buckets (`needs_you`, `working`, `quiet`), detects permission/question prompts, ended-on-question / implicit asks, `! command` asks, and quota limits alongside persisted board/plugin health signals, resolves git worktrees (`<repo>.worktrees/<branch>` and `.git` `commondir`) back to `<repo>` + branch, and computes an away-note delta of what newly finished or needs attention since the previous view.
- Local quota telemetry is cached in `pigeon-quota-cache.json` under the state directory for 60s (`--quota-cache-ttl` / `quota_cache_ttl_s`, `0` disables), so a newly exhausted quota can take that long to show up from telemetry. An exhausted window that reaches its reset time is re-probed immediately.
- `bin/rex-pigeon-status --reply --session SID --block BID --text "..." [--expected-pid PID] [--expected-updated-at TS] [--expected-state STATE] [--expected-tail-hash SHA256]`: re-reads live pane state immediately before pasting a reply and aborts (exit `3`) if the agent exited, changed, or is blocked on a permission choice.
- `bin/rex-pigeon-status --choose --session SID --block BID --choice N --expected-prompt-hash SHA256 [--expected-pid PID] [--expected-updated-at TS] [--expected-kind permission|question]`: re-reads live `program_status` and screen text immediately before sending a single choice digit, aborting (exit `3`) if the prompt, owner, or timestamp changed.

### Rex Lua actions and Rex 1.1+ block integration

Loading `require("rex_status").setup(opts, ctx)` registers `rex_status_info`, `rex_status_triage`, `rex_status_reply`, and `rex_status_choose` on Rex 1.0.1+. When running on Rex Server 1.1+ where `rex.plugin` and `rex.block_type` are available, `setup()` also registers the `andrew-bierman.rex-status.triage` Lua block (`lua/rex_status/block.lua`) unless `opts.block = false`.
