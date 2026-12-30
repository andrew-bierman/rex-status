-- rex-status: Amber-compatible Lua 5.1 plugin for rex-status shell wrappers,
-- attention-sorted triage, TOCTOU-safe reply/choice dispatch, and optional
-- Rex 1.1+ Lua block integration.
local triage = require("rex_status.triage")

local M = {}

M.version = "0.13.0"

local VALID_SHELLS = { bash = true, zsh = true, fish = true }
local RC_FILES = {
  bash = "~/.bashrc",
  zsh = "${ZDOTDIR:-~}/.zshrc",
  fish = "${XDG_CONFIG_HOME:-~/.config}/fish/config.fish",
}

-- Unlike bash and zsh, fish treats \\ and \' as escapes inside single quotes.
local function shell_quote(value, shell)
  if shell == "fish" then
    return "'" .. value:gsub("[\\']", "\\%0") .. "'"
  end
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function normalize_dir(dir)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  if dir:match("^/+$") then
    return "/"
  end
  return (dir:gsub("/+$", ""))
end

local function join_path(base, rel)
  if not base or base == "" then
    return rel
  end
  if base == "/" then
    return "/" .. rel
  end
  return base .. "/" .. rel
end

local function parse_shell(args)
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
  return shell
end

-- The checkout this file was loaded from, for callers that pass neither ctx nor opts.dir.
local function own_root()
  return normalize_dir(debug.getinfo(1, "S").source:match("^@?(/.*)/lua/rex_status/init%.lua$"))
end

local function resolve_root(opts, ctx)
  if type(ctx) == "table" then
    local mod_dir = normalize_dir(ctx.module_dir)
    if mod_dir then
      return mod_dir
    end
    local ctx_dir = normalize_dir(ctx.dir)
    if ctx_dir then
      return ctx_dir
    end
  end
  if type(opts) == "table" then
    local opt_dir = normalize_dir(opts.dir)
    if opt_dir then
      return opt_dir
    end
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
  local triage_state = type(opts.triage_state) == "table" and opts.triage_state or {}

  rex.action({
    name = "rex_status_info",
    title = "Rex Status: Show Shell Setup",
    category = "Status",
    description = "Return the rex-status version, resolved plugin paths, CLI tool paths, and shell source snippet without writing files.",
    keywords = "rex status shell wrapper bellwether setup presets tools",
    args = { shell = "string?" },
    run = function(_, args)
      -- Rex 1.0.1 does not type-check --args JSON, so shell can be a number or boolean here.
      local shell = parse_shell(args)
      local script_rel = "shell/rex-status." .. shell
      local script_path = join_path(root, script_rel)
      local bin_dir = join_path(root, "bin")
      return {
        version = M.version,
        plugin_dir = root,
        bin_dir = bin_dir,
        shell_script = script_path,
        rc_file = RC_FILES[shell],
        presets_file = join_path(root, "presets/presets.toml"),
        shims_installer = join_path(root, "shell/install-shims.sh"),
        tools = {
          ci_wait = join_path(bin_dir, "ci-wait"),
          ci_wait_jobs = join_path(bin_dir, "ci-wait-jobs"),
          rex_omni = join_path(bin_dir, "rex-omni"),
          rex_pigeon_status = join_path(bin_dir, "rex-pigeon-status"),
        },
        source_line = "source " .. shell_quote(script_path, shell),
      }
    end,
  })

  rex.action({
    name = "rex_status_shims_info",
    title = "Rex Status: Show Non-Interactive PATH Shim Setup",
    category = "Status",
    description = "Return the non-interactive PATH shim install command and shell PATH snippet without writing files.",
    keywords = "rex status shims path non-interactive agent bellwether install",
    args = {
      shell = "string?",
      destination = "string?",
    },
    run = function(_, args)
      local shell = parse_shell(args)
      local installer = join_path(root, "shell/install-shims.sh")
      local raw_dest = type(args) == "table" and args.destination or nil
      if raw_dest ~= nil and type(raw_dest) ~= "string" then
        error("invalid destination: expected string", 0)
      end
      local custom_dest = nil
      if type(raw_dest) == "string" and raw_dest ~= "" then
        if raw_dest:find("[%z\r\n]") then
          error("invalid destination: control characters are not allowed", 0)
        end
        custom_dest = normalize_dir(raw_dest)
      end

      local shims_dir
      local bin_dir
      local install_cmd
      local path_line
      if custom_dest then
        shims_dir = custom_dest
        bin_dir = join_path(custom_dest, "bin")
        install_cmd = shell_quote(installer, shell) .. " " .. shell_quote(custom_dest, shell)
        if shell == "fish" then
          path_line = "fish_add_path --prepend " .. shell_quote(bin_dir, "fish")
        else
          path_line = "export PATH=" .. shell_quote(bin_dir, shell) .. ':"$PATH"'
        end
      else
        install_cmd = shell_quote(installer, shell)
        if shell == "fish" then
          shims_dir = "$HOME/.local/share/rex-status-shims"
          bin_dir = shims_dir .. "/bin"
          path_line = 'set -l _rex_shims (set -q XDG_DATA_HOME; and echo "$XDG_DATA_HOME"; or echo "$HOME/.local/share")/rex-status-shims/bin; fish_add_path --prepend "$_rex_shims"'
        else
          shims_dir = "${XDG_DATA_HOME:-$HOME/.local/share}/rex-status-shims"
          bin_dir = shims_dir .. "/bin"
          path_line = 'export PATH="${XDG_DATA_HOME:-$HOME/.local/share}/rex-status-shims/bin:$PATH"'
        end
      end

      return {
        version = M.version,
        plugin_dir = root,
        installer = installer,
        shims_dir = shims_dir,
        bin_dir = bin_dir,
        install_command = install_cmd,
        path_line = path_line,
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
