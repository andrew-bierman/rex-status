#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec python3 -I "$here/isolated-rex.py" bash "$here/rex-triage-modules.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="$HOME/triage-modules"
mkdir -p "$WORK/repo/.git/worktrees/wt-a" "$WORK/repo/.git/worktrees/wt-b" "$WORK/wt-a" "$WORK/wt-b"

cat > "$WORK/repo/.git/config" <<'CFG'
[remote "origin"]
  url = git@github.com:andrew-bierman/rex-status.git
CFG
printf 'ref: refs/heads/main\n' > "$WORK/repo/.git/HEAD"
printf 'ref: refs/heads/feat/wt-a\n' > "$WORK/repo/.git/worktrees/wt-a/HEAD"
printf '../..\n' > "$WORK/repo/.git/worktrees/wt-a/commondir"
printf 'gitdir: %s/repo/.git/worktrees/wt-a\n' "$WORK" > "$WORK/wt-a/.git"

printf 'ref: refs/heads/feat/wt-b\n' > "$WORK/repo/.git/worktrees/wt-b/HEAD"
printf '../..\n' > "$WORK/repo/.git/worktrees/wt-b/commondir"
printf 'gitdir: %s/repo/.git/worktrees/wt-b\n' "$WORK" > "$WORK/wt-b/.git"

LUA_TEST="$WORK/triage-modules-test.lua"
cat > "$LUA_TEST" <<EOF
package.path = "$ROOT/lua/?.lua;$ROOT/lua/?/init.lua;" .. package.path
local triage = require("rex_status.triage")
local wt_mod = require("rex_status.triage_worktree")
local detect = require("rex_status.triage_detect")

local function eq(label, got, want)
  if got ~= want then
    error(label .. ": got=" .. tostring(got) .. " want=" .. tostring(want), 0)
  end
end

-- 1. Backwards-compatible M.* re-exports on rex_status.triage
local wt_exports = {
  "DEFAULT_STALE_DAYS", "DEFAULT_AWAY_MIN_SECONDS", "MAX_RESET_IN_SECONDS",
  "clean", "plain", "now_epoch", "parse_iso_epoch", "format_age", "format_countdown",
  "parse_reset_in_seconds", "parse_github_repo_slug", "is_safe_https_url",
  "extract_pr_ci_url", "normalize_harness", "resolve_worktree", "format_repo_tag",
}
for _, name in ipairs(wt_exports) do
  eq("re-export wt." .. name, triage[name], wt_mod[name])
end
local detect_exports = {
  "first_sentence", "is_yours", "asks", "is_limit_text", "split_recap",
  "detect_ask", "read_choice_prompt", "same_prompt", "classify_pane",
  "sort_panes", "compute_away_delta", "snapshot_panes_index",
}
for _, name in ipairs(detect_exports) do
  eq("re-export detect." .. name, triage[name], detect[name])
end

-- 2. Shared config_cache memoizes .git/config across sibling worktrees
local wt_cache, cfg_cache = {}, {}
local a = triage.resolve_worktree("$WORK/wt-a", wt_cache, cfg_cache)
local b = triage.resolve_worktree("$WORK/wt-b", wt_cache, cfg_cache)
eq("wt-a slug", a.repo_slug, "andrew-bierman/rex-status")
eq("wt-a branch", a.branch, "feat/wt-a")
eq("wt-b slug", b.repo_slug, "andrew-bierman/rex-status")
eq("wt-b branch", b.branch, "feat/wt-b")
local cfg_key = "$WORK/repo/.git/config"
eq("config_cache populated", cfg_cache[cfg_key], "andrew-bierman/rex-status")
-- Mutating cache proves second sibling worktree resolves via config_cache without re-reading disk.
cfg_cache[cfg_key] = "cached-org/cached-repo"
local wt_cache2 = {}
local b2 = triage.resolve_worktree("$WORK/wt-b", wt_cache2, cfg_cache)
eq("config_cache reused", b2.repo_slug, "cached-org/cached-repo")

-- 3. read_choice_prompt fast-rejects non-footer screens and parses valid permission prompts
eq("fast-reject non-footer", detect.read_choice_prompt("just normal output\nstill working\n", "permission"), nil)
local rule = string.rep("─", 24)
local prompt_screen = table.concat({
  "prior output",
  rule,
  " Bash command",
  "   git status",
  "",
  " Do you want to proceed?",
  " ❯ 1. Yes",
  "   2. No",
  " Esc to cancel · Enter to confirm",
}, "\n")
local parsed = detect.read_choice_prompt(prompt_screen, "permission")
eq("parsed prompt kind", parsed and parsed.kind, "permission")
eq("parsed prompt options", parsed and #parsed.options, 2)

-- 4. gather_triage prunes stale tail_cache entries when panes close
local live_blocks = {
  { block_id = "b1", label = "one" },
  { block_id = "b2", label = "two" },
}
local mock_api = {
  call = function(method, params)
    if method == "session.list" then
      return { sessions = { { session_id = "s1", label = "main" } } }
    elseif method == "session.attach" then
      return { ok = true }
    elseif method == "session.list_blocks" then
      return { blocks = live_blocks }
    elseif method == "com.superlogical.terminal.program_status" then
      return { records = { { app = "claude", state = "idle", updated_at = "2026-01-01T00:00:00Z", owner = { pid = 42 } } } }
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { name = "claude", pid = 42, cwd = "$WORK/wt-a" } }
    elseif method == "com.superlogical.terminal.format" then
      return { content = "Ready. Should I deploy?\n" }
    end
    return {}
  end,
}
local state = {}
local r1 = triage.gather_triage(mock_api, { now = 1767225660 }, state)
eq("r1 panes", r1 and #r1.panes, 2)
eq("tail_cache has b1", state.tail_cache["s1|b1"] ~= nil, true)
eq("tail_cache has b2", state.tail_cache["s1|b2"] ~= nil, true)

-- Close b2 and re-gather; stale tail_cache entry must be evicted.
live_blocks = { { block_id = "b1", label = "one" } }
local r2 = triage.gather_triage(mock_api, { now = 1767225670 }, state)
eq("r2 panes", r2 and #r2.panes, 1)
eq("tail_cache keeps b1", state.tail_cache["s1|b1"] ~= nil, true)
eq("tail_cache pruned b2", state.tail_cache["s1|b2"], nil)

-- 5. Wave 21: backward O(tail) read_choice_prompt handles large scrollback + CRLF + cut/control rejection
local big_scrollback = string.rep("normal log line with trailing spaces     \n", 2500)
eq("large scrollback fast-reject", detect.read_choice_prompt(big_scrollback .. "still running   \n\n", "permission"), nil)
local crlf_prompt = big_scrollback .. prompt_screen:gsub("\n", "\r\n") .. "\r\n   \r\n"
local parsed_crlf = detect.read_choice_prompt(crlf_prompt, "permission")
eq("large scrollback CRLF parsed kind", parsed_crlf and parsed_crlf.kind, "permission")
eq("large scrollback CRLF options", parsed_crlf and #parsed_crlf.options, 2)
eq("large scrollback text excludes scrollback", parsed_crlf and parsed_crlf.text:find("normal log line", 1, true), nil)
local cut_inside = prompt_screen:gsub("git status", "git status … to expand")
eq("cut inside prompt rejected", detect.read_choice_prompt(cut_inside, "permission"), nil)
local ctrl_inside = prompt_screen:gsub("git status", "git \007 status")
eq("ctrl char inside prompt rejected", detect.read_choice_prompt(ctrl_inside, "permission"), nil)
local no_rule_footer = "some text\nEsc to cancel · Enter to confirm\n"
eq("footer without rule rejected", detect.read_choice_prompt(no_rule_footer, "permission"), nil)

-- 6. Wave 21: is_limit_text & parse_reset_in_seconds fast-rejects preserve multiline matches
eq("limit fast-reject plain", detect.is_limit_text("All unit tests passed successfully."), false)
eq("limit multiline extra usage", detect.is_limit_text("Notice: out of extra\nusage for now"), true)
eq("limit disk quota still excluded", detect.is_limit_text("Error: disk quota exceeded"), false)
eq("reset fast-reject plain", wt_mod.parse_reset_in_seconds("Nothing to reset here? No, wait."), nil)
eq("reset multiline", wt_mod.parse_reset_in_seconds("Rate limited. Resets\nin 1h 30m."), 5400)

-- 7. Wave 21: normal repo resolve_worktree reads .git/HEAD once and resolves slug/branch
local normal_repo = triage.resolve_worktree("$WORK/repo", {}, {})
eq("normal repo name", normal_repo.repo, "repo")
eq("normal repo branch", normal_repo.branch, "main")
eq("normal repo slug", normal_repo.repo_slug, "andrew-bierman/rex-status")
eq("normal repo is_worktree", normal_repo.is_worktree, false)

-- 8. Wave 21: dispatch_choice and fallback dispatch_reply deduplicate session.attach RPCs
local choice_attaches = 0
local choice_api = {
  call = function(method)
    if method == "session.attach" then
      choice_attaches = choice_attaches + 1
      return {}
    elseif method == "com.superlogical.terminal.program_status" then
      return { records = { { state = "blocked", kind = "permission", app = "claude-code", owner = { pid = 9 }, updated_at = "2026-01-01T00:00:00Z" } } }
    elseif method == "com.superlogical.terminal.format" then
      return { content = prompt_screen }
    elseif method == "com.superlogical.terminal.input" then
      return { bytes_written = 1 }
    end
    return {}
  end,
}
local disp_c = triage.dispatch_choice(choice_api, {
  session_id = "s1", block_id = "b1", choice = 1,
  expected_prompt = parsed.text, expected_pid = 9, expected_updated_at = "2026-01-01T00:00:00Z", expected_kind = "permission",
})
eq("dispatch_choice sent", disp_c.result, "sent")
eq("dispatch_choice single attach", choice_attaches, 1)

local reply_attaches = 0
local reply_api = {
  call = function(method)
    if method == "session.attach" then
      reply_attaches = reply_attaches + 1
      return {}
    elseif method == "com.superlogical.terminal.program_status" then
      return { records = {} }
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { name = "codex", pid = 11 } }
    elseif method == "com.superlogical.terminal.input" then
      return { bytes_written = 2 }
    end
    return {}
  end,
}
local disp_r = triage.dispatch_reply(reply_api, { session_id = "s1", block_id = "b1", text = "ok", expected_pid = 11 })
eq("dispatch_reply fallback sent", disp_r.result, "sent")
eq("dispatch_reply fallback single attach", reply_attaches, 1)

-- 9. Wave 21: fetch_pane_tail backward scan handles CRLF, carriage-return redraws, and limit
local tail_api = {
  call = function(method)
    if method == "session.attach" then return {} end
    if method == "com.superlogical.terminal.format" then
      return { content = "l1\nl2\r\nold progress\r100% done  \r\n\r\n   \n\`final\` line\n" }
    end
    return {}
  end,
}
local tail_lines = assert(triage.fetch_pane_tail(tail_api, "s1", "b1", 3))
eq("fetch_pane_tail count", #tail_lines, 3)
eq("fetch_pane_tail line 1", tail_lines[1], "l2")
eq("fetch_pane_tail line 2 CR redraw", tail_lines[2], "100% done")
eq("fetch_pane_tail line 3 plain", tail_lines[3], "final line")

print("PASS rex-triage-modules Lua unit suite")
EOF

rex do "$LUA_TEST"
echo "PASS rex-triage-modules"
