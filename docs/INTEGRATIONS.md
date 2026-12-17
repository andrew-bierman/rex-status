# Integrations

## Omnigent conversation status

Run `bin/rex-omni status --server http://127.0.0.1:6767 <conversation-id>` with Python 3 on Linux or macOS. Supply the local Omnigent server's port and a full conversation ID. The command checks the server's OpenAPI document for the snapshot flags, then reads cached or persisted session status and runner reachability with a bounded GET. It makes direct loopback requests and rejects redirects.

Success prints one JSON object with `id`, `harness`, `status`, `runner_online`, `updated_at`, `checked_at`, and `source`. `runner_online` is `true`, `false`, or `null` (unknown). `updated_at` is the server's Unix timestamp in seconds or `null`. `checked_at` is the local check time in UTC and `source` is `omnigent`. Exit codes are 0 for success, 1 for a missing conversation, 2 for invalid arguments, and 3 for an unavailable or incompatible server. Errors use stderr.

## Pigeon session status

`bin/rex-pigeon-status` inspects local Rex sessions and posts content-free HMAC-SHA256-signed status transitions (`rex.session.working`, `rex.session.idle`, `rex.session.limit_hit`, `rex.session.limit_reset`, `rex.session.exited`) and periodic heartbeats (`rex.session.heartbeat`) to a Pigeon webhook source. Payloads are strictly schema-allowlisted to `host`, `session_id`, `harness`, `state`, and UTC timestamps (`observed_at`, `state_changed_at`, optional `previous_state`/`reset_at`), and never transmit screen text, session labels, titles, repo names, or PR metadata.
