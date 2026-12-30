#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec python3 -I "$here/isolated-rex.py" bash "$here/rex-triage-e2e.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="$HOME/triage-e2e"
mkdir -p "$WORK/wt-empty-commondir/repo/.git/worktrees/wt1" "$WORK/wt-empty-commondir/checkout" "$WORK/w16-origin-repo/.git" "$WORK/w19-repo-b/.git"
printf 'ref: refs/heads/main\n' > "$WORK/w19-repo-b/.git/HEAD"

# 1. Exercise Lua 5.1 modules directly inside Rex's own Lua 5.1 VM (unit + mock Rex 1.1 rex.plugin/block_type).
LUA_TEST="$WORK/lua-triage-test.lua"
cat > "$LUA_TEST" <<EOF
package.path = "$ROOT/lua/?.lua;$ROOT/lua/?/init.lua;" .. package.path
local triage = require("rex_status.triage")
local block_mod = require("rex_status.block")
local init_mod = require("rex_status")

local function eq(label, got, want)
  if got ~= want then
    error(label .. ": got=" .. tostring(got) .. " want=" .. tostring(want), 0)
  end
end

-- Worktree path resolution
local wt = triage.resolve_worktree("/home/user/Code/rex-status.worktrees/feat-x/lua/rex_status")
eq("wt.repo", wt.repo, "rex-status")
eq("wt.branch", wt.branch, "feat-x")
eq("wt.is_worktree", wt.is_worktree, true)
eq("format_repo_tag non-default", triage.format_repo_tag("rex-status", "feat-x"), "rex-status@feat-x")
eq("format_repo_tag main", triage.format_repo_tag("rex-status", "main"), "rex-status")

-- parse_iso_epoch: offsets applied, impossible dates rejected, epoch range bounded
local iso_cases = {
  { "2026-01-01T00:00:00Z", 1767225600 },
  { "2026-01-01T00:00:00+05:00", 1767207600 },
  { "2026-01-01T00:00:00-05:00", 1767243600 },
  { "2026-01-01T00:00:00.123Z", 1767225600 },
  { "2024-02-29T00:00:00Z", 1709164800 },
  { "2026-02-29T00:00:00Z", nil },
  { "2026-13-01T00:00:00Z", nil },
  { "2026-02-30T00:00:00Z", nil },
  { "2026-01-01T25:00:00Z", nil },
  { "2026-01-01T00:00:60Z", nil },
  { "2026-01-01T00:00:00+25:00", nil },
  { "2001-01-01T00:00:00Z", 978307200 },
  { "2100-01-01T00:00:00Z", nil },
}
for _, c in ipairs(iso_cases) do
  eq("parse_iso_epoch " .. c[1], triage.parse_iso_epoch(c[1]), c[2])
end
eq("parse_iso_epoch lowercase z", triage.parse_iso_epoch("2026-01-01T00:00:00z"), 1767225600)
eq("parse_iso_epoch numeric", triage.parse_iso_epoch(1767225600), 1767225600)
eq("parse_iso_epoch negative", triage.parse_iso_epoch(-5), nil)

-- Ask and ! command detection
eq("asks ?", triage.asks("Shall I merge?"), true)
eq("asks implicit", triage.asks("Tell me which colour you want."), true)
eq("asks offer rejected", triage.asks("Tell me if you'd rather have it in green."), false)
local r1, t1 = triage.detect_ask("Done.\n\n\`\`\`\n! sh deploy.sh\n\`\`\`\n❯ \n")
eq("bang reason", r1, "bang_command")
eq("bang text", t1, "Run \`! sh deploy.sh\`")
local r_chrome, t_chrome = triage.detect_ask("Shall I merge now?\n" .. string.rep("═", 20) .. "\nshift+tab to cycle\n")
eq("chrome stripped reason", r_chrome, "question")
eq("chrome stripped text", t_chrome, "Shall I merge now?")
local r_codex, t_codex = triage.detect_ask("Should I run the suite?\n› \n")
eq("codex prompt stripped reason", r_codex, "question")
eq("codex prompt stripped text", t_codex, "Should I run the suite?")

-- Choice prompt parser
local rule = string.rep("─", 50)
local dashes = string.rep("╌", 50)
local perm = table.concat({
  rule,
  " Bash command",
  " Clean build",
  dashes,
  " rm -rf build",
  dashes,
  " Do you want to proceed?",
  " ❯ 1. Yes",
  "   2. No",
  " tab to amend · esc to cancel",
}, "\n")
local parsed = triage.read_choice_prompt(perm, "permission")
assert(parsed ~= nil, "expected parsed permission prompt")
eq("choice question", parsed.question, "Do you want to proceed?")
eq("choice count", #parsed.options, 2)
eq("cut rejected", triage.read_choice_prompt(perm .. "\n ↑ 4 more lines", "permission"), nil)

-- Away-note delta
local p_prev = triage.snapshot_panes_index({
  { session_id = "session:1", block_id = "block:1", bucket = "working", reason = "working", harness = "codex", updated_epoch = 1000 },
  { session_id = "session:2", block_id = "block:2", bucket = "quiet", reason = "idle", harness = "claude-code", updated_epoch = 1000 },
})
local p_cur = {
  { session_id = "session:1", block_id = "block:1", bucket = "quiet", reason = "idle", harness = "codex", updated_epoch = 1400 },
  { session_id = "session:2", block_id = "block:2", bucket = "needs_you", reason = "question", harness = "claude-code", updated_epoch = 1500 },
}
local delta, away = triage.compute_away_delta(p_prev, p_cur, 1000, 1600, 300)
eq("delta finished", delta.finished_count, 1)
eq("delta needs_you", delta.needs_you_count, 1)
eq("away text", away.text, "1 finished, 1 needs you")
eq("away_for", away.away_for, "10m")

-- TOCTOU safety in Lua dispatch_choice & dispatch_reply (mock Rex 1.1 + 1.0 fallback + no double-send)
local calls, input_err, live_screen, live_state = {}, nil, perm, "blocked"
local mock_rex = {
  call = function(method, payload)
    if method == "session.attach" then return {} end
    if method == "com.superlogical.terminal.program_status" then
      return {
        records = {
          { state = live_state, kind = "permission", app = "claude-code", owner = { pid = 7 }, updated_at = "2026-12-27T10:00:00Z" },
        },
      }
    elseif method == "com.superlogical.terminal.format" then
      return { content = live_screen }
    elseif method == "com.superlogical.terminal.input" then
      if input_err then return nil, input_err end
      calls[#calls + 1] = "input:" .. rex.json.encode(payload.args.parts)
      return { bytes_written = 1 }
    elseif method == "com.superlogical.terminal.write" then
      calls[#calls + 1] = "write:" .. payload.args.data
      return { bytes_written = 1 }
    elseif method == "block.event" then
      calls[#calls + 1] = "paste:" .. payload.event.payload.text
      return {}
    end
  end,
}

local c_ok = triage.dispatch_choice(mock_rex, {
  session_id = "s", block_id = "b", choice = 2,
  expected_prompt = parsed.text, expected_pid = 7, expected_updated_at = "2026-12-27T10:00:00Z", expected_kind = "permission",
})
eq("lua choice 1.1", c_ok.result, "sent")
eq("lua choice calls", #calls, 1)

calls, input_err = {}, "method_not_found"
local c_fb = triage.dispatch_choice(mock_rex, {
  session_id = "s", block_id = "b", choice = 1,
  expected_prompt = parsed.text, expected_pid = 7, expected_updated_at = "2026-12-27T10:00:00Z",
})
eq("lua choice 1.0 fallback", c_fb.result, "sent")
eq("lua choice 1.0 write", calls[1], "write:1")

calls, input_err = {}, "timed out"
local c_to = triage.dispatch_choice(mock_rex, {
  session_id = "s", block_id = "b", choice = 1, expected_prompt = parsed.text, expected_pid = 7,
})
eq("lua choice timeout no retry", c_to.result, "failed")
eq("lua choice timeout calls", #calls, 0)

calls, input_err, live_screen = {}, nil, perm:gsub("rm %-rf build", "rm -rf /")
local c_chg = triage.dispatch_choice(mock_rex, {
  session_id = "s", block_id = "b", choice = 1, expected_prompt = parsed.text, expected_pid = 7,
})
eq("lua choice TOCTOU abort", c_chg.result, "changed")
eq("lua choice TOCTOU calls", #calls, 0)

for _, bad_n in ipairs({ 0, 10, 1.5, 0 / 0, math.huge }) do
  local c_bad = triage.dispatch_choice(mock_rex, {
    session_id = "s", block_id = "b", choice = bad_n, expected_prompt = parsed.text,
  })
  eq("lua choice invalid " .. tostring(bad_n), c_bad.result, "changed")
end

-- Reply blocked abort + Rex 1.0 paste/enter fallback
calls, input_err, live_state = {}, nil, "blocked"
eq("lua reply blocked", triage.dispatch_reply(mock_rex, { session_id = "s", block_id = "b", text = "hi", expected_pid = 7 }).result, "blocked")
live_state, input_err = "idle", "method_not_found"
eq("lua reply 1.0 sent", triage.dispatch_reply(mock_rex, { session_id = "s", block_id = "b", text = "hi", expected_pid = 7 }).result, "sent")
eq("lua reply 1.0 paste", calls[1], "paste:hi")
eq("lua reply 1.0 enter", calls[2], "write:\r")

-- Rex 1.1+ block integration with simulated rex.block_type & rex.plugin
local _, deg_err = block_mod.register({}, {})
assert(deg_err ~= nil, "expected graceful degradation without rex.block_type")

local registered_plugin = nil
local saved_plugin, saved_action = rex.plugin, rex.action
local reg_actions = {}
rex.plugin = function(spec) registered_plugin = spec end
rex.action = function(spec) reg_actions[spec.name] = spec end
local setup_res = init_mod.setup({ stale_days = 3, refresh_seconds = 12 }, { module_dir = "$ROOT" })
rex.plugin, rex.action = saved_plugin, saved_action
eq("setup registered block", setup_res.block_registered, true)
eq("plugin module", registered_plugin.module, "rex_status.block")
eq("plugin refresh_seconds", registered_plugin.settings.refresh_seconds, 12)
assert(reg_actions.rex_status_triage and reg_actions.rex_status_reply and reg_actions.rex_status_choose, "missing actions")

-- is_limit_text parity with bin/rex-pigeon-status LIMIT_RE
eq("limit exceeded current quota", triage.is_limit_text("You exceeded your current quota, please check your plan."), true)
eq("limit claude ai usage", triage.is_limit_text("Claude AI usage limit reached|1767225600"), true)
eq("limit you have hit usage", triage.is_limit_text("You have hit your usage limit for this model."), true)
eq("limit you have exhausted capacity", triage.is_limit_text("You have exhausted your model capacity."), true)
eq("limit youve reached quota", triage.is_limit_text("You've reached your 5-hour quota."), true)
eq("limit disk quota ignored", triage.is_limit_text("write failed: disk quota exceeded"), false)

local mock_block_rex = {
  block_type = function(def) return { def = def } end,
  call = function(method)
    if method == "session.list" then return { sessions = {} } end
    return {}
  end,
}
local blk_cls = block_mod.register(mock_block_rex, {})
assert(blk_cls and blk_cls.methods and blk_cls.methods.triage and blk_cls.methods.reply and blk_cls.methods.choose, "missing block methods")
local printed = {}
local inst = { redraw = function() end }
blk_cls.create(inst)
blk_cls.draw(inst, { width = 80, height = 20, print = function(_, _, _, s) printed[#printed + 1] = s end })
assert(printed[1]:find("Rex Status", 1, true) ~= nil, "missing block header")
assert(printed[2]:find("No active agent panes.", 1, true) ~= nil, "missing empty-state message")

local bad_interval_inst = {}
local every_interval = nil
local bad_interval_cls = block_mod.register({
  block_type = function(def) return { def = def } end,
  call = function(method)
    if method == "session.list" then return { sessions = {} } end
    return {}
  end,
}, { refresh_seconds = 0 })
bad_interval_inst.every = function(_, secs) every_interval = secs end
bad_interval_cls.create(bad_interval_inst)
eq("clamped refresh_seconds", every_interval, 1)

-- classify_pane background tasks + empty session/block guards + block scrolling
local bg_bucket, bg_reason = triage.classify_pane({ state = "working", background_tasks = { "make test" } }, 1000, 172800)
eq("classify_pane working+bg bucket", bg_bucket, "working")
eq("classify_pane working+bg reason", bg_reason, "background")
eq("empty session_id reply", triage.dispatch_reply(mock_rex, { session_id = "", block_id = "b", text = "hi" }).result, "failed")
eq("empty block_id choice", triage.dispatch_choice(mock_rex, { session_id = "s", block_id = "", choice = 1, expected_prompt = perm }).result, "failed")

local scroll_inst = {
  selected = 4,
  snapshot = {
    counts = { needs_you = 0, working = 4, quiet = 0 },
    panes = {
      { session_id = "s1", session_label = "one", harness = "codex", bucket = "working", state = "working", reason = "working" },
      { session_id = "s2", session_label = "two", harness = "codex", bucket = "working", state = "working", reason = "working" },
      { session_id = "s3", session_label = "three", harness = "codex", bucket = "working", state = "working", reason = "working" },
      { session_id = "s4", session_label = "four", harness = "codex", bucket = "working", state = "working", reason = "working" },
    },
  },
}
local scroll_printed = {}
blk_cls.draw(scroll_inst, { width = 80, height = 6, print = function(_, _, _, s) scroll_printed[#scroll_printed + 1] = s end })
local found_four = false
for _, line in ipairs(scroll_printed) do
  if line:find("> [codex] four", 1, true) then found_four = true end
end
assert(found_four, "expected selected pane 'four' scrolled into view")

-- Block key navigation (j/k/G/home/end) and UTF-8 safe truncation
blk_cls.key(scroll_inst, { key = "home" })
eq("key home", scroll_inst.selected, 1)
blk_cls.key(scroll_inst, { key = "G" })
eq("key G", scroll_inst.selected, 4)
blk_cls.key(scroll_inst, { key = "k" })
eq("key k", scroll_inst.selected, 3)

local utf8_inst = {
  selected = 1,
  snapshot = {
    counts = { needs_you = 1, working = 0, quiet = 0 },
    panes = {
      { session_id = "s1", session_label = "長長長長長長長長長長", harness = "codex", bucket = "needs_you", state = "idle", reason = "question", ask = "Shall we proceed?" },
    },
  },
}
local utf8_printed = {}
blk_cls.draw(utf8_inst, { width = 22, height = 6, print = function(_, _, _, s) utf8_printed[#utf8_printed + 1] = s end })
local utf8_row = nil
for _, line in ipairs(utf8_printed) do
  if line:find("> [codex]", 1, true) then utf8_row = line end
end
assert(utf8_row ~= nil, "expected utf8 row")
assert(utf8_row:sub(-3) == "…", "expected ellipsis suffix on truncated utf8 row")
local prefix = utf8_row:sub(1, #utf8_row - 3)
local last_b = prefix:byte(#prefix)
assert(not (last_b >= 192 or (last_b >= 128 and last_b < 192 and #prefix >= 1 and prefix:find("[\192-\255][\128-\191]*$") and (#prefix - prefix:find("[\192-\255][\128-\191]*$") + 1) < 3)), "expected valid UTF-8 boundary before ellipsis")

-- Rich block UX: bucket filtering (f), quick jump (1/2/3), search (/), detail drawer (d), help (?), pause (p), responsive layout
local ux_inst = {
  selected = 1,
  snapshot = {
    counts = { needs_you = 1, working = 1, quiet = 1 },
    panes = {
      {
        session_id = "s-need", session_label = "alpha", block_id = "b1",
        harness = "claude-code", bucket = "needs_you", state = "idle", reason = "permission",
        ask = "Allow Bash?", repo = "rex-status", branch = "main",
        can_reply = false, can_choose = true,
        choice = { options = { { num = 1, label = "Yes" }, { num = 2, label = "No" } } },
        background_tasks = { "pytest" },
      },
      {
        session_id = "s-work", session_label = "beta", block_id = "b2",
        harness = "codex", bucket = "working", state = "working", reason = "working",
        repo = "pigeon", branch = "feat", can_reply = true, can_choose = false,
      },
      {
        session_id = "s-quiet", session_label = "gamma", block_id = "b3",
        harness = "agy", bucket = "quiet", state = "idle", reason = "idle",
        repo = "rex", branch = "main", can_reply = true, can_choose = false,
      },
    },
  },
}
-- Quick jump keys 1/2/3
blk_cls.key(ux_inst, { key = "2" })
eq("jump 2 working", ux_inst.selected, 2)
blk_cls.key(ux_inst, { key = "3" })
eq("jump 3 quiet", ux_inst.selected, 3)
blk_cls.key(ux_inst, { key = "1" })
eq("jump 1 needs_you", ux_inst.selected, 1)

-- Bucket filter cycling (f)
blk_cls.key(ux_inst, { key = "f" })
eq("filter needs_you", ux_inst.bucket_filter, "needs_you")
blk_cls.key(ux_inst, { key = "f" })
eq("filter working", ux_inst.bucket_filter, "working")
eq("filter working clamps selection", ux_inst.selected, 2)
blk_cls.key(ux_inst, { key = "escape" })
eq("escape resets filter", ux_inst.bucket_filter, "all")

-- Search mode (/ -> type -> enter -> escape)
blk_cls.key(ux_inst, { key = "/" })
assert(ux_inst.search_active, "expected search_active")
blk_cls.key(ux_inst, { key = "p" })
blk_cls.key(ux_inst, { key = "i" })
blk_cls.key(ux_inst, { key = "g" })
blk_cls.key(ux_inst, { key = "enter" })
eq("search keeps query", ux_inst.search_query, "pig")
eq("search selects matching pane", ux_inst.selected, 2)
blk_cls.key(ux_inst, { key = "escape" })
eq("escape clears search", ux_inst.search_query, "")

-- Detail drawer (d) and wide layout hints
blk_cls.key(ux_inst, { key = "1" })
blk_cls.key(ux_inst, { key = "d" })
local wide_printed = {}
blk_cls.draw(ux_inst, { width = 110, height = 24, print = function(_, _, _, s) wide_printed[#wide_printed + 1] = s end })
local wide_text = table.concat(wide_printed, "\n")
assert(wide_text:find("choice:2", 1, true) ~= nil, "expected wide choice hint")
assert(wide_text:find("bg:1", 1, true) ~= nil, "expected wide bg hint")
assert(wide_text:find("DETAIL: s-need | b1", 1, true) ~= nil, "expected detail drawer")
assert(wide_text:find("[1] Yes", 1, true) ~= nil, "expected choice option in detail drawer")
blk_cls.key(ux_inst, { key = "d" })

-- Help overlay (?) and pause toggle (p)
blk_cls.key(ux_inst, { key = "?" })
local help_printed = {}
blk_cls.draw(ux_inst, { width = 80, height = 24, print = function(_, _, _, s) help_printed[#help_printed + 1] = s end })
assert(table.concat(help_printed, "\n"):find("KEYBINDINGS:", 1, true) ~= nil, "expected help overlay")
blk_cls.key(ux_inst, { key = "escape" })
assert(not ux_inst.show_help, "expected escape to close help")
blk_cls.key(ux_inst, { key = "p" })
local paused_printed = {}
blk_cls.draw(ux_inst, { width = 80, height = 24, print = function(_, _, _, s) paused_printed[#paused_printed + 1] = s end })
assert(paused_printed[1]:find("PAUSED", 1, true) ~= nil, "expected PAUSED indicator in header")
blk_cls.key(ux_inst, { key = "p" })

-- Inline choice (c -> 1), inline reply (i -> text -> enter), jump-to-pane (o), and error summary
local interactive_calls = {}
local focus_err = nil
local interactive_rex = {
  block_type = function(def) return { def = def } end,
  call = function(method, payload)
    interactive_calls[#interactive_calls + 1] = method
    if method == "session.list" then
      return { sessions = { { session_id = "s-need", label = "alpha" }, { session_id = "s-work", label = "beta" } } }
    elseif method == "session.attach" then
      return {}
    elseif method == "session.list_blocks" then
      if payload.session_id == "s-need" then
        return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } }
      end
      return { blocks = { { block_id = "b2", creator_name = "com.superlogical.terminal" } } }
    elseif method == "com.superlogical.terminal.program_status" then
      if payload.block_id == "b1" then
        return { records = { { state = "blocked", kind = "permission", app = "claude-code", owner = { pid = 7 }, updated_at = "2026-12-27T10:00:00Z" } } }
      end
      return { records = { { state = "idle", app = "codex", owner = { pid = 8 }, updated_at = "2026-12-27T10:00:00Z" } } }
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { cmd = "claude", pid = 7 }, cwd = "/tmp" }
    elseif method == "com.superlogical.terminal.format" then
      if payload.block_id == "b1" then return { content = perm } end
      return { content = "Should I ship?" }
    elseif method == "com.superlogical.terminal.input" then
      interactive_calls[#interactive_calls + 1] = "sent:" .. rex.json.encode(payload.args.parts)
      return { bytes_written = 1 }
    elseif method == "block.focus" then
      if focus_err then return nil, focus_err end
      return { ok = true }
    elseif method == "session.focus" then
      return { ok = true }
    end
    return {}
  end,
}
local icls = block_mod.register(interactive_rex, {})
assert(icls.methods.focus, "missing focus block method")
local iinst = { redraw = function() end }
icls.create(iinst)
-- Pressing i on blocked pane shows choice hint
icls.key(iinst, { key = "1" })
icls.key(iinst, { key = "i" })
assert(iinst.status_notice and iinst.status_notice.is_error and iinst.status_notice.text:find("press c", 1, true), "expected choice hint on blocked reply")
-- Pressing c opens choice picker and pressing 1 dispatches choice
icls.key(iinst, { key = "c" })
assert(iinst.choice_active, "expected choice_active")
local choice_printed = {}
icls.draw(iinst, { width = 90, height = 20, print = function(_, _, _, s) choice_printed[#choice_printed + 1] = s end })
assert(table.concat(choice_printed, "\n"):find("CHOOSE (alpha):", 1, true) ~= nil, "expected choice picker header")
icls.key(iinst, { key = "1" })
assert(not iinst.choice_active, "expected choice_active cleared after dispatch")
assert(iinst.status_notice and not iinst.status_notice.is_error and iinst.status_notice.text:find("Sent choice #1", 1, true), "expected sent choice notice")
-- Pressing i on replyable pane s-work (idx 2) sends inline reply
icls.key(iinst, { key = "j" })
icls.key(iinst, { key = "i" })
assert(iinst.reply_active, "expected reply_active")
icls.key(iinst, { key = "g" })
icls.key(iinst, { key = "o" })
icls.key(iinst, { key = "x" })
icls.key(iinst, { key = "backspace" })
local reply_printed = {}
icls.draw(iinst, { width = 90, height = 20, print = function(_, _, _, s) reply_printed[#reply_printed + 1] = s end })
assert(table.concat(reply_printed, "\n"):find("Reply beta: go_", 1, true) ~= nil, "expected inline reply bar")
icls.key(iinst, { key = "enter" })
assert(not iinst.reply_active, "expected reply_active cleared after enter")
assert(iinst.status_notice and not iinst.status_notice.is_error and iinst.status_notice.text:find("Sent reply to beta", 1, true), "expected sent reply notice")
-- Pressing o focuses pane (with session.focus fallback when block.focus is unsupported)
focus_err = "method_not_found"
icls.key(iinst, { key = "o" })
assert(iinst.status_notice and not iinst.status_notice.is_error and iinst.status_notice.text:find("Focused beta", 1, true), "expected focus notice")
eq("focus method fallback", icls.methods.focus.run(iinst, { session_id = "s-work", block_id = "b2" }).result, "focused")
-- Pressing t opens quick-reply templates and pressing 1 sends template
icls.key(iinst, { key = "t" })
assert(iinst.template_active, "expected template_active")
local tpl_printed = {}
icls.draw(iinst, { width = 90, height = 20, print = function(_, _, _, s) tpl_printed[#tpl_printed + 1] = s end })
local tpl_dump = table.concat(tpl_printed, "\n")
assert(tpl_dump:find("QUICK REPLY (beta):", 1, true) ~= nil, "expected quick-reply overlay")
assert(tpl_dump:find("[1:NEEDS YOU", 1, true) ~= nil, "expected bucket summary bar")
icls.key(iinst, { key = "1" })
assert(not iinst.template_active, "expected template_active cleared after dispatch")
assert(iinst.status_notice and not iinst.status_notice.is_error and iinst.status_notice.text:find("Sent reply to beta", 1, true), "expected sent template reply notice")
-- Pressing n jumps back to needs_you pane (alpha) and y quick-approves choice #1
icls.key(iinst, { key = "n" })
eq("n jumped to needs_you", iinst.selected, 1)
icls.key(iinst, { key = "y" })
assert(iinst.status_notice and not iinst.status_notice.is_error and iinst.status_notice.text:find("Approved #1 on alpha", 1, true), "expected quick-approve notice")
-- Wave 12: multi-select (x/V/X), sort cycling (s), batch approve (Y), batch quick-reply (T), and rich detail
icls.key(iinst, { key = "x" })
assert(iinst.marked["s-need:b1"] == true, "expected s-need:b1 marked")
icls.key(iinst, { key = "X" })
assert(next(iinst.marked) == nil, "expected marks cleared on X")
icls.key(iinst, { key = "V" })
assert(iinst.marked["s-need:b1"] == true and iinst.marked["s-work:b2"] == true, "expected all visible marked on V")
icls.key(iinst, { key = "V" })
assert(next(iinst.marked) == nil, "expected all visible unmarked on second V")
icls.key(iinst, { key = "s" })
eq("s cycles to recent", iinst.sort_mode, "recent")
local sort_printed = {}
icls.draw(iinst, { width = 100, height = 20, print = function(_, _, _, s) sort_printed[#sort_printed + 1] = s end })
assert(sort_printed[1]:find("[sort:recent]", 1, true) ~= nil, "expected [sort:recent] in header")
icls.key(iinst, { key = "s" })
eq("s cycles to repo", iinst.sort_mode, "repo")
icls.key(iinst, { key = "s" })
eq("s cycles back to attention", iinst.sort_mode, "attention")
icls.key(iinst, { key = "Y" })
assert(iinst.status_notice and not iinst.status_notice.is_error and iinst.status_notice.text:find("Batch approved 1/1 panes", 1, true), "expected batch approve notice")
icls.key(iinst, { key = "x" })
icls.key(iinst, { key = "j" })
icls.key(iinst, { key = "x" })
icls.key(iinst, { key = "T" })
assert(iinst.template_active, "expected batch template_active")
local btpl_printed = {}
icls.draw(iinst, { width = 100, height = 20, print = function(_, _, _, s) btpl_printed[#btpl_printed + 1] = s end })
assert(table.concat(btpl_printed, "\n"):find("QUICK REPLY (beta):", 1, true) ~= nil, "expected batch quick reply header")
icls.key(iinst, { key = "1" })
assert(not iinst.template_active, "expected batch template_active cleared")
-- Rich detail view shows pid, reset_at, tail_preview, and worktree tag
local rich_cls = block_mod.register({
  block_type = function(def) return { def = def } end,
  call = function() return nil end,
}, {})
local rich_inst = {
  redraw = function() end,
  selected = 1,
  bucket_filter = "all",
  sort_mode = "attention",
  search_query = "",
  show_detail = true,
  snapshot = {
    counts = { needs_you = 1, working = 0, quiet = 0, total = 1 },
    health = { board_starved = true },
    panes = {
      {
        session_id = "s-rich",
        session_label = "rich",
        block_id = "b9",
        harness = "codex",
        pid = 999,
        bucket = "needs_you",
        state = "limit_hit",
        reason = "rate limit",
        reset_at = "2026-12-29T18:00:00Z",
        tail_preview = "Line 1 | Line 2",
        repo = "rex-status",
        branch = "feat-rich",
        is_worktree = true,
        updated_epoch = 1700000000,
        can_reply = true,
        can_choose = false,
      },
    },
  },
}
local rich_printed = {}
rich_cls.draw(rich_inst, { width = 110, height = 24, print = function(_, _, _, s) rich_printed[#rich_printed + 1] = s end })
local rich_dump = table.concat(rich_printed, "\n")
assert(rich_dump:find("[!board]", 1, true) ~= nil, "expected [!board] health badge")
assert(rich_dump:find("[wt]", 1, true) ~= nil, "expected [wt] worktree badge")
assert(rich_dump:find("pid=999", 1, true) ~= nil, "expected pid in detail")
assert(rich_dump:find("reset_at: 2026-12-29T18:00:00Z", 1, true) ~= nil, "expected reset_at in detail")
assert(rich_dump:find("tail: Line 1 | Line 2", 1, true) ~= nil, "expected tail_preview in detail")

-- Wave 13 10x UI/UX: repo group headers, compact SHORT_HARNESS, live countdown, notice TTL
rich_inst.sort_mode = "repo"
rich_inst.show_detail = false
table.insert(rich_inst.snapshot.panes, {
  session_id = "s-rich-2",
  session_label = "rich2",
  block_id = "b10",
  harness = "claude-code",
  bucket = "working",
  state = "working",
  reason = "working",
  repo = "rex-status",
  branch = "main",
  is_worktree = false,
  can_reply = true,
  can_choose = true,
})
local repo_printed = {}
rich_cls.draw(rich_inst, { width = 110, height = 24, print = function(_, _, _, s) repo_printed[#repo_printed + 1] = s end })
local repo_dump = table.concat(repo_printed, "\n")
assert(repo_dump:find("REPO: rex-status (2)", 1, true) ~= nil, "expected repo group header")

local compact_printed = {}
rich_cls.draw(rich_inst, { width = 45, height = 24, print = function(_, _, _, s) compact_printed[#compact_printed + 1] = s end })
local compact_dump = table.concat(compact_printed, "\n")
assert(compact_dump:find("rex-status*", 1, true) ~= nil, "expected compact worktree marker")
local compact_row = block_mod._internal.format_pane_row(rich_inst.snapshot.panes[2], false, 45, 1700000010, false)
assert(compact_row:find("[C R]", 1, true) ~= nil, "expected compact action hints")

-- Wave 14: Pin/unpin (P), Repo filter (R), Harness filter (H), richer summary bar, scroll tag, visible cache, attach dedup
local w14_cls = block_mod.register({
  block_type = function(def) return { def = def } end,
  call = function(method)
    if method == "session.list" then return { sessions = {} } end
    return {}
  end,
}, {})
local w14_inst = { redraw = function() end }
w14_cls.create(w14_inst)
w14_inst.snapshot = {
  counts = { needs_you = 1, working = 2, quiet = 1, total = 4 },
  panes = {
    { session_id = "s1", session_label = "one", block_id = "b1", harness = "claude-code", state = "blocked", bucket = "needs_you", reason = "blocked", repo = "alpha-repo", branch = "main", updated_epoch = 100 },
    { session_id = "s2", session_label = "two", block_id = "b2", harness = "codex", state = "working", bucket = "working", reason = "working", repo = "beta-repo", branch = "feat", updated_epoch = 200 },
    { session_id = "s3", session_label = "three", block_id = "b3", harness = "opencode", state = "working", bucket = "working", reason = "working", repo = "alpha-repo", branch = "fix", updated_epoch = 150 },
    { session_id = "s4", session_label = "four", block_id = "b4", harness = "codex", state = "idle", bucket = "quiet", reason = "idle", repo = "gamma-repo", branch = "main", updated_epoch = 50 },
  },
}
w14_inst._snapshot_seq = 1
w14_inst.selected = 1
-- Richer summary bar includes harness counts + repo count
local bar_rich = block_mod._internal.build_bucket_bar(w14_inst.snapshot.counts, "all", w14_inst.snapshot.panes, 100)
assert(bar_rich:find("cc:1", 1, true) ~= nil, "expected cc:1 in summary bar: " .. bar_rich)
assert(bar_rich:find("cx:2", 1, true) ~= nil, "expected cx:2 in summary bar: " .. bar_rich)
assert(bar_rich:find("oc:1", 1, true) ~= nil, "expected oc:1 in summary bar: " .. bar_rich)
assert(bar_rich:find("3r", 1, true) ~= nil, "expected 3r in summary bar: " .. bar_rich)

-- Pin pane #4 (quiet) and verify it floats to top under PINNED with ★ badge and [★1] pill
w14_inst.selected = 4
w14_cls.key(w14_inst, { key = "P" })
assert(w14_inst.pinned["s4:b4"] == true, "expected s4:b4 pinned")
local w14_printed = {}
w14_cls.draw(w14_inst, { width = 100, height = 20, print = function(_, _, _, s) w14_printed[#w14_printed + 1] = s end })
local w14_dump = table.concat(w14_printed, "\n")
assert(w14_dump:find("[★1]", 1, true) ~= nil, "expected [★1] header pill")
assert(w14_dump:find("PINNED", 1, true) ~= nil, "expected PINNED group header")
assert(w14_dump:find(">★ [codex] four", 1, true) ~= nil, "expected pinned row badge at top")
-- Cache identity is preserved across repeated draw calls when filters/snapshot unchanged
local cached_ref = w14_inst._visible_cache.visible
w14_cls.draw(w14_inst, { width = 100, height = 20, print = function() end })
assert(w14_inst._visible_cache.visible == cached_ref, "expected _visible_cache reuse across draw()")

-- Repo filter (R) cycles through distinct repos
w14_cls.key(w14_inst, { key = "R" })
eq("repo filter cycles to alpha-repo", w14_inst.repo_filter, "alpha-repo")
local rf_printed = {}
w14_cls.draw(w14_inst, { width = 100, height = 20, print = function(_, _, _, s) rf_printed[#rf_printed + 1] = s end })
local rf_dump = table.concat(rf_printed, "\n")
assert(rf_dump:find("[R:alpha-repo]", 1, true) ~= nil, "expected [R:alpha-repo] pill")
assert(rf_dump:find("two", 1, true) == nil, "beta-repo pane should be filtered out")

-- Harness filter (H) cycles through distinct harnesses
w14_cls.key(w14_inst, { key = "H" })
eq("harness filter cycles to claude-code", w14_inst.harness_filter, "claude-code")
local hf_printed = {}
w14_cls.draw(w14_inst, { width = 110, height = 20, print = function(_, _, _, s) hf_printed[#hf_printed + 1] = s end })
local hf_dump = table.concat(hf_printed, "\n")
assert(hf_dump:find("[H:cc]", 1, true) ~= nil, "expected [H:cc] pill")
assert(hf_dump:find("three", 1, true) == nil, "opencode pane should be filtered out")

-- Esc clears notice first, then repo/harness filters
w14_cls.key(w14_inst, { key = "escape" })
w14_cls.key(w14_inst, { key = "escape" })
eq("esc clears repo_filter", w14_inst.repo_filter, "all")
eq("esc clears harness_filter", w14_inst.harness_filter, "all")

-- Viewport scroll indicator appears when height is small
local small_printed = {}
w14_cls.draw(w14_inst, { width = 80, height = 7, print = function(_, _, _, s) small_printed[#small_printed + 1] = s end })
local small_footer = small_printed[#small_printed]
assert(small_footer:find("%[%d+%-%d+/%d+%]") ~= nil, "expected scroll indicator in footer: " .. tostring(small_footer))

-- triage.gather_triage avoids redundant session.attach calls across ticks
local attach_count = 0
local list_blocks_fail_once = false
local attach_rex = {
  call = function(method, payload)
    if method == "session.list" then
      return { sessions = { { session_id = "s-att", label = "att" } } }
    elseif method == "session.attach" then
      attach_count = attach_count + 1
      return {}
    elseif method == "session.list_blocks" then
      if list_blocks_fail_once then
        list_blocks_fail_once = false
        return nil, "not attached"
      end
      return { blocks = {} }
    end
    return {}
  end,
}
local att_state = {}
triage.gather_triage(attach_rex, {}, att_state)
triage.gather_triage(attach_rex, {}, att_state)
eq("session.attach called once across two ticks", attach_count, 1)
list_blocks_fail_once = true
triage.gather_triage(attach_rex, {}, att_state)
eq("session.attach retried on list_blocks failure", attach_count, 2)

local cd_tick_cb = nil
local cd_calls = 0
local cd_cls = block_mod.register({
  block_type = function(def) return { def = def } end,
  call = function(method)
    if method == "session.list" then cd_calls = cd_calls + 1; return { sessions = {} } end
    return {}
  end,
}, { refresh_seconds = 3 })
local cd_inst = {
  redraw = function() end,
  every = function(_, secs, cb)
    eq("countdown every interval", secs, 1)
    cd_tick_cb = cb
  end,
}
cd_cls.create(cd_inst)
eq("initial countdown", cd_inst.countdown, 3)
eq("initial refresh calls", cd_calls, 1)
cd_tick_cb()
eq("countdown after 1s", cd_inst.countdown, 2)
eq("no refresh yet at 2s", cd_calls, 1)
cd_tick_cb()
cd_tick_cb()
eq("refresh fired at 0s", cd_calls, 2)
eq("countdown reset after refresh", cd_inst.countdown, 3)
local cd_printed = {}
cd_cls.draw(cd_inst, { width = 80, height = 12, print = function(_, _, _, s) cd_printed[#cd_printed + 1] = s end })
assert(cd_printed[1]:find("↻3s", 1, true) ~= nil, "expected live countdown in header")
-- resolve_worktree memoizes repeated cwd lookups in cache table
local wt_cache = {}
local wt_cached_1 = triage.resolve_worktree("/home/user/Code/rex-status.worktrees/feat-x/lua", wt_cache)
local wt_cached_2 = triage.resolve_worktree("/home/user/Code/rex-status.worktrees/feat-x/lua", wt_cache)
assert(wt_cached_1 == wt_cached_2, "expected cached worktree table identity")
-- Error summary when gather_triage returns nil
local err_cls = block_mod.register({
  block_type = function(def) return { def = def } end,
  call = function() return nil, "connection refused" end,
}, {})
local err_inst = { redraw = function() end }
err_cls.create(err_inst)
local err_printed = {}
err_cls.draw(err_inst, { width = 80, height = 12, print = function(_, _, _, s) err_printed[#err_printed + 1] = s end })
local err_dump = table.concat(err_printed, "\n")
assert(err_printed[1]:find("ERR", 1, true) ~= nil, "expected ERR in header")
assert(err_dump:find("(!) Unable to query Rex sessions", 1, true) ~= nil, "expected error summary banner")

-- Empty commondir falls back to /worktrees/ parent repo
local empty_wt = "$WORK/wt-empty-commondir"
local fh_git = assert(io.open(empty_wt .. "/checkout/.git", "w"))
fh_git:write("gitdir: " .. empty_wt .. "/repo/.git/worktrees/wt1\n")
fh_git:close()
local fh_head = assert(io.open(empty_wt .. "/repo/.git/worktrees/wt1/HEAD", "w"))
fh_head:write("ref: refs/heads/fix-commondir\n")
fh_head:close()
local fh_common = assert(io.open(empty_wt .. "/repo/.git/worktrees/wt1/commondir", "w"))
fh_common:write("\n")
fh_common:close()
local wt_empty = triage.resolve_worktree(empty_wt .. "/checkout")
eq("empty commondir repo", wt_empty.repo, "repo")
eq("empty commondir branch", wt_empty.branch, "fix-commondir")
eq("empty commondir is_worktree", wt_empty.is_worktree, true)

-- gather_triage: login shell (-zsh) is treated as bare shell (exited/other), not active agent
local login_shell_rex = {
  call = function(method)
    if method == "session.list" then
      return { sessions = { { session_id = "s-login", label = "Login" } } }
    elseif method == "session.attach" then
      return {}
    elseif method == "session.list_blocks" then
      return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } }
    elseif method == "com.superlogical.terminal.program_status" then
      return { records = { { state = "done", app = "codex", msg = "Finished", updated_at = "2026-12-27T10:00:00Z" } } }
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { name = "-zsh", pid = 42 } }
    elseif method == "com.superlogical.terminal.format" then
      return { content = "user@host % " }
    end
    return {}
  end,
}
local login_snap = triage.gather_triage(login_shell_rex, { all_sessions = true, now = 1798365600 }, {})
eq("login shell count", #login_snap.panes, 1)
eq("login shell other", login_snap.panes[1].other, true)
eq("login shell bucket", login_snap.panes[1].bucket, "quiet")

-- gather_triage: error/blocked panes with limit-hit tail promote to limit_hit, and quiet/working panes do not set ask
local limit_mock_rex = {
  call = function(method, payload)
    if method == "session.list" then
      return {
        sessions = {
          { session_id = "s-err", label = "Err" },
          { session_id = "s-work", label = "Work" },
        },
      }
    elseif method == "session.attach" then
      return {}
    elseif method == "session.list_blocks" then
      return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } }
    elseif method == "com.superlogical.terminal.program_status" then
      if payload.session_id == "s-err" then
        return { records = { { state = "error", app = "codex", msg = "exited", updated_at = "2026-12-27T10:00:00Z" } } }
      end
      return { records = { { state = "working", app = "codex", msg = "Running tests", updated_at = "2026-12-27T10:00:00Z" } } }
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { name = "codex", pid = 99 } }
    elseif method == "com.superlogical.terminal.format" then
      return { content = "You've hit your usage limit. Resets in 2h." }
    end
    return {}
  end,
}
local limit_snap = triage.gather_triage(limit_mock_rex, { now = 1798365600 }, {})
eq("limit_snap total", limit_snap.counts.total, 2)
local by_sid_unit = {}
for _, p in ipairs(limit_snap.panes) do by_sid_unit[p.session_id] = p end
eq("error+limit tail state", by_sid_unit["s-err"].state, "limit_hit")
eq("error+limit tail reason", by_sid_unit["s-err"].reason, "limit_hit")
eq("error+limit tail bucket", by_sid_unit["s-err"].bucket, "needs_you")
eq("working pane ask is nil", by_sid_unit["s-work"].ask, nil)

-- Block away_note rendering (including nil away_for) and j/down/up/end/g navigation
local away_inst = {
  selected = 1,
  snapshot = {
    counts = { needs_you = 1, working = 1, quiet = 0 },
    away_note = { text = "1 finished" },
    panes = {
      { session_id = "s1", session_label = "one", harness = "codex", bucket = "needs_you", state = "idle", reason = "question", ask = "Proceed?" },
      { session_id = "s2", session_label = "two", harness = "codex", bucket = "working", state = "working", reason = "working" },
    },
  },
}
local away_printed = {}
blk_cls.draw(away_inst, { width = 80, height = 10, print = function(_, _, _, s) away_printed[#away_printed + 1] = s end })
assert(away_printed[2]:find("While away (): 1 finished", 1, true) ~= nil, "expected away_note with nil away_for")
blk_cls.key(away_inst, { key = "j" })
eq("key j", away_inst.selected, 2)
blk_cls.key(away_inst, { key = "up" })
eq("key up", away_inst.selected, 1)
blk_cls.key(away_inst, { key = "end" })
eq("key end", away_inst.selected, 2)
blk_cls.key(away_inst, { key = "down" })
eq("key down clamped", away_inst.selected, 2)

-- gather_triage UTF-8 tail slicing (>4096 bytes of multi-byte UTF-8 without newlines)
local utf8_tail_rex = {
  call = function(method)
    if method == "session.list" then return { sessions = { { session_id = "s-utf8", label = "U" } } } end
    if method == "session.attach" then return {} end
    if method == "session.list_blocks" then return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } } end
    if method == "com.superlogical.terminal.program_status" then
      return { records = { { state = "idle", app = "codex", msg = "Done", updated_at = "2026-12-27T10:00:00Z" } } }
    end
    if method == "com.superlogical.terminal.process" then return { foreground = { name = "codex", pid = 99 } } end
    if method == "com.superlogical.terminal.format" then
      return { content = string.rep("長", 1500) .. " Shall we ship?" }
    end
    return {}
  end,
}
local utf8_tail_snap = triage.gather_triage(utf8_tail_rex, { now = 1798365600 }, {})
eq("utf8 tail ask bucket", utf8_tail_snap.panes[1].bucket, "needs_you")
eq("utf8 tail ask reason", utf8_tail_snap.panes[1].reason, "question")

-- Wave 15: terminal_call attach dedup, tail_cache smart skip, and wt_cache persistence
local w15_attach_count, w15_format_count = 0, 0
local w15_triage_rex = {
  call = function(method)
    if method == "session.list" then
      return { sessions = { { session_id = "s-w15", label = "W15" } } }
    elseif method == "session.attach" then
      w15_attach_count = w15_attach_count + 1
      return {}
    elseif method == "session.list_blocks" then
      return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } }
    elseif method == "com.superlogical.terminal.program_status" then
      return { records = { { state = "idle", app = "codex", msg = "Ready", updated_at = "2026-12-27T10:00:00Z" } } }
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { name = "codex", pid = 4242, cwd = "/home/user/Code/rex-status.worktrees/w15-branch" } }
    elseif method == "com.superlogical.terminal.format" then
      w15_format_count = w15_format_count + 1
      return { content = "line1\nline2\nShould we proceed?\n" }
    end
    return {}
  end,
}
local w15_state = {}
local w15_snap1 = triage.gather_triage(w15_triage_rex, { now = 1798365600 }, w15_state)
eq("w15 attach count first", w15_attach_count, 1)
eq("w15 format count first", w15_format_count, 1)
eq("w15 snap1 bucket", w15_snap1.panes[1].bucket, "needs_you")
-- Second refresh 5s later with unchanged updated_at/state/pid skips session.attach and terminal.format
local w15_snap2 = triage.gather_triage(w15_triage_rex, { now = 1798365605 }, w15_state)
eq("w15 attach count second", w15_attach_count, 1)
eq("w15 format count second (tail_cache hit)", w15_format_count, 1)
eq("w15 snap2 bucket preserved", w15_snap2.panes[1].bucket, "needs_you")
assert(type(w15_state.wt_cache) == "table" and next(w15_state.wt_cache) ~= nil, "expected wt_cache populated")

-- Wave 15: block.lua focus mode (z), prev needs_you (N), live tail preview (v), and copy target (w)
local w15_copied, w15_tail_calls = nil, 0
local w15_cls = block_mod.register({
  block_type = function(def) return def end,
  time = { now = function() return 1798365660 end },
  set_clipboard = function(val) w15_copied = val end,
  call = function(method, payload)
    if method == "session.list" then
      return {
        sessions = {
          { session_id = "s-n1", label = "N1" },
          { session_id = "s-w1", label = "W1" },
          { session_id = "s-n2", label = "N2" },
          { session_id = "s-q1", label = "Q1" },
        },
      }
    elseif method == "session.attach" then
      return {}
    elseif method == "session.list_blocks" then
      return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } }
    elseif method == "com.superlogical.terminal.program_status" then
      local sid = payload.session_id
      if sid == "s-n1" then
        return { records = { { state = "idle", app = "codex", msg = "Approve?", updated_at = "2026-12-27T10:00:00Z" } } }
      elseif sid == "s-n2" then
        return { records = { { state = "idle", app = "claude-code", msg = "Merge PR?", updated_at = "2026-12-27T09:59:00Z" } } }
      elseif sid == "s-w1" then
        return { records = { { state = "working", app = "codex", msg = "Testing", updated_at = "2026-12-27T10:01:00Z" } } }
      else
        return { records = { { state = "idle", app = "codex", msg = "Idle", updated_at = "2026-12-27T09:00:00Z" } } }
      end
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { name = "codex", pid = 777, cwd = "/home/user/Code/rex-status" } }
    elseif method == "com.superlogical.terminal.format" then
      w15_tail_calls = w15_tail_calls + 1
      return { content = "first\nsecond\nfinal output line\n" }
    end
    return {}
  end,
}, { refresh_seconds = 10 })
local w15_inst = { redraw = function() end }
w15_cls.create(w15_inst)
-- z toggles focus mode (hides quiet pane)
w15_cls.key(w15_inst, { key = "z" })
assert(w15_inst.hide_quiet == true, "expected hide_quiet enabled")
local z_out = {}
w15_cls.draw(w15_inst, { width = 90, height = 20, print = function(_, _, _, s) z_out[#z_out + 1] = s end })
local z_dump = table.concat(z_out, "\n")
assert(z_dump:find("[focus]", 1, true) ~= nil, "expected [focus] header pill")
assert(z_dump:find("Q1", 1, true) == nil, "expected quiet pane Q1 hidden in focus mode")
w15_cls.key(w15_inst, { key = "escape" })
w15_cls.key(w15_inst, { key = "escape" })
assert(not w15_inst.hide_quiet, "expected Esc to clear focus mode")
-- N jumps backward to previous needs_you pane (wraps from 1 to 2nd needs_you)
eq("w15 needs_you count", w15_inst.snapshot.counts.needs_you, 2)
eq("w15 initial selected", w15_inst.selected, 1)
w15_cls.key(w15_inst, { key = "N" })
eq("w15 N wrapped to second needs_you", w15_inst.selected, 2)
-- w copies session_id:block_id
w15_cls.key(w15_inst, { key = "w" })
eq("w15 copied target", w15_copied, "s-n2:b1")
assert(w15_inst.status_notice and w15_inst.status_notice.text:find("Copied s-n2:b1", 1, true) ~= nil, "expected copy notice")
-- v opens live tail preview and caches across redraws
local tail_calls_before_v = w15_tail_calls
w15_cls.key(w15_inst, { key = "v" })
assert(w15_inst.show_tail == true, "expected show_tail enabled")
local v_out = {}
w15_cls.draw(w15_inst, { width = 90, height = 20, print = function(_, _, _, s) v_out[#v_out + 1] = s end })
local v_dump = table.concat(v_out, "\n")
assert(v_dump:find("TAIL (N2", 1, true) ~= nil, "expected TAIL header")
assert(v_dump:find("final output line", 1, true) ~= nil, "expected terminal tail line")
eq("w15 tail fetched once", w15_tail_calls, tail_calls_before_v + 1)
w15_cls.draw(w15_inst, { width = 90, height = 20, print = function() end })
eq("w15 tail cached on second draw", w15_tail_calls, tail_calls_before_v + 1)
w15_cls.key(w15_inst, { key = "escape" })
w15_cls.key(w15_inst, { key = "escape" })
assert(w15_inst.show_tail == false, "expected Esc to close show_tail")

-- Wave 16: reset countdown parsing, GitHub slug/URL extraction, open_url, quota header polish & render caching
eq("w16 reset 2h 15m", triage.parse_reset_in_seconds("You've hit your usage limit. Resets in 2h 15m."), 8100)
eq("w16 reset compound", triage.parse_reset_in_seconds("Resets in 1d 2h 3m 4s"), 86400 + 7200 + 180 + 4)
eq("w16 reset rejects hours word", triage.parse_reset_in_seconds("Resets in 3 hours"), nil)
eq("w16 reset rejects overflow", triage.parse_reset_in_seconds("Resets in 99999999s"), nil)
eq("w16 format_countdown h+m", triage.format_countdown(8100), "2h15m")
eq("w16 format_countdown d+h", triage.format_countdown(90000), "1d1h")

eq("w16 slug ssh", triage.parse_github_repo_slug("git@github.com:andrew-bierman/rex-status.git"), "andrew-bierman/rex-status")
eq("w16 slug https trailing", triage.parse_github_repo_slug("https://github.com/andrew-bierman/rex-status/"), "andrew-bierman/rex-status")
eq("w16 slug rejects traversal", triage.parse_github_repo_slug("owner/../evil"), nil)

local u_pr, k_pr, n_pr = triage.extract_pr_ci_url("Review https://github.com/andrew-bierman/rex-status/pull/72 now", nil)
eq("w16 extract pr url", u_pr, "https://github.com/andrew-bierman/rex-status/pull/72")
eq("w16 extract pr kind", k_pr, "pr")
eq("w16 extract pr num", n_pr, 72)

local u_ci, k_ci = triage.extract_pr_ci_url("Watch https://github.com/andrew-bierman/rex-status/actions/runs/987654", nil)
eq("w16 extract ci url", u_ci, "https://github.com/andrew-bierman/rex-status/actions/runs/987654")
eq("w16 extract ci kind", k_ci, "ci")

local u_ref, k_ref, n_ref = triage.extract_pr_ci_url("Waiting on PR #88 checks", "andrew-bierman/rex-status")
eq("w16 extract pr ref", u_ref, "https://github.com/andrew-bierman/rex-status/pull/88")
eq("w16 extract pr ref kind", k_ref, "pr")
eq("w16 extract pr ref num", n_ref, 88)

assert(not triage.is_safe_https_url("javascript:alert(1)"), "expected javascript URL rejected")
assert(not triage.is_safe_https_url("http://github.com/a/b"), "expected non-https URL rejected")
assert(not triage.is_safe_https_url("https://github.com/a/b;rm -rf /"), "expected space/unsafe URL rejected")

-- open_url validation, RPC fallback, and unsupported behavior
local bad_open = triage.open_url({}, { url = "file:///etc/passwd" })
eq("w16 open_url rejects file", bad_open.result, "invalid")

local opened_via_sys = nil
local sys_open = triage.open_url({
  call = function(method, payload)
    if method == "ui.open_url" then return nil, "method_not_found" end
    if method == "system.open_url" then
      opened_via_sys = payload.url
      return true
    end
    return nil, "unexpected"
  end,
}, { url = "https://github.com/andrew-bierman/rex-status/pull/72" })
eq("w16 open_url system fallback ok", sys_open.ok, true)
eq("w16 open_url system fallback url", opened_via_sys, "https://github.com/andrew-bierman/rex-status/pull/72")

-- Real .git/config remote origin resolution in resolve_worktree
local w16_repo = "$WORK/w16-origin-repo"
local head_f = assert(io.open(w16_repo .. "/.git/HEAD", "w"))
head_f:write("ref: refs/heads/feat/url-action\n")
head_f:close()
local cfg_f = assert(io.open(w16_repo .. "/.git/config", "w"))
cfg_f:write('[core]\n\trepositoryformatversion = 0\n[remote "origin"]\n\turl = git@github.com:andrew-bierman/rex-status.git\n')
cfg_f:close()
local w16_wt = triage.resolve_worktree(w16_repo, {})
eq("w16 wt repo_slug", w16_wt.repo_slug, "andrew-bierman/rex-status")
eq("w16 wt repo_url", w16_wt.repo_url, "https://github.com/andrew-bierman/rex-status/tree/feat/url-action")

-- Block UX: quota header badge, row hints ([PR#88], limit countdown), u open_url + clipboard fallback, render caches
local w16_opened, w16_copied = nil, nil
local w16_now = 1798365660
local w16_cls = block_mod.register({
  block_type = function(def) return def end,
  time = { now = function() return w16_now end },
  open_url = function(u) w16_opened = u; return true end,
  set_clipboard = function(v) w16_copied = v end,
  call = function(method, payload)
    if method == "session.list" then
      return {
        sessions = {
          { session_id = "s-lim", label = "Lim" },
          { session_id = "s-pr", label = "PRPane" },
        },
      }
    elseif method == "session.attach" then
      return {}
    elseif method == "session.list_blocks" then
      return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } }
    elseif method == "com.superlogical.terminal.program_status" then
      if payload.session_id == "s-lim" then
        return { records = { { state = "idle", app = "claude-code", msg = "You've hit your usage limit. Resets in 2h 15m.", updated_at = "2026-12-27T10:00:00Z" } } }
      end
      return { records = { { state = "idle", app = "codex", msg = "Should I merge PR #88?", updated_at = "2026-12-27T09:59:00Z" } } }
    elseif method == "com.superlogical.terminal.process" then
      return { foreground = { name = "codex", pid = 888, cwd = w16_repo } }
    elseif method == "com.superlogical.terminal.format" then
      return { content = "ok\n" }
    end
    return {}
  end,
}, { refresh_seconds = 10 })

local w16_inst = { redraw = function() end }
w16_cls.create(w16_inst)
eq("w16 counts.limit_hit", w16_inst.snapshot.counts.limit_hit, 1)
assert(w16_inst.snapshot.counts.soonest_reset_epoch == w16_now + 8100, "expected soonest_reset_epoch")

local w16_lines = {}
w16_cls.draw(w16_inst, { width = 110, height = 22, print = function(_, _, _, s) w16_lines[#w16_lines + 1] = s end })
local w16_dump = table.concat(w16_lines, "\n")
assert(w16_dump:find("[!1 limit 2h15m]", 1, true) ~= nil, "expected quota limit badge in header: " .. w16_dump)
assert(w16_dump:find("limit (2h15m)", 1, true) ~= nil, "expected limit countdown in row: " .. w16_dump)
assert(w16_dump:find("PR#88", 1, true) ~= nil, "expected PR#88 hint in row: " .. w16_dump)

-- Hot-path render caches reuse exact plan & bucket bar tables on steady redraw
local cached_plan_ref = w16_inst._plan_cache and w16_inst._plan_cache.plan
local cached_bar_ref = w16_inst._bucket_bar_cache and w16_inst._bucket_bar_cache.bar
assert(cached_plan_ref ~= nil and cached_bar_ref ~= nil, "expected _plan_cache and _bucket_bar_cache populated")
w16_cls.draw(w16_inst, { width = 110, height = 22, print = function() end })
assert(w16_inst._plan_cache.plan == cached_plan_ref, "expected _plan_cache hit on redraw")
assert(w16_inst._bucket_bar_cache.bar == cached_bar_ref, "expected _bucket_bar_cache hit on redraw")

-- Pressing d shows reset_at + countdown and url in detail drawer
w16_cls.key(w16_inst, { key = "d" })
local w16_det = {}
w16_cls.draw(w16_inst, { width = 110, height = 24, print = function(_, _, _, s) w16_det[#w16_det + 1] = s end })
local w16_det_dump = table.concat(w16_det, "\n")
assert(w16_det_dump:find("(in 2h15m)", 1, true) ~= nil, "expected reset countdown in detail drawer: " .. w16_det_dump)
assert(w16_det_dump:find("url: https://github.com/andrew-bierman/rex-status/tree/feat/url-action", 1, true) ~= nil, "expected repo branch url in detail drawer: " .. w16_det_dump)

-- Move to PRPane (second item) and press u to open PR #88 URL
w16_cls.key(w16_inst, { key = "j" })
w16_cls.key(w16_inst, { key = "u" })
eq("w16 u opened PR URL", w16_opened, "https://github.com/andrew-bierman/rex-status/pull/88")
assert(w16_inst.status_notice and w16_inst.status_notice.text:find("Opened https://github.com/andrew-bierman/rex-status/pull/88", 1, true) ~= nil, "expected Opened notice")

-- Search haystack caches and matches by URL/PR number
w16_cls.key(w16_inst, { key = "/" })
for _, ch in ipairs({ "p", "u", "l", "l", "/", "8", "8" }) do
  w16_cls.key(w16_inst, { key = ch })
end
assert(type(w16_inst._search_haystacks) == "table" and #w16_inst._search_haystacks == 2, "expected search haystacks cached")
local hs_vis = block_mod._internal.filter_panes(w16_inst.snapshot.panes, "all", "pull/88", "all", "all", false, w16_inst._search_haystacks)
eq("w16 search matches url", #hs_vis, 1)
eq("w16 search matched PRPane", hs_vis[1].pane.session_id, "s-pr")

-- Clipboard fallback when open_url RPC is unsupported
local w16_clip_only = nil
local w16_fb_cls = block_mod.register({
  block_type = function(def) return def end,
  time = { now = function() return w16_now end },
  set_clipboard = function(v) w16_clip_only = v end,
  call = function(method)
    if method == "session.list" then return { sessions = { { session_id = "s-fb", label = "FB" } } } end
    if method == "session.attach" then return {} end
    if method == "session.list_blocks" then return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } } end
    if method == "com.superlogical.terminal.program_status" then
      return { records = { { state = "working", app = "codex", msg = "CI https://github.com/andrew-bierman/rex-status/actions/runs/555", updated_at = "2026-12-27T10:00:00Z" } } }
    end
    if method == "com.superlogical.terminal.process" then return { foreground = { name = "codex", pid = 999, cwd = w16_repo } } end
    return nil, "method_not_found"
  end,
}, { refresh_seconds = 10 })
local w16_fb_inst = { redraw = function() end }
w16_fb_cls.create(w16_fb_inst)
w16_fb_cls.key(w16_fb_inst, { key = "u" })
eq("w16 u clipboard fallback", w16_clip_only, "https://github.com/andrew-bierman/rex-status/actions/runs/555")
assert(w16_fb_inst.status_notice and w16_fb_inst.status_notice.text:find("Copied URL:", 1, true) ~= nil, "expected Copied URL notice")

-- Wave 17: block_render decomposition, sticky viewport + paging, ! alerts filter, 0 reset, opt.own guard & _row_cache
local block_render = require("rex_status.block_render")
assert(type(block_render.compute_viewport) == "function", "expected block_render.compute_viewport")
assert(block_mod._internal.compute_viewport == block_render.compute_viewport, "expected block._internal re-export")

-- Sticky viewport keeps scroll_top stable while moving within window and snaps row 2 header
local s1, e1 = block_render.compute_viewport(20, 3, 5, 1)
eq("w17 vp initial start", s1, 1)
eq("w17 vp initial end", e1, 5)
local s2, e2 = block_render.compute_viewport(20, 8, 5, s1)
eq("w17 vp scroll down start", s2, 4)
eq("w17 vp scroll down end", e2, 8)
local s3, e3 = block_render.compute_viewport(20, 6, 5, s2)
eq("w17 vp sticky move up inside window", s3, 4)
eq("w17 vp sticky end", e3, 8)
local s4, e4 = block_render.compute_viewport(20, 2, 5, 3)
eq("w17 vp keep header above row 2", s4, 1)
eq("w17 vp header end", e4, 5)

-- row_is_minute_stable bypasses < 60s age or < 60s limit countdown
assert(block_render.row_is_minute_stable({ updated_epoch = w16_now - 300, state = "idle" }, w16_now), "expected >60s pane stable")
assert(not block_render.row_is_minute_stable({ updated_epoch = w16_now - 15, state = "idle" }, w16_now), "expected <60s pane unstable")
assert(not block_render.row_is_minute_stable({ updated_epoch = w16_now - 300, state = "limit_hit", reset_epoch = w16_now + 30 }, w16_now), "expected <60s reset unstable")

-- Alerts-only filter (!), reset all filters (0), page navigation ([/]), opt.own choice guard, and _row_cache
local w17_dispatch_calls = 0
local w17_now = 1798365660
local w17_sessions = {
  { session_id = "s-a1", label = "AlertLim" },
  { session_id = "s-a2", label = "AskOnly" },
  { session_id = "s-w1", label = "Work1" },
  { session_id = "s-w2", label = "Work2" },
  { session_id = "s-w3", label = "Work3" },
  { session_id = "s-q1", label = "Quiet1" },
}
local w17_cls = block_mod.register({
  block_type = function(def) return def end,
  time = { now = function() return w17_now end },
  call = function(method, payload)
    if method == "session.list" then return { sessions = w17_sessions } end
    if method == "session.attach" then return {} end
    if method == "session.list_blocks" then return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } } end
    if method == "com.superlogical.terminal.program_status" then
      local sid = payload.session_id
      if sid == "s-a1" then
        return { records = { { state = "idle", app = "claude-code", msg = "You've hit your usage limit. Resets in 2h.", updated_at = "2026-12-27T09:00:00Z" } } }
      elseif sid == "s-a2" then
        return { records = { { state = "idle", app = "codex", msg = "Ready to ship?", updated_at = "2026-12-27T09:00:00Z" } } }
      elseif sid:sub(1, 3) == "s-w" then
        return { records = { { state = "working", app = "codex", msg = "Building", updated_at = "2026-12-27T09:00:00Z" } } }
      end
      return { records = { { state = "idle", app = "codex", msg = "Done", updated_at = "2026-12-27T09:00:00Z" } } }
    end
    if method == "com.superlogical.terminal.process" then
      return { foreground = { name = "codex", pid = 123, cwd = w16_repo } }
    end
    if method == "com.superlogical.terminal.format" then
      return { content = "ok\n" }
    end
    if method == "com.superlogical.terminal.input" or method == "com.superlogical.terminal.write" then
      w17_dispatch_calls = w17_dispatch_calls + 1
      return true
    end
    return {}
  end,
}, { refresh_seconds = 10 })

local w17_inst = { redraw = function() end }
w17_cls.create(w17_inst)
-- Small height triggers scrolling + populates _row_cache
w17_cls.draw(w17_inst, { width = 90, height = 8, print = function() end })
assert(type(w17_inst._row_cache) == "table" and next(w17_inst._row_cache.rows) ~= nil, "expected _row_cache populated")
local rcache_ref = w17_inst._row_cache
w17_cls.draw(w17_inst, { width = 90, height = 8, print = function() end })
assert(w17_inst._row_cache == rcache_ref, "expected _row_cache reused on steady redraw")

-- Paging down with ] advances selection by viewport page size and updates scroll_top
local before_pg = w17_inst.selected
w17_cls.key(w17_inst, { key = "]" })
assert(w17_inst.selected ~= before_pg, "expected ] to page down selection")
w17_cls.draw(w17_inst, { width = 90, height = 8, print = function() end })
assert(w17_inst.scroll_top > 1, "expected scroll_top > 1 after paging down")
w17_cls.key(w17_inst, { key = "[" })
w17_cls.draw(w17_inst, { width = 90, height = 8, print = function() end })
eq("w17 page up restored top", w17_inst.scroll_top, 1)

-- ! toggles alerts-only filter (only AlertLim visible, not AskOnly/Work/Quiet)
w17_cls.key(w17_inst, { key = "!" })
assert(w17_inst.alerts_only == true, "expected alerts_only enabled")
local a_lines = {}
w17_cls.draw(w17_inst, { width = 90, height = 16, print = function(_, _, _, s) a_lines[#a_lines + 1] = s end })
local a_dump = table.concat(a_lines, "\n")
assert(a_dump:find("[!alerts]", 1, true) ~= nil, "expected [!alerts] header badge")
assert(a_dump:find("AlertLim", 1, true) ~= nil, "expected AlertLim in alerts filter")
assert(a_dump:find("AskOnly", 1, true) == nil, "expected AskOnly hidden in alerts filter")
assert(a_dump:find("Work1", 1, true) == nil, "expected Work1 hidden in alerts filter")

-- 0 resets all active filters in one keystroke
w17_cls.key(w17_inst, { key = "z" })
w17_cls.key(w17_inst, { key = "0" })
assert(not w17_inst.alerts_only and not w17_inst.hide_quiet, "expected 0 to clear all filters")
assert(w17_inst.status_notice and w17_inst.status_notice.text == "Cleared all filters", "expected clear notice")

-- Client-side guard for opt.own choice option avoids doomed dispatch RPC
w17_inst.choice_active = true
w17_inst.choice_target = {
  session_id = "s-a1",
  block_id = "b1",
  label = "AlertLim",
  pid = 123,
  choice = {
    kind = "question",
    text = "prompt",
    options = {
      { n = 1, label = "Proceed", own = false },
      { n = 2, label = "Type something", own = true },
    },
  },
}
w17_cls.key(w17_inst, { key = "2" })
eq("w17 opt.own avoided dispatch RPC", w17_dispatch_calls, 0)
assert(w17_inst.choice_active == false, "expected choice picker closed on opt.own")
assert(w17_inst.status_notice and w17_inst.status_notice.text:find("requires custom text", 1, true) ~= nil, "expected custom text guidance")

-- Wave 19B: stable selection by session:block key across refresh reordering, dead pin/mark GC, a/A alert jump, and l repo filter toggle
local w19_phase = 1
local w19_repo_b = "$WORK/w19-repo-b"
local w19_cls = block_mod.register({
  time = { now = function() return w17_now end },
  block_type = function(def) return def end,
  call = function(method, payload)
    if method == "session.list" then
      if w19_phase == 1 then
        return {
          sessions = {
            { session_id = "s-first", label = "FirstLim" },
            { session_id = "s-track", label = "TrackedWork" },
            { session_id = "s-dead", label = "DeadTab" },
          },
        }
      end
      -- Phase 2: s-dead exits, s-new-top inserts above s-track, shifting s-track to a different index
      return {
        sessions = {
          { session_id = "s-new-top", label = "NewAlert" },
          { session_id = "s-first", label = "FirstLim" },
          { session_id = "s-track", label = "TrackedWork" },
        },
      }
    end
    if method == "session.attach" then return {} end
    if method == "session.list_blocks" then return { blocks = { { block_id = "b1", creator_name = "com.superlogical.terminal" } } } end
    if method == "com.superlogical.terminal.program_status" then
      local sid = payload.session_id
      if sid == "s-first" or sid == "s-new-top" then
        return { records = { { state = "idle", app = "claude-code", msg = "You've hit your usage limit. Resets in 2h.", updated_at = "2026-12-27T09:00:00Z" } } }
      elseif sid == "s-track" then
        return { records = { { state = "working", app = "codex", msg = "Compiling", updated_at = "2026-12-27T09:00:00Z" } } }
      end
      return { records = { { state = "idle", app = "codex", msg = "Quiet", updated_at = "2026-12-27T09:00:00Z" } } }
    end
    if method == "com.superlogical.terminal.process" then
      local cwd = (payload.session_id == "s-track") and w19_repo_b or w16_repo
      return { foreground = { name = "codex", pid = 123, cwd = cwd } }
    end
    if method == "com.superlogical.terminal.format" then
      return { content = "ok\n" }
    end
    return {}
  end,
}, { refresh_seconds = 10 })

local w19_inst = { redraw = function() end }
w19_cls.create(w19_inst)
-- Pin and mark s-dead (row 3), then select s-track (row 2)
w19_cls.key(w19_inst, { key = "G" })
eq("w19 selected s-dead", w19_inst.snapshot.panes[w19_inst.selected].session_id, "s-dead")
w19_cls.key(w19_inst, { key = "P" })
w19_cls.key(w19_inst, { key = "x" })
assert(w19_inst.pinned["s-dead:b1"] == true and w19_inst.marked["s-dead:b1"] == true, "expected s-dead pinned and marked")
-- Move to s-track (with s-dead pinned at top: s-dead, s-first, s-track -> G goes to s-track)
w19_cls.key(w19_inst, { key = "G" })
eq("w19 selected s-track before refresh", w19_inst.snapshot.panes[w19_inst.selected].session_id, "s-track")
eq("w19 selected_key tracked", w19_inst.selected_key, "s-track:b1")

-- Refresh into phase 2: s-track moves index and s-dead exits
w19_phase = 2
w19_cls.key(w19_inst, { key = "r" })
eq("w19 selection stayed locked on s-track after reorder", w19_inst.snapshot.panes[w19_inst.selected].session_id, "s-track")
assert(w19_inst.pinned["s-dead:b1"] == nil and w19_inst.marked["s-dead:b1"] == nil, "expected exited pane pruned from pinned and marked")

-- l toggles filter directly to s-track's repo and back to all
w19_cls.key(w19_inst, { key = "l" })
eq("w19 l filtered to selected repo", w19_inst.repo_filter, "w19-repo-b")
w19_cls.key(w19_inst, { key = "l" })
eq("w19 second l cleared repo filter", w19_inst.repo_filter, "all")

-- a / A jump across alert panes in displayed order
w19_cls.key(w19_inst, { key = "a" })
local first_alert = w19_inst.snapshot.panes[w19_inst.selected].session_id
assert(first_alert == "s-new-top" or first_alert == "s-first", "expected a to jump to an alert pane, got " .. tostring(first_alert))
w19_cls.key(w19_inst, { key = "a" })
local second_alert = w19_inst.snapshot.panes[w19_inst.selected].session_id
assert((second_alert == "s-new-top" or second_alert == "s-first") and second_alert ~= first_alert, "expected second a to step to next alert")
w19_cls.key(w19_inst, { key = "A" })
eq("w19 A stepped back to previous alert", w19_inst.snapshot.panes[w19_inst.selected].session_id, first_alert)

-- build_help_lines returns a shared constant table (zero per-draw allocation)
assert(block_render.build_help_lines() == block_render.build_help_lines(), "expected build_help_lines to reuse constant table")
-- build_search_haystack must not truncate on nil intermediate fields (Lua 5.1 sparse #fields hazard)
local sparse_hs = block_render.build_search_haystack({ harness = "codex", repo = "pigeon", url = "https://github.com/a/b/pull/99" })
assert(sparse_hs:find("pigeon", 1, true) ~= nil and sparse_hs:find("pull/99", 1, true) ~= nil, "expected sparse haystack to include repo and url")

print("PASS_LUA_UNIT")
EOF

lua_out=$(rex do "$LUA_TEST")
echo "$lua_out" | grep -q "PASS_LUA_UNIT" || {
  echo "Lua unit tests failed: $lua_out" >&2
  exit 1
}

# 2. Live isolated Rex E2E: real sessions + worktree + --triage + away-note + TOCTOU --choose/--reply + Lua live calls.
python3 -I - "$ROOT" "$WORK" <<'PY'
import json
import os
import subprocess
import sys
import time
from pathlib import Path

root = Path(sys.argv[1])
work = Path(sys.argv[2])
bin_path = root / "bin" / "rex-pigeon-status"
state_dir = work / "state"

# Create a real git repo and <repo>.worktrees/<branch> worktree inside isolated $HOME.
git_env = dict(
    os.environ,
    GIT_CONFIG_GLOBAL="/dev/null",
    GIT_AUTHOR_NAME="a",
    GIT_AUTHOR_EMAIL="a@b",
    GIT_COMMITTER_NAME="a",
    GIT_COMMITTER_EMAIL="a@b",
)
repo_dir = work / "Code" / "demo-app"
repo_dir.mkdir(parents=True)
subprocess.run(["git", "init", "-q"], cwd=repo_dir, env=git_env, check=True)
subprocess.run(["git", "symbolic-ref", "HEAD", "refs/heads/main"], cwd=repo_dir, env=git_env, check=True)
subprocess.run(["git", "commit", "-q", "--allow-empty", "-m", "init"], cwd=repo_dir, env=git_env, check=True)
wt_dir = work / "Code" / "demo-app.worktrees" / "feat-triage"
subprocess.run(["git", "worktree", "add", "-q", "-b", "feat/triage", str(wt_dir)], cwd=repo_dir, env=git_env, check=True)

rule = "─" * 56
dashes = "╌" * 56


def wait_capture(sid, bid, needle, timeout=10.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        out = subprocess.check_output(["rex", "block", "capture", "-s", sid, "-b", bid, "--trim"], text=True)
        if needle in out:
            return out
        time.sleep(0.05)
    raise RuntimeError(f"Timed out waiting for {needle!r} in {bid}")


def wait_status(sid, bid, want_state, timeout=10.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        out = subprocess.check_output(
            ["rex", "api", "call", "-s", sid, "com.superlogical.terminal.program_status", json.dumps({"block_id": bid, "args": {}})],
            text=True,
        )
        recs = json.loads(out).get("records") or []
        if any(r.get("state") == want_state for r in recs):
            return
        time.sleep(0.05)
    raise RuntimeError(f"Timed out waiting for state={want_state}")


def run_cli(*extra, expect_rc=0):
    env = dict(os.environ, REX_PIGEON_DISABLE_QUOTAS="1")
    proc = subprocess.run(
        [sys.executable, "-I", str(bin_path), "--state-dir", str(state_dir), *extra],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    if proc.returncode != expect_rc:
        raise RuntimeError(f"Expected rc={expect_rc}, got {proc.returncode}: stdout={proc.stdout!r} stderr={proc.stderr!r}")
    return proc.stdout


sids = []
try:
    # Session 1: Blocked Claude Code permission prompt running inside worktree.
    choice_log = work / "choice.txt"
    perm_driver = (
        "import os, pathlib, sys, termios, tty, time\n"
        f"os.chdir({json.dumps(str(wt_dir))})\n"
        f"work = pathlib.Path({json.dumps(str(work))})\n"
        f"log = pathlib.Path({json.dumps(str(choice_log))})\n"
        "def show(cmd):\n"
        "    sys.stdout.write('\\033[2J\\033[H')\n"
        f"    sys.stdout.write({json.dumps(rule)} + '\\n')\n"
        "    sys.stdout.write(' Bash command\\n Clean output\\n')\n"
        f"    sys.stdout.write({json.dumps(dashes)} + '\\n')\n"
        "    sys.stdout.write(' ' + cmd + '\\n')\n"
        f"    sys.stdout.write({json.dumps(dashes)} + '\\n\\n')\n"
        "    sys.stdout.write(' Do you want to proceed?\\n')\n"
        "    sys.stdout.write(' ❯ 1. Yes\\n')\n"
        "    sys.stdout.write('   2. No\\n\\n')\n"
        "    sys.stdout.write(' tab to amend · esc to cancel\\n')\n"
        "    sys.stdout.flush()\n"
        "show('rm -rf build')\n"
        "sys.stdout.write('\\033]7501;state=blocked:kind=permission:app=claude-code\\033\\\\'); sys.stdout.flush()\n"
        "while not (work / 'mutate-prompt').exists(): time.sleep(0.05)\n"
        "show('rm -rf dist')\n"
        "fd = sys.stdin.fileno()\n"
        "old = termios.tcgetattr(fd)\n"
        "try:\n"
        "    tty.setraw(fd)\n"
        "    ch = sys.stdin.read(1)\n"
        "    log.write_text(ch)\n"
        "finally:\n"
        "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n"
        "while not (work / 'done').exists(): time.sleep(0.05)\n"
    )
    c1 = json.loads(
        subprocess.check_output(
            ["rex", "session", "new", "Latus Perm Tab", "--keep-open", "--json", "--", sys.executable, "-c", perm_driver],
            text=True,
        )
    )
    sid1 = c1["session_id"]
    sids.append(sid1)
    bid1 = json.loads(subprocess.check_output(["rex", "block", "ls", "-s", sid1, "--json"], text=True))["blocks"][0]["block_id"]
    wait_status(sid1, bid1, "blocked")
    wait_capture(sid1, bid1, "tab to amend")

    # Session 2: Idle agent ending on a question, reads reply line into reply.txt.
    reply_log = work / "reply.txt"
    ask_driver = (
        "import pathlib, sys, time\n"
        f"work = pathlib.Path({json.dumps(str(work))})\n"
        f"log = pathlib.Path({json.dumps(str(reply_log))})\n"
        "sys.stdout.write('Patched the parser.\\nShould I ship this PR?\\n'); sys.stdout.flush()\n"
        "sys.stdout.write('\\033]7501;state=idle:app=codex\\033\\\\'); sys.stdout.flush()\n"
        "line = sys.stdin.readline().strip()\n"
        "log.write_text(line)\n"
        "while not (work / 'done').exists(): time.sleep(0.05)\n"
    )
    c2 = json.loads(
        subprocess.check_output(
            ["rex", "session", "new", "Ask Tab", "--keep-open", "--json", "--", sys.executable, "-c", ask_driver],
            text=True,
        )
    )
    sid2 = c2["session_id"]
    sids.append(sid2)
    bid2 = json.loads(subprocess.check_output(["rex", "block", "ls", "-s", sid2, "--json"], text=True))["blocks"][0]["block_id"]
    wait_status(sid2, bid2, "idle")
    wait_capture(sid2, bid2, "Should I ship this PR?")

    # Session 3: Working agent that will finish before second triage poll (tests away-note delta).
    work_driver = (
        "import pathlib, sys, time\n"
        f"work = pathlib.Path({json.dumps(str(work))})\n"
        "sys.stdout.write('\\033]7501;state=working:app=codex\\033\\\\'); sys.stdout.flush()\n"
        "while not (work / 'finish-work').exists(): time.sleep(0.05)\n"
        "sys.stdout.write('All checks passed.\\n'); sys.stdout.flush()\n"
        "sys.stdout.write('\\033]7501;state=done:app=codex\\033\\\\'); sys.stdout.flush()\n"
        "while not (work / 'done').exists(): time.sleep(0.05)\n"
    )
    c3 = json.loads(
        subprocess.check_output(
            ["rex", "session", "new", "Work Tab", "--keep-open", "--json", "--", sys.executable, "-c", work_driver],
            text=True,
        )
    )
    sid3 = c3["session_id"]
    sids.append(sid3)
    bid3 = json.loads(subprocess.check_output(["rex", "block", "ls", "-s", sid3, "--json"], text=True))["blocks"][0]["block_id"]
    wait_status(sid3, bid3, "working")

    # First triage poll: 2 needs_you, 1 working, 0 quiet; worktree resolved to demo-app + feat/triage.
    snap1 = json.loads(run_cli("--triage", "--format", "json"))
    assert snap1["counts"] == {"needs_you": 2, "working": 1, "quiet": 0, "total": 3}, snap1["counts"]
    by_sid = {p["session_id"]: p for p in snap1["panes"]}
    assert by_sid[sid1]["bucket"] == "needs_you" and by_sid[sid1]["reason"] == "permission"
    assert by_sid[sid1]["repo"] == "demo-app" and by_sid[sid1]["branch"] == "feat/triage", by_sid[sid1]
    assert by_sid[sid1]["is_worktree"] is True
    assert by_sid[sid1]["can_choose"] is True and by_sid[sid1]["choice"] is not None
    stale_hash = by_sid[sid1]["choice"]["prompt_hash"]

    assert by_sid[sid2]["bucket"] == "needs_you" and by_sid[sid2]["reason"] == "question"
    assert by_sid[sid3]["bucket"] == "working"

    # Mutate permission prompt BEFORE dispatching choice -> TOCTOU must abort (exit 3)!
    (work / "mutate-prompt").touch()
    wait_capture(sid1, bid1, "rm -rf dist")
    aborted = json.loads(
        run_cli("--choose", "--session", sid1, "--block", bid1, "--choice", "2", "--expected-prompt-hash", stale_hash, expect_rc=3)
    )
    assert aborted["ok"] is False and aborted["result"] == "changed", aborted
    assert not choice_log.exists(), "Stale choice must not send any key"

    # Finish session 3 and poll triage again with --away-min-seconds 0 -> away_note surfaces '1 finished'.
    (work / "finish-work").touch()
    wait_status(sid3, bid3, "done")
    snap2 = json.loads(run_cli("--triage", "--format", "json", "--away-min-seconds", "0"))
    assert snap2["counts"] == {"needs_you": 2, "working": 0, "quiet": 1, "total": 3}, snap2["counts"]
    assert snap2["away_note"] is not None and "1 finished" in snap2["away_note"]["text"], snap2["away_note"]

    # Fresh prompt hash succeeds and delivers '2' to the target pane.
    fresh_hash = {p["session_id"]: p for p in snap2["panes"]}[sid1]["choice"]["prompt_hash"]
    chosen = json.loads(
        run_cli("--choose", "--session", sid1, "--block", bid1, "--choice", "2", "--expected-prompt-hash", fresh_hash, expect_rc=0)
    )
    assert chosen["ok"] is True and chosen["result"] == "sent", chosen
    deadline = time.monotonic() + 5.0
    while not choice_log.exists() and time.monotonic() < deadline:
        time.sleep(0.05)
    assert choice_log.read_text() == "2", f"Unexpected received choice: {choice_log.read_text()!r}"

    # Reply refuses blocked pane (sid1), succeeds on idle question pane (sid2).
    blocked_rep = json.loads(
        run_cli("--reply", "--session", sid1, "--block", bid1, "--text", "nope", expect_rc=3)
    )
    assert blocked_rep["result"] == "blocked", blocked_rep

    # Exercise live Lua triage + dispatch_reply via rex do against real isolated Rex 1.0.1!
    live_lua = work / "live-lua.lua"
    live_lua.write_text(
        f'package.path = "{root}/lua/?.lua;{root}/lua/?/init.lua;" .. package.path\n'
        'local triage = require("rex_status.triage")\n'
        'local snap = assert(triage.gather_triage(rex, {}, {}))\n'
        'assert(snap.counts.needs_you == 2 and snap.counts.quiet == 1, "unexpected live lua counts")\n'
        f'local r = triage.dispatch_reply(rex, {{ session_id = "{sid2}", block_id = "{bid2}", text = "ship it now", expected_state = "idle" }})\n'
        'assert(r.ok and r.result == "sent", "live lua reply failed: " .. tostring(r.reason))\n'
        'print("PASS_LIVE_LUA")\n',
        encoding="utf-8",
    )
    live_out = subprocess.check_output(["rex", "do", str(live_lua)], text=True)
    assert "PASS_LIVE_LUA" in live_out, live_out
    deadline = time.monotonic() + 5.0
    while not reply_log.exists() and time.monotonic() < deadline:
        time.sleep(0.05)
    assert reply_log.read_text() == "ship it now", f"Unexpected reply: {reply_log.read_text()!r}"

    # Verify triage-state.json never leaks session labels or screen text.
    ts_dump = (state_dir / "triage-state.json").read_text(encoding="utf-8")
    for leak in ("Latus", "rm -rf", "Should I ship"):
        assert leak not in ts_dump, f"Unexpected leak in triage-state.json: {leak}"

    # Human text output smoke check.
    txt = run_cli("--triage", "--format", "text", "--no-state-update")
    assert "rex-status triage:" in txt and "demo-app@feat/triage" in txt, txt
    print("PASS rex-triage E2E against isolated Rex 1.0.1 (Python CLI + Lua live actions verified)")
finally:
    (work / "done").touch()
    for sid in sids:
        subprocess.run(["rex", "session", "kill", sid], check=False)
PY
