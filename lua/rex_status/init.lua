-- rex-status: Amber-compatible Lua 5.1 plugin for rex-status shell wrappers,
-- attention-sorted triage, TOCTOU-safe reply/choice dispatch, and optional
-- Rex 1.1+ Lua block integration.
local triage = require("rex_status.triage")

local M = {}

M.version = "0.3.13"

local VALID_SHELLS = { bash = true, zsh = true, fish = true }
local triage_state = {}

-- Unlike bash and zsh, fish treats \\ and \' as escapes inside single quotes.
local function shell_quote(value, shell)
  if shell == "fish" then
    return "'" .. value:gsub("[\\']", "\\%0") .. "'"
  end
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

-- The checkout this file was loaded from, for callers that pass neither ctx nor opts.dir.
local function own_root()
  return debug.getinfo(1, "S").source:match("^@?(/.*)/lua/rex_status/init%.lua$")
end

local function resolve_root(opts, ctx)
  if type(ctx) == "table" then
    if type(ctx.module_dir) == "string" and ctx.module_dir ~= "" then
      return ctx.module_dir
    end
    if type(ctx.dir) == "string" and ctx.dir ~= "" then
      return ctx.dir
    end
  end
  if type(opts) == "table" and type(opts.dir) == "string" and opts.dir ~= "" then
    return opts.dir
  end
  return own_root()
end

--- Register rex-status actions (and Rex 1.1+ plugin block when available)
--- without side effects, disk writes, or network calls.
---@param opts table|nil
---@param ctx table|nil
function M.setup(opts, ctx)
  opts = type(opts) == "table" and opts or {}
  local root = resolve_root(opts, ctx)

  rex.action({
    name = "rex_status_info",
    title = "Rex Status: Show Shell Setup",
    category = "Status",
    description = "Return the rex-status version, resolved plugin paths, and shell source snippet without writing files.",
    keywords = "rex status shell wrapper bellwether setup",
    args = { shell = "string?" },
    run = function(_, args)
      -- Rex 1.0.1 does not type-check --args JSON, so shell can be a number or boolean here.
      local shell
      if type(args) == "table" then
        shell = args.shell
      end
      if shell == nil or shell == "" then
        shell = "zsh"
      end
      if not VALID_SHELLS[shell] then
        error("unsupported shell '" .. tostring(shell) .. "': expected bash, zsh, or fish", 0)
      end
      local script_rel = "shell/rex-status." .. shell
      local script_path = root and (root .. "/" .. script_rel) or script_rel
      return {
        version = M.version,
        plugin_dir = root,
        bin_dir = root and (root .. "/bin") or "bin",
        shell_script = script_path,
        source_line = "source " .. shell_quote(script_path, shell),
      }
    end,
  })

  rex.action({
    name = "rex_status_triage",
    title = "Rex Status: Triage Agent Panes",
    category = "Status",
    description = "Return attention-sorted agent panes (needs_you, working, quiet) with worktree resolution and away-note delta.",
    keywords = "rex status triage agents attention needs you away note worktree",
    args = {
      all_sessions = "boolean?",
      away_min_seconds = "integer?",
      stale_days = "integer?",
      update_state = "boolean?",
    },
    run = function(_, args)
      local snap, err = triage.gather_triage(rex, args, triage_state)
      if not snap then
        error(err or "unable to gather triage snapshot", 0)
      end
      return snap
    end,
  })

  rex.action({
    name = "rex_status_reply",
    title = "Rex Status: Safe Reply to Agent Pane",
    category = "Status",
    description = "Re-read the target pane right before sending a reply; aborts if the agent exited, changed, or is blocked on a choice.",
    keywords = "rex status reply agent toctou safe send",
    args = {
      session_id = "string",
      block_id = "string",
      text = "string",
      expected_pid = "integer?",
      expected_updated_at = "string?",
      expected_state = "string?",
    },
    run = function(_, args)
      return triage.dispatch_reply(rex, args)
    end,
  })

  rex.action({
    name = "rex_status_choose",
    title = "Rex Status: Safe Choice for Agent Prompt",
    category = "Status",
    description = "Re-read the target pane prompt right before sending a numbered choice; aborts if the prompt text, kind, or owner changed.",
    keywords = "rex status choose permission prompt toctou safe",
    args = {
      session_id = "string",
      block_id = "string",
      choice = "integer",
      expected_prompt = "string",
      expected_pid = "integer?",
      expected_updated_at = "string?",
      expected_kind = "string?",
    },
    run = function(_, args)
      return triage.dispatch_choice(rex, args)
    end,
  })

  local block_registered = false
  if type(rex.plugin) == "function" and opts.block ~= false then
    rex.plugin({
      name = "andrew-bierman.rex-status",
      module = "rex_status.block",
      settings = {
        dir = root,
        stale_days = opts.stale_days,
        away_min_seconds = opts.away_min_seconds,
        all_sessions = opts.all_sessions,
        refresh_seconds = opts.refresh_seconds,
      },
    })
    block_registered = true
  end

  return {
    version = M.version,
    plugin_dir = root,
    block_registered = block_registered,
  }
end

return M
