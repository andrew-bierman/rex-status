-- Pure Lua 5.1 text, time, URL, harness, and git worktree resolution helpers
-- extracted from rex_status.triage.
local M = {}

M.DEFAULT_STALE_DAYS = 2
M.DEFAULT_AWAY_MIN_SECONDS = 300
M.MAX_RESET_IN_SECONDS = 365 * 86400

local MIN_EPOCH_S, MAX_EPOCH_S = 978307200, 4102444800 -- 2001-01-01 .. 2100-01-01
local MONTH_DAYS = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
local UNIT_SECS = { d = 86400, h = 3600, m = 60, s = 1 }
local UNIT_ORDER = { d = 1, h = 2, m = 3, s = 4 }

local DEFAULT_BRANCHES = { main = true, master = true, develop = true }
local HARNESS_ALIASES = {
  claude = "claude-code",
  ["claude-code"] = "claude-code",
  codex = "codex",
  opencode = "opencode",
  agy = "agy",
  antigravity = "agy",
  pi = "pi",
}

local function clean(text)
  return (tostring(text or ""):gsub("%c", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end
M.clean = clean

local function plain(text)
  return (tostring(text or ""):gsub("`", ""):gsub("%*%*", ""))
end
M.plain = plain

local function now_epoch(rex_api)
  if type(rex_api) == "table" and type(rex_api.time) == "table" and type(rex_api.time.now) == "function" then
    return rex_api.time.now()
  end
  return os.time()
end
M.now_epoch = now_epoch

local function days_in_month(y, mo)
  if mo == 2 then
    local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
    return leap and 29 or 28
  end
  return MONTH_DAYS[mo]
end

local iso_epoch_cache = {}
local iso_epoch_cache_count = 0

--- Parse an RFC3339/ISO-8601 timestamp into epoch seconds, or return nil.
--- Mirrors bin/rex-pigeon-status: offsets are applied (not ignored), impossible
--- dates/times are rejected, and the result must fall in the accepted epoch range.
function M.parse_iso_epoch(raw, rex_api)
  if type(raw) == "number" then
    if raw ~= raw or raw < MIN_EPOCH_S or raw >= MAX_EPOCH_S then return nil end
    return math.floor(raw)
  end
  if type(raw) ~= "string" or raw == "" then
    return nil
  end
  local cached = iso_epoch_cache[raw]
  if cached ~= nil then
    return cached ~= false and cached or nil
  end
  local function cache_put(val)
    if iso_epoch_cache_count >= 512 then
      iso_epoch_cache = {}
      iso_epoch_cache_count = 0
    end
    iso_epoch_cache[raw] = val ~= nil and val or false
    iso_epoch_cache_count = iso_epoch_cache_count + 1
    return val
  end
  if type(rex_api) == "table" and type(rex_api.time) == "table" and type(rex_api.time.parse) == "function" then
    local ok, parsed = pcall(rex_api.time.parse, raw)
    if ok and type(parsed) == "number" and parsed == parsed
      and parsed >= MIN_EPOCH_S and parsed < MAX_EPOCH_S then
      return cache_put(math.floor(parsed))
    end
  end
  local y, mo, d, h, mi, s, rest = raw:match(
    "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
  if not y then
    return cache_put(nil)
  end
  -- Lua patterns have no optional groups, so strip a fractional part first.
  if rest:sub(1, 1) == "." then
    local frac_rest = rest:match("^%.%d+(.*)$")
    if not frac_rest then return cache_put(nil) end
    rest = frac_rest
  end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  h, mi, s = tonumber(h), tonumber(mi), tonumber(s)
  if mo < 1 or mo > 12 or d < 1 or d > days_in_month(y, mo)
    or h > 23 or mi > 59 or s > 59 then
    return cache_put(nil)
  end
  local offset = 0
  if rest ~= "" and rest ~= "Z" and rest ~= "z" then
    local sign, oh, om = rest:match("^([+-])(%d%d):(%d%d)$")
    oh, om = tonumber(oh), tonumber(om)
    if not oh or oh > 23 or om > 59 then return cache_put(nil) end
    offset = (oh * 3600 + om * 60) * (sign == "-" and -1 or 1)
  end
  if mo < 3 then
    y = y - 1
    mo = mo + 12
  end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
    + math.floor((153 * mo - 457) / 5) + d - 719469
  local epoch = days * 86400 + h * 3600 + mi * 60 + s - offset
  if epoch < MIN_EPOCH_S or epoch >= MAX_EPOCH_S then return cache_put(nil) end
  return cache_put(epoch)
end

function M.format_age(seconds)
  if seconds < 60 then return "now" end
  if seconds < 3600 then return math.floor(seconds / 60) .. "m" end
  if seconds < 86400 then return math.floor(seconds / 3600) .. "h" end
  return math.floor(seconds / 86400) .. "d"
end

function M.format_countdown(seconds)
  local s = math.floor(tonumber(seconds) or 0)
  if s <= 0 then return "" end
  if s < 60 then return string.format("%ds", s) end
  if s < 3600 then return string.format("%dm", math.floor(s / 60)) end
  if s < 86400 then
    local h = math.floor(s / 3600)
    local m = math.floor((s % 3600) / 60)
    return m > 0 and string.format("%dh%dm", h, m) or string.format("%dh", h)
  end
  local d = math.floor(s / 86400)
  local h = math.floor((s % 86400) / 3600)
  return h > 0 and string.format("%dd%dh", d, h) or string.format("%dd", d)
end

function M.format_utc_iso(epoch)
  local ts = math.floor(tonumber(epoch) or 0)
  if ts < MIN_EPOCH_S or ts >= MAX_EPOCH_S then return nil end
  return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
end

--- Parse relative 'Resets in Xd Yh Zm Ws' banner text into bounded positive seconds.
function M.parse_reset_in_seconds(text)
  if type(text) ~= "string" or text == "" then return nil end
  local low = text:lower()
  if not low:find("resets", 1, true) then return nil end
  low = low:gsub("%s+", " ")
  local _, start_after = low:find("%f[%a]resets in ")
  if not start_after then return nil end
  -- Walk ordered duration units (d, h, m, s) directly on `low` so letter suffixes like "hours" are rejected.
  local total = 0
  local matched = false
  local pos = start_after + 1
  local last_order = 0
  while pos <= #low do
    local s_i, e_i, digits, unit = low:find("^%s*(%d+)%s*([dhms])", pos)
    if not s_i then break end
    local next_ch = low:sub(e_i + 1, e_i + 1)
    if next_ch:match("%a") then break end
    local order = UNIT_ORDER[unit]
    if order <= last_order then break end
    if #digits > 7 then return nil end
    local val = tonumber(digits)
    if not val then return nil end
    total = total + val * UNIT_SECS[unit]
    if total > M.MAX_RESET_IN_SECONDS then return nil end
    last_order = order
    matched = true
    pos = e_i + 1
  end
  if not matched or total <= 0 or total > M.MAX_RESET_IN_SECONDS then
    return nil
  end
  return total
end

--- Extract owner/repo slug from a GitHub remote URL or plain slug.
function M.parse_github_repo_slug(raw)
  if type(raw) ~= "string" then return nil end
  local text = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then return nil end
  local slug = text:match("github%.com[:/]([A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+)/?$")
  if slug then
    slug = slug:gsub("/+$", ""):gsub("%.git$", "")
  else
    slug = text:match("^([A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+)$")
  end
  if not slug or slug:find("..", 1, true) then return nil end
  local owner, repo = slug:match("^([^/]+)/([^/]+)$")
  if not owner or not repo or #owner > 100 or #repo > 100 then return nil end
  if owner == "." or repo == "." then return nil end
  return owner .. "/" .. repo
end

local function is_safe_https_url(url)
  if type(url) ~= "string" or #url < 12 or #url > 512 then return false end
  if url:sub(1, 8) ~= "https://" then return false end
  if url:find("[%c%s\"'`<>\\]") then return false end
  local host = url:match("^https://([A-Za-z0-9%.%-]+)")
  if not host or not host:find(".", 1, true) then return false end
  return url:match("^https://[A-Za-z0-9%-._~:/?#%[%]@!$&()*+,;=%%]+$") ~= nil
end
M.is_safe_https_url = is_safe_https_url

local function read_origin_slug_from_git_config(config_path, config_cache)
  if type(config_cache) == "table" and config_cache[config_path] ~= nil then
    return config_cache[config_path] ~= false and config_cache[config_path] or nil
  end
  local fh = io.open(config_path, "r")
  if not fh then
    if type(config_cache) == "table" then config_cache[config_path] = false end
    return nil
  end
  local in_origin = false
  local slug = nil
  local n = 0
  for raw in fh:lines() do
    n = n + 1
    if n > 512 then break end
    local line = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if line ~= "" and line:sub(1, 1) ~= "#" and line:sub(1, 1) ~= ";" then
      if line:sub(1, 1) == "[" then
        in_origin = (line:lower() == '[remote "origin"]')
      elseif in_origin then
        local key, val = line:match("^([^=]+)=(.*)$")
        if key and key:gsub("%s+$", ""):lower() == "url" then
          slug = M.parse_github_repo_slug(val)
          break
        end
      end
    end
  end
  fh:close()
  if type(config_cache) == "table" then
    config_cache[config_path] = slug or false
  end
  return slug
end

--- Extract an explicit GitHub PR, CI run, or issue URL from text (or PR #N when repo_slug is known).
--- Returns (url, kind, pr_number) or nil.
function M.extract_pr_ci_url(text, repo_slug)
  if type(text) ~= "string" or text == "" then return nil end
  if text:find("https://github.com/", 1, true) then
    local pr_url, pr_num = text:match("(https://github%.com/[A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+/pull/(%d+))")
    if pr_url and is_safe_https_url(pr_url) then
      return pr_url, "pr", tonumber(pr_num)
    end
    local ci_url = text:match("(https://github%.com/[A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+/actions/runs/%d+)")
    if ci_url and is_safe_https_url(ci_url) then
      return ci_url, "ci", nil
    end
    local issue_url = text:match("(https://github%.com/[A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+/issues/%d+)")
    if issue_url and is_safe_https_url(issue_url) then
      return issue_url, "issue", nil
    end
  end
  if type(repo_slug) == "string" and repo_slug ~= "" then
    local num = text:match("[Pp][Rr]%s*#(%d+)") or text:match("pull/(%d+)")
    if num and #num <= 7 then
      local constructed = "https://github.com/" .. repo_slug .. "/pull/" .. num
      if is_safe_https_url(constructed) then
        return constructed, "pr", tonumber(num)
      end
    end
  end
  return nil
end

local function build_repo_url(repo_slug, branch)
  if type(repo_slug) ~= "string" or repo_slug == "" then return nil end
  if type(branch) == "string" and branch ~= ""
    and not DEFAULT_BRANCHES[branch]
    and branch:match("^[A-Za-z0-9._/+%-]+$")
    and not branch:find("..", 1, true)
  then
    local url = "https://github.com/" .. repo_slug .. "/tree/" .. branch
    if is_safe_https_url(url) then return url end
  end
  local base = "https://github.com/" .. repo_slug
  return is_safe_https_url(base) and base or nil
end
M.build_repo_url = build_repo_url

function M.normalize_harness(raw)
  if type(raw) ~= "string" then return nil end
  local trimmed = clean(raw)
  if trimmed == "" then return nil end
  local token = trimmed:match("^(%S+)") or ""
  local base = (token:match("([^/]+)$") or token):lower()
  return HARNESS_ALIASES[base]
end

local function normalize_path(path)
  local is_abs = path:sub(1, 1) == "/"
  local parts = {}
  for seg in path:gmatch("[^/]+") do
    if seg == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        table.remove(parts)
      elseif not is_abs then
        parts[#parts + 1] = ".."
      end
    elseif seg ~= "." and seg ~= "" then
      parts[#parts + 1] = seg
    end
  end
  return (is_abs and "/" or "") .. table.concat(parts, "/")
end

local function read_first_line(path)
  local fh = io.open(path, "r")
  if not fh then return nil end
  local line = fh:read("*l")
  fh:close()
  return line
end

local function dirname(path)
  local p = path:gsub("/+$", "")
  if p == "" then return "/" end
  local parent = p:match("^(.*)/[^/]+$")
  if not parent or parent == "" then
    return p:sub(1, 1) == "/" and "/" or ""
  end
  return parent
end

local function basename(path)
  local p = path:gsub("/+$", "")
  return p:match("([^/]+)$") or ""
end

--- Resolve a directory or git worktree path (<repo>.worktrees/<branch> or real .git commondir)
--- back to { repo, repo_slug, repo_url, branch, is_worktree }. Optional cache table memoizes
--- repeated cwds and optional config_cache memoizes parsed .git/config origin slugs across worktrees.
function M.resolve_worktree(cwd, cache, config_cache)
  if type(cwd) ~= "string" or cwd == "" then
    return { repo = nil, branch = nil, is_worktree = false }
  end
  if type(cache) == "table" and cache[cwd] ~= nil then
    return cache[cwd]
  end
  local trimmed = cwd:gsub("/+$", "")
  if trimmed == "" then
    return { repo = nil, branch = nil, is_worktree = false }
  end
  if type(cache) == "table" and cache[trimmed] ~= nil then
    cache[cwd] = cache[trimmed]
    return cache[trimmed]
  end

  local path_repo, path_branch = trimmed:match("([^/]+)%.worktrees/([^/]+)")
  local is_worktree = path_repo ~= nil
  local git_repo, git_branch, head_known, origin_slug = nil, nil, false, nil

  -- Walk upward looking for a readable .git file (worktree) or .git/HEAD (repo).
  local cur = trimmed
  for _ = 1, 64 do
    local git_dir, head = nil, nil
    local dot_git = cur .. "/.git"
    local dot_line = read_first_line(dot_git)
    if dot_line and dot_line:match("^gitdir:%s*") then
      local target = dot_line:gsub("^gitdir:%s*", ""):gsub("%s+$", "")
      if target ~= "" then
        if target:sub(1, 1) == "/" then
          git_dir = normalize_path(target)
        else
          git_dir = normalize_path(cur .. "/" .. target)
        end
      end
    else
      head = read_first_line(dot_git .. "/HEAD")
      if head ~= nil then
        git_dir = dot_git
      end
    end

    if git_dir then
      if head == nil then
        head = read_first_line(git_dir .. "/HEAD")
      end
      if head then
        head_known = true
        local ref = head:match("^ref:%s*refs/heads/(.+)$")
        if ref and ref ~= ".invalid" then
          git_branch = ref:gsub("%s+$", "")
        end
      end
      local common_dir = nil
      local common_raw = read_first_line(git_dir .. "/commondir")
      if common_raw ~= nil then
        is_worktree = true
        common_raw = common_raw:gsub("%s+$", "")
        if common_raw ~= "" then
          if common_raw:sub(1, 1) == "/" then
            common_dir = normalize_path(common_raw)
          else
            common_dir = normalize_path(git_dir .. "/" .. common_raw)
          end
        else
          local wt_parent = git_dir:match("^(.*)/worktrees/[^/]+$")
          if wt_parent and wt_parent ~= "" then
            common_dir = wt_parent
          end
        end
        if common_dir then
          local base = basename(common_dir)
          if base:sub(1, 1) == "." then
            git_repo = basename(dirname(common_dir))
          else
            git_repo = base:gsub("%.git$", "")
          end
        end
      elseif head_known then
        git_repo = basename(cur)
      end
      origin_slug = read_origin_slug_from_git_config((common_dir or git_dir) .. "/config", config_cache)
      break
    end

    local parent = dirname(cur)
    if parent == cur or parent == "" then
      break
    end
    cur = parent
  end

  local repo = (git_repo and git_repo ~= "" and git_repo)
    or (path_repo and path_repo ~= "" and path_repo)
    or (origin_slug and origin_slug:match("/([^/]+)$"))
    or basename(trimmed)
  if repo == "" then repo = nil end
  local branch = head_known and git_branch or path_branch
  if branch == "" then branch = nil end
  local repo_url = build_repo_url(origin_slug, branch)
  local result = {
    repo = repo,
    repo_slug = origin_slug,
    repo_url = repo_url,
    branch = branch,
    is_worktree = is_worktree,
  }
  if type(cache) == "table" then
    cache[cwd] = result
    cache[trimmed] = result
  end
  return result
end

function M.format_repo_tag(repo, branch)
  if repo and branch and not DEFAULT_BRANCHES[branch] then
    return repo .. "@" .. branch
  end
  return repo or branch or "-"
end

return M
