-- rex-status: Amber-compatible Lua 5.1 shim for rex-status shell wrappers
-- and CLI tools (bin/ci-wait, bin/rex-omni).
local M = {}

M.version = "0.2.3"

local VALID_SHELLS = { bash = true, zsh = true, fish = true }

local function shell_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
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
  return nil
end

--- Register rex-status actions without side effects, writes, or network calls.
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
      local shell = (type(args) == "table" and type(args.shell) == "string" and args.shell ~= "")
        and args.shell or "zsh"
      if not VALID_SHELLS[shell] then
        error("unsupported shell '" .. shell .. "': expected bash, zsh, or fish", 0)
      end
      local script_rel = "shell/rex-status." .. shell
      local script_path = root and (root .. "/" .. script_rel) or script_rel
      return {
        version = M.version,
        plugin_dir = root,
        bin_dir = root and (root .. "/bin") or "bin",
        shell_script = script_path,
        source_line = "source " .. shell_quote(script_path),
      }
    end,
  })

  return { version = M.version, plugin_dir = root }
end

return M
