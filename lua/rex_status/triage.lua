-- Pure Lua 5.1 triage, worktree resolution, ask/prompt detection, away-note delta,
-- and TOCTOU-safe reply/choice dispatch adapted from asilachev/rex-wip for rex-status.
local M = {}

local RULE = "─"
local DASHES = "╌"
local POINTER = "❯"

M.DEFAULT_STALE_DAYS = 2
M.DEFAULT_AWAY_MIN_SECONDS = 300
M.MAX_RESET_IN_SECONDS = 365 * 86400

local BUCKET_ORDER = { needs_you = 1, working = 2, quiet = 3 }
local DEFAULT_BRANCHES = { main = true, master = true, develop = true }
local INTERACTIVE_SHELLS = { sh = true, bash = true, zsh = true, fish = true, dash = true }
local HARNESS_ALIASES = {
  claude = "claude-code",
  ["claude-code"] = "claude-code",
  codex = "codex",
  opencode = "opencode",
  agy = "agy",
  antigravity = "agy",
  pi = "pi",
}

local WHAT_WORDS = {
  when = true,
  once = true,
  which = true,
  what = true,
  whether = true,
  how = true,
  where = true,
  who = true,
}

local NEXT_PATTERNS = {
  ";%s*next[:,]%s*",
  "%f[%a]Next is ",
  "%f[%a]Next step is ",
  "%f[%a]Next step: ",
  "%f[%a][Yy]our next step is ",
  "%f[%a][Tt]he next step is yours: ",
  "%f[%a][Tt]he next step is ",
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

--- Parse an RFC3339/ISO-8601 timestamp into epoch seconds, or return nil.
--- Mirrors bin/rex-pigeon-status: offsets are applied (not ignored), impossible
--- dates/times are rejected, and the result must fall in the accepted epoch range.
local MIN_EPOCH_S, MAX_EPOCH_S = 978307200, 4102444800 -- 2001-01-01 .. 2100-01-01

local function days_in_month(y, mo)
  if mo == 2 then
    local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
    return leap and 29 or 28
  end
  return ({ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 })[mo]
end

local iso_epoch_cache = {}
local iso_epoch_cache_count = 0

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

local function format_utc_iso(epoch)
  local ts = math.floor(tonumber(epoch) or 0)
  if ts < MIN_EPOCH_S or ts >= MAX_EPOCH_S then return nil end
  return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
end

--- Parse relative 'Resets in Xd Yh Zm Ws' banner text into bounded positive seconds.
function M.parse_reset_in_seconds(text)
  if type(text) ~= "string" or text == "" then return nil end
  local low = text:lower():gsub("%s+", " ")
  local _, start_after = low:find("%f[%a]resets in ")
  if not start_after then return nil end
  -- Walk ordered duration units (d, h, m, s) directly on `low` so letter suffixes like "hours" are rejected.
  local total = 0
  local matched = false
  local pos = start_after + 1
  local unit_secs = { d = 86400, h = 3600, m = 60, s = 1 }
  local unit_order = { d = 1, h = 2, m = 3, s = 4 }
  local last_order = 0
  while pos <= #low do
    local s_i, e_i, digits, unit = low:find("^%s*(%d+)%s*([dhms])", pos)
    if not s_i then break end
    local next_ch = low:sub(e_i + 1, e_i + 1)
    if next_ch:match("%a") then break end
    local order = unit_order[unit]
    if order <= last_order then break end
    if #digits > 7 then return nil end
    local val = tonumber(digits)
    if not val then return nil end
    total = total + val * unit_secs[unit]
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

local function read_origin_slug_from_git_config(config_path)
  local fh = io.open(config_path, "r")
  if not fh then return nil end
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
  return slug
end

--- Extract an explicit GitHub PR, CI run, or issue URL from text (or PR #N when repo_slug is known).
--- Returns (url, kind, pr_number) or nil.
function M.extract_pr_ci_url(text, repo_slug)
  if type(text) ~= "string" or text == "" then return nil end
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
--- back to { repo, branch, is_worktree }. Optional cache table memoizes repeated cwds.
function M.resolve_worktree(cwd, cache)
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
    local git_dir = nil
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
    elseif read_first_line(dot_git .. "/HEAD") ~= nil then
      git_dir = dot_git
    end

    if git_dir then
      local head = read_first_line(git_dir .. "/HEAD")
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
      origin_slug = read_origin_slug_from_git_config((common_dir or git_dir) .. "/config")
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

local function first_sentence(text)
  local from = 1
  while text do
    local a, b = text:find("[.!?][\"')]*%s+", from)
    if not a then return clean(text), "" end
    local before = text:sub(1, a)
    if not (before:match("e%.g%.$") or before:match("i%.e%.$") or before:match("%f[%a]vs%.$")) then
      return clean(text:sub(1, b)), clean(text:sub(b + 1))
    end
    from = b + 1
  end
end
M.first_sentence = first_sentence

function M.is_yours(step)
  local s = plain(step):lower():gsub("^%s+", "")
  return s ~= ""
    and not (
      s:match("^i ")
      or s:match("^i'")
      or s:match("^wait")
      or s:match("^nothing")
      or s:match("^none")
      or s:match("^the agent")
      or (s:match("^it ") and not s:match("^it needs"))
      or s:match("^claude ")
    )
end

local function wants_word(s)
  if s:match("^if ") or s:match(" if you tell me") or s:match(" will tell me") then
    return false
  end
  for _, verb in ipairs({ "tell me", "let me know", "reply", "say" }) do
    local rest = s:match("%f[%a]" .. verb .. " (.*)")
    local word = rest and rest:match("^%a+")
    if word and word ~= "if" then
      if rest:find("and i'll ", 1, true) or (WHAT_WORDS[word] and verb ~= "reply" and verb ~= "say") then
        return true
      end
    end
  end
  return false
end

local function waits(s)
  local before, word = s:match("^(.-)waiting (%a+) your?%f[%A]")
  if word ~= "on" and word ~= "for" then return false end
  local verb = before:match("([%a']+) $") or ""
  return before == "" or verb == "still" or verb == "is" or verb == "are" or verb:match("'s$") ~= nil
end

function M.asks(sentence)
  local s = plain(sentence):lower():gsub("’", "'"):gsub("^%s+", ""):gsub("^•%s*", ""):gsub("^[%-*+]%s+", "")
  if s == "" then return false end
  if s:match("%?[\"')]*$") then return true end
  return wants_word(s)
    or s:match("^if you agree") ~= nil
    or s:match("^if you're happy with") ~= nil
    or waits(s)
    or s:match("questions? .*%f[%a]still open") ~= nil
    or s:match("questions? .*%f[%a]still stands?") ~= nil
end

function M.is_limit_text(text)
  if type(text) ~= "string" or text == "" then return false end
  local s = text:lower():gsub("’", "'"):gsub("%s+", " ")
  if s:find("disk quota", 1, true) then return false end
  local you_hit_or_reached = (s:find("%f[%a]you've hit your ") or s:find("%f[%a]you have hit your ")
    or s:find("%f[%a]you've reached your ") or s:find("%f[%a]you have reached your ")) ~= nil
  local you_exhausted = (s:find("%f[%a]you've exhausted your ") or s:find("%f[%a]you have exhausted your ")) ~= nil
  return s:find("hit your usage limit", 1, true) ~= nil
    or s:find("hit your limit", 1, true) ~= nil
    or s:find("usage limit reached", 1, true) ~= nil
    or s:find("usage limit exceeded", 1, true) ~= nil
    or s:find("claude usage limit", 1, true) ~= nil
    or s:find("claude ai usage limit", 1, true) ~= nil
    or s:find("rate limit reached", 1, true) ~= nil
    or s:find("rate limit exceeded", 1, true) ~= nil
    or s:find("exceeded your quota", 1, true) ~= nil
    or s:find("exceeded your current quota", 1, true) ~= nil
    or s:find("quota reached", 1, true) ~= nil
    or s:find("quota exhausted", 1, true) ~= nil
    or s:find("quota exceeded", 1, true) ~= nil
    or s:find("please switch to gemini models", 1, true) ~= nil
    or s:find("resource_exhausted", 1, true) ~= nil
    or s:find("out of credits", 1, true) ~= nil
    or s:find("out of extra usage", 1, true) ~= nil
    or (you_hit_or_reached and (s:find("%f[%a]limit%f[%A]") ~= nil or s:find("%f[%a]quota%f[%A]") ~= nil))
    or (you_exhausted and (s:find("%f[%a]quota%f[%A]") ~= nil or s:find("%f[%a]capacity%f[%A]") ~= nil))
    or s:match("you'?ve? %a+ your [%w%-]+ limit") ~= nil
end

function M.split_recap(text)
  local s = clean(text):gsub("%s*%(turn off recaps in /config%)%s*$", "")
  local from, to = s:find("%f[%a]Next[:,]%s*")
  if not from then
    from = s:find("%f[%a]Next I ")
    to = from and (from + 4) or nil
  end
  for _, pat in ipairs(NEXT_PATTERNS) do
    if from then break end
    from, to = s:find(pat)
  end
  if not from then return s, nil end
  local ask = s:sub(to + 1):gsub("^to ", "")
  if ask == "" then return clean(s:sub(1, from - 1)), nil end
  return clean(s:sub(1, from - 1)), ask:sub(1, 1):upper() .. ask:sub(2)
end

local function is_chrome_line(line)
  local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
  if trimmed == "" then return true end
  for _, ch in ipairs({ RULE, DASHES, "═", "━" }) do
    if trimmed:gsub(ch, "") == "" and #trimmed >= 10 * #ch then return true end
  end
  if trimmed == POINTER or trimmed == "›" or trimmed == ">" or trimmed == "$" or trimmed == "%" then return true end
  local low = trimmed:lower()
  if low:find("^esc to interrupt")
    or low:find("^bypass permissions")
    or low:find("^%?%s+for shortcuts")
    or low:find("^shift%+tab to cycle")
  then
    return true
  end
  return false
end

--- Detect whether recent text ends on a question, implicit ask, recap user step, or '! command'.
--- Returns (reason, ask_text) or nil.
function M.detect_ask(text)
  if type(text) ~= "string" or text == "" then return nil end
  local raw = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    raw[#raw + 1] = line:gsub("%s+$", "")
  end
  while #raw > 0 and is_chrome_line(raw[#raw]) do
    raw[#raw] = nil
  end
  if #raw == 0 then return nil end

  local blocks, code = {}, false
  for _, line in ipairs(raw) do
    if line:match("^%s*```") then
      code = not code and { code = {} } or false
      if code then blocks[#blocks + 1] = code end
    elseif code then
      code.code[#code.code + 1] = line:gsub("\t", "  "):gsub("%c", "")
    elseif not line:match("^%s*%-%-%-+%s*$") then
      local l = line:gsub("%[([^%]]*)%]%([^%)]*%)", "%1"):gsub("~~", ""):gsub("^%s*>%s*", "")
      local heading = l:match("^%s*#+%s+(.*)")
      if heading then l = "**" .. plain(heading) .. "**" end
      l = clean((l:gsub("^%s*[-*+]%s+", "• ")))
      if l ~= "" or (#blocks > 0 and blocks[#blocks] ~= "") then
        blocks[#blocks + 1] = l
      end
    end
  end
  while #blocks > 0 and blocks[#blocks] == "" do
    blocks[#blocks] = nil
  end
  if #blocks == 0 then return nil end

  local start_idx = math.max(1, #blocks - 3)
  local question, at, marked = nil, nil, false
  for i = start_idx, #blocks do
    local item = blocks[i]
    if type(item) == "string" and item ~= "" then
      local no_bullet = item:gsub("^•%s*", "")
      if not no_bullet:match("^!%s+%S") then
        local rest = item
        while rest and rest ~= "" do
          local sentence
          sentence, rest = first_sentence(rest)
          local is_q = plain(sentence):match("%?[\"')]*$") ~= nil
          if is_q or (not marked and M.asks(sentence)) then
            question, at, marked = sentence, i, is_q
          end
        end
      end
    end
  end

  if question then
    local plain_q = plain(question)
    local is_lead = (not marked) and (plain_q:match(":$") ~= nil or plain_q:lower():match("%f[%a]you$") ~= nil)
    if is_lead then
      local after = blocks[at + 1] == "" and blocks[at + 2] or blocks[at + 1]
      if type(after) == "string" and after ~= "" then
        question = question .. " " .. after:gsub("^•%s*", "")
      end
    end
    question = clean((question:gsub("^•%s*", ""):gsub("^%d+%.%s+", "")))
    local _, stars = question:gsub("%*%*", "")
    if stars % 2 == 1 then question = question:gsub("%*%*", "") end
    return marked and "question" or "ask", question
  end

  for i = #blocks, start_idx, -1 do
    if type(blocks[i]) == "string" and blocks[i] ~= "" then
      local _, step = M.split_recap(blocks[i])
      if step and M.is_yours(step) then
        return "ask", step
      end
    end
  end

  for i = start_idx, #blocks do
    local item = blocks[i]
    if type(item) == "table" and item.code then
      local cmd = (item.code[1] or ""):match("^%s*(!%s+%S.*)")
      if cmd then return "bang_command", "Run `" .. clean(cmd) .. "`" end
    elseif type(item) == "string" then
      local no_bullet = item:gsub("^•%s*", "")
      local cmd = no_bullet:match("^(!%s+%S.*)")
      if cmd then return "bang_command", "Run `" .. clean(cmd) .. "`" end
    end
  end

  return nil
end

local function only(line, ch)
  return line ~= "" and line:gsub(ch, "") == ""
end

local function is_cut(line)
  return line:find("%d+ more line") ~= nil
    or line:find("… ", 1, true) ~= nil
    or line:find("to expand", 1, true) ~= nil
    or line:find("…$") ~= nil
end

local function footer_fits(line, kind)
  local low = line:lower()
  if not low:find("esc to cancel", 1, true) then return false end
  if kind == "permission" then
    return low:find("to amend", 1, true) ~= nil or low:find("enter to confirm", 1, true) ~= nil
  end
  return kind == "question"
    and low:find("enter to select", 1, true) ~= nil
    and low:find("to switch", 1, true) == nil
    and low:find("to toggle", 1, true) == nil
end

local function read_option(line)
  local space, n, label = line:match("^( *)(%d+)%. +(.+)$")
  if n then return #space, tonumber(n), label, false end
  space, n, label = line:match("^( *)" .. POINTER .. " (%d+)%. +(.+)$")
  if n then return #space + 2, tonumber(n), label, true end
end

--- Strictly parse Claude Code's numbered permission/question prompt from terminal text.
function M.read_choice_prompt(screen, kind)
  if kind ~= "permission" and kind ~= "question" then return nil end
  local lines = {}
  for line in (tostring(screen or "") .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = (line:gsub("%s+$", ""))
  end
  while #lines > 0 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  local last, first = #lines, nil
  if last == 0 or not footer_fits(lines[last], kind) then return nil end
  for i = last, 1, -1 do
    if #lines[i] >= 20 * #RULE and only(lines[i], RULE) then
      first = i
      break
    end
  end
  if not first then return nil end
  for i = first, last do
    if lines[i]:find("%c") or is_cut(lines[i]) then return nil end
  end

  local options, column, pointed, below, at = {}, nil, 0, {}, last - 1
  while at > first do
    local line = lines[at]
    local col, n, label, on = read_option(line)
    if n and (not column or col == column) then
      column = col
      if (#options > 0 and n ~= options[1].n - 1) or n > 9 or n < 1 then return nil end
      for _, more in ipairs(below) do
        if #more:match("^ *") < column + 3 then return nil end
      end
      if label:find("^%[.?.?.?%]") then return nil end
      local option = { n = n, label = label, more = {}, selected = on }
      for i, more in ipairs(below) do
        option.more[i] = more:match("^ *(.*)")
      end
      local words = label:lower()
      option.own = kind == "question"
        and (words:find("^type something") or words:find("^other") or words:find("^chat about")) ~= nil
      table.insert(options, 1, option)
      below, pointed = {}, pointed + (on and 1 or 0)
      if n == 1 then break end
    elseif line ~= "" then
      table.insert(below, 1, line)
    end
    at = at - 1
  end
  if #options < 2 or options[1].n ~= 1 or pointed ~= 1 then return nil end

  at = at - 1
  while at > first and lines[at] == "" do
    at = at - 1
  end
  local q_lines = {}
  while at > first and lines[at] ~= "" and not only(lines[at], DASHES) do
    table.insert(q_lines, 1, lines[at]:match("^ *(.*)"))
    at = at - 1
  end
  local asked = table.concat(q_lines, " ")
  if asked == "" or (kind == "permission" and not asked:find("%?$")) then return nil end

  local what, said = {}, 0
  for i = first + 1, at do
    local line = lines[i]
    if only(line, DASHES) then line = "" end
    if line ~= "" then said = said + 1 end
    if line ~= "" or (#what > 0 and what[#what] ~= "") then
      what[#what + 1] = (line:gsub("^ ", ""))
    end
  end
  while #what > 0 and what[#what] == "" do
    what[#what] = nil
  end
  if said < (kind == "permission" and 2 or 1) then return nil end
  if kind == "question" and (what[1]:find("Submit", 1, true) or what[1]:find("←", 1, true)) then
    return nil
  end
  what[1] = what[1]:gsub("%s%s%s+ctrl%+.*$", "")
  return {
    kind = kind,
    text = table.concat(lines, "\n", first, last),
    what = what,
    question = asked,
    options = options,
  }
end

function M.same_prompt(a, b)
  return a ~= nil and b ~= nil and a.kind == b.kind and a.at == b.at and a.text == b.text
end

function M.classify_pane(pane, now, stale_seconds)
  stale_seconds = stale_seconds or (M.DEFAULT_STALE_DAYS * 86400)
  if pane.other then return "quiet", "other" end
  local has_bg = type(pane.background_tasks) == "table" and #pane.background_tasks > 0
  if pane.state == "working" then
    return "working", has_bg and "background" or "working"
  end
  if pane.state == "limit_hit" then return "needs_you", "limit_hit" end
  if pane.state == "blocked" or pane.state == "error" then
    return "needs_you", (pane.kind and pane.kind ~= "" and pane.kind or pane.state)
  end
  local updated = pane.updated_epoch or 0
  local is_stale = updated > 0 and now >= updated and (now - updated) > stale_seconds
  if is_stale then
    return has_bg and "working" or "quiet", has_bg and "background" or "stale"
  end
  if pane.choice then return "needs_you", pane.choice.kind or "permission" end
  if pane.ask_reason then return "needs_you", pane.ask_reason end
  if has_bg then return "working", "background" end
  return "quiet", pane.state or "idle"
end

function M.sort_panes(panes)
  table.sort(panes, function(a, b)
    local ga, gb = BUCKET_ORDER[a.bucket] or 9, BUCKET_ORDER[b.bucket] or 9
    if ga ~= gb then return ga < gb end
    local oa, ob = a.other and 1 or 0, b.other and 1 or 0
    if oa ~= ob then return oa < ob end
    local ua, ub = a.updated_epoch or 0, b.updated_epoch or 0
    if ua ~= ub then return ua > ub end
    if a.session_id ~= b.session_id then return tostring(a.session_id) < tostring(b.session_id) end
    return tostring(a.block_id) < tostring(b.block_id)
  end)
  return panes
end

--- Compute delta + away-note summary between a previous view and current panes.
function M.compute_away_delta(prev_panes, cur_panes, prev_ts, now, away_min_seconds)
  away_min_seconds = away_min_seconds ~= nil and away_min_seconds or M.DEFAULT_AWAY_MIN_SECONDS
  if type(prev_ts) ~= "number" or prev_ts > now then
    return nil, nil
  end
  local elapsed = now - prev_ts
  prev_panes = type(prev_panes) == "table" and prev_panes or {}

  local finished, needs_you, cur_keys = {}, {}, {}
  for _, pane in ipairs(cur_panes) do
    local key = tostring(pane.session_id) .. "|" .. tostring(pane.block_id)
    cur_keys[key] = true
    local prev = prev_panes[key]
    local prev_bucket = prev and prev.bucket or nil
    local prev_reason = prev and prev.reason or nil
    local prev_updated = prev and prev.updated_epoch or 0
    local cur_updated = pane.updated_epoch or 0
    local summary = {
      session_id = pane.session_id,
      block_id = pane.block_id,
      harness = pane.harness,
      repo = pane.repo,
      branch = pane.branch,
      reason = pane.reason,
    }
    if pane.bucket == "needs_you" then
      local entered = prev_bucket ~= "needs_you"
      local refreshed = cur_updated > prev_ts and cur_updated > prev_updated
      local reason_changed = prev ~= nil and prev_reason ~= pane.reason
      if entered or refreshed or reason_changed then
        needs_you[#needs_you + 1] = summary
      end
    elseif pane.bucket == "quiet" and not pane.other then
      local from_work = prev_bucket == "working"
      local done_away = cur_updated > prev_ts and (prev_bucket ~= "quiet" or cur_updated > prev_updated)
      if from_work or done_away then
        finished[#finished + 1] = summary
      end
    end
  end

  local gone_keys = {}
  for key, prev in pairs(prev_panes) do
    if not cur_keys[key] and type(prev) == "table" and prev.bucket == "working" and not prev.other then
      gone_keys[#gone_keys + 1] = key
    end
  end
  table.sort(gone_keys)
  for _, key in ipairs(gone_keys) do
    local prev = prev_panes[key]
    finished[#finished + 1] = {
      session_id = prev.session_id,
      block_id = prev.block_id,
      harness = prev.harness or "unknown",
      repo = nil,
      branch = nil,
      reason = "exited",
    }
  end

  local delta = {
    elapsed_s = math.floor(elapsed),
    finished_count = #finished,
    needs_you_count = #needs_you,
    finished = finished,
    needs_you = needs_you,
  }

  local away_note = nil
  if elapsed >= away_min_seconds and (#finished > 0 or #needs_you > 0) then
    local parts = {}
    if #finished > 0 then
      parts[#parts + 1] = #finished .. " finished"
    end
    if #needs_you > 0 then
      parts[#parts + 1] = #needs_you .. (#needs_you == 1 and " needs you" or " need you")
    end
    away_note = {
      text = table.concat(parts, ", "),
      away_for = M.format_age(elapsed),
      elapsed_s = math.floor(elapsed),
      finished_count = #finished,
      needs_you_count = #needs_you,
    }
  end
  return delta, away_note
end

function M.snapshot_panes_index(panes)
  local idx = {}
  for _, pane in ipairs(panes) do
    local key = tostring(pane.session_id) .. "|" .. tostring(pane.block_id)
    idx[key] = {
      session_id = pane.session_id,
      block_id = pane.block_id,
      bucket = pane.bucket,
      reason = pane.reason,
      harness = pane.harness,
      other = pane.other or false,
      updated_epoch = pane.updated_epoch or 0,
    }
  end
  return idx
end

local function is_method_not_found(err)
  local s = tostring(err or ""):lower()
  return s:find("method_not_found", 1, true) ~= nil or s:find("method not found", 1, true) ~= nil
end

local function terminal_call(rex_api, session_id, block_id, method, args, attached_sessions)
  if type(attached_sessions) == "table" then
    if not attached_sessions[session_id] then
      rex_api.call("session.attach", { session_id = session_id })
      attached_sessions[session_id] = true
    end
    local res, err = rex_api.call("com.superlogical.terminal." .. method, {
      session_id = session_id,
      block_id = block_id,
      args = args or {},
    })
    if res == nil then
      rex_api.call("session.attach", { session_id = session_id })
      res, err = rex_api.call("com.superlogical.terminal." .. method, {
        session_id = session_id,
        block_id = block_id,
        args = args or {},
      })
    end
    return res, err
  end
  rex_api.call("session.attach", { session_id = session_id })
  return rex_api.call("com.superlogical.terminal." .. method, {
    session_id = session_id,
    block_id = block_id,
    args = args or {},
  })
end

local function extract_root_and_bg(records)
  local root, bg = nil, {}
  for _, rec in ipairs(type(records) == "table" and records or {}) do
    if type(rec) == "table" then
      if type(rec.id) == "string" and rec.id ~= "" then
        if rec.state == "working" then
          bg[#bg + 1] = clean(rec.title or rec.msg or rec.id)
        end
      else
        root = rec
      end
    end
  end
  return root, bg
end

local function extract_process_info(proc_doc, root_pid)
  if type(proc_doc) ~= "table" then
    return nil, nil, nil, false
  end
  local nodes = {}
  if type(proc_doc.foreground) == "table" then nodes[#nodes + 1] = proc_doc.foreground end
  if type(proc_doc.ancestors) == "table" then
    for _, a in ipairs(proc_doc.ancestors) do
      if type(a) == "table" then nodes[#nodes + 1] = a end
    end
  end
  if type(proc_doc.child) == "table" then nodes[#nodes + 1] = proc_doc.child end

  local harness, cwd = nil, nil
  for _, node in ipairs(nodes) do
    if not harness then
      for _, field in ipairs({ "script", "argv0", "invoked_path", "name", "path" }) do
        local h = M.normalize_harness(node[field])
        if h then
          harness = h
          break
        end
      end
    end
    if root_pid and node.pid == root_pid and type(node.cwd) == "string" and node.cwd ~= "" then
      cwd = node.cwd
    end
  end
  if not cwd then
    for _, node in ipairs(nodes) do
      if type(node.cwd) == "string" and node.cwd ~= "" then
        cwd = node.cwd
        break
      end
    end
  end
  local fg = type(proc_doc.foreground) == "table" and proc_doc.foreground or {}
  local fg_name = (tostring(fg.name or ""):match("([^/]+)$") or ""):lower():gsub("^%-", "")
  local is_bare_shell = harness == nil and INTERACTIVE_SHELLS[fg_name] == true
  local pid = root_pid or (type(fg.pid) == "number" and fg.pid or nil)
  return harness, cwd, pid, is_bare_shell
end

local function tail_utf8_slice(content, max_bytes)
  local tail = content
  if #tail > max_bytes then
    tail = tail:sub(-max_bytes)
    local nl = tail:find("\n", 1, true)
    if nl and nl < 512 then
      tail = tail:sub(nl + 1)
    else
      local idx = 1
      while idx <= #tail do
        local b = tail:byte(idx)
        if b < 128 or b >= 192 then break end
        idx = idx + 1
      end
      if idx > 1 then tail = tail:sub(idx) end
    end
  end
  return tail
end

local function inspect_triage_pane(rex_api, sess, blk, sid, include_all, now, stale_seconds, wt_cache, attached_sessions, tail_cache)
  local bid = blk.block_id
  local status = terminal_call(rex_api, sid, bid, "program_status", {}, attached_sessions)
  local proc = terminal_call(rex_api, sid, bid, "process", {}, attached_sessions)
  local root, bg = extract_root_and_bg(type(status) == "table" and status.records or {})
  local root_pid = (root and type(root.owner) == "table" and type(root.owner.pid) == "number")
    and root.owner.pid or nil
  local proc_harness, cwd, pid, is_bare_shell = extract_process_info(proc, root_pid)
  local ps_harness = root and (M.normalize_harness(root.effective_app) or M.normalize_harness(root.app)) or nil
  local harness = ps_harness or proc_harness
  local osc_state = root and root.state or nil
  local exited_shell = proc_harness == nil
    and (is_bare_shell or (type(proc) == "table" and proc.last_exit ~= nil and osc_state ~= "working"))

  if not ((harness and not exited_shell) or include_all) then
    return nil
  end

  local other = harness == nil or exited_shell
  local osc_kind = root and root.kind or nil
  local updated_at = root and root.updated_at or nil
  local updated_epoch = M.parse_iso_epoch(updated_at, rex_api) or 0
  local osc_msg = root and clean(root.msg or root.title) or ""
  local pane_state = osc_state or (proc_harness and "working" or "idle")
  local cache_key = tostring(sid) .. "|" .. tostring(bid)

  local wt = M.resolve_worktree(cwd or "", wt_cache)
  local choice, ask_reason, ask_text = nil, nil, nil
  local reset_epoch, reset_at = nil, nil
  local pane_url, url_kind, pr_number = M.extract_pr_ci_url(osc_msg, wt.repo_slug)
  if not pane_url and #bg > 0 then
    pane_url, url_kind, pr_number = M.extract_pr_ci_url(table.concat(bg, " "), wt.repo_slug)
  end

  if pane_state ~= "working" and not other then
    local cached = type(tail_cache) == "table" and tail_cache[cache_key] or nil
    if cached
      and osc_state ~= "blocked"
      and cached.osc_state == osc_state
      and cached.osc_kind == osc_kind
      and cached.osc_msg == osc_msg
      and cached.updated_at == updated_at
      and cached.pid == pid
      and (now - (cached.checked_at or 0)) < 60
    then
      if cached.limit_hit then
        pane_state = "limit_hit"
        reset_epoch = cached.reset_epoch
        reset_at = cached.reset_at
      end
      ask_reason = cached.ask_reason
      ask_text = cached.ask_text
      if not pane_url and cached.url then
        pane_url, url_kind, pr_number = cached.url, cached.url_kind, cached.pr_number
      end
    elseif osc_msg ~= "" and M.is_limit_text(osc_msg) then
      pane_state = "limit_hit"
      local rs = M.parse_reset_in_seconds(osc_msg)
      if rs then
        reset_epoch = math.floor(now + rs)
        reset_at = format_utc_iso(reset_epoch)
      end
    else
      local trim_content = nil
      if osc_state == "blocked" and harness == "claude-code" and (osc_kind == "permission" or osc_kind == "question") then
        local fmt = terminal_call(rex_api, sid, bid, "format", { trim = true }, attached_sessions)
        if type(fmt) == "table" and type(fmt.content) == "string" and fmt.id == nil then
          trim_content = fmt.content
          choice = M.read_choice_prompt(trim_content, osc_kind)
          if choice then choice.at = updated_at end
          if not pane_url then
            pane_url, url_kind, pr_number = M.extract_pr_ci_url(tail_utf8_slice(trim_content, 4096), wt.repo_slug)
          end
        end
      end
      if not choice then
        local check_ask = osc_state ~= "blocked" and osc_state ~= "error"
        if check_ask and osc_msg ~= "" then
          ask_reason, ask_text = M.detect_ask(osc_msg)
        end
        if not ask_reason then
          local raw_content = trim_content
          if raw_content == nil then
            local fmt = terminal_call(rex_api, sid, bid, "format", { trim = true, unwrap = true }, attached_sessions)
            if type(fmt) == "table" and type(fmt.content) == "string" then
              raw_content = fmt.content
            end
          end
          if raw_content ~= nil then
            local tail = tail_utf8_slice(raw_content, 4096)
            if not pane_url then
              pane_url, url_kind, pr_number = M.extract_pr_ci_url(tail, wt.repo_slug)
            end
            if (osc_state ~= nil or proc_harness ~= nil) and M.is_limit_text(tail) then
              pane_state = "limit_hit"
              local rs = M.parse_reset_in_seconds(tail)
              if rs then
                reset_epoch = math.floor(now + rs)
                reset_at = format_utc_iso(reset_epoch)
              end
            elseif check_ask then
              ask_reason, ask_text = M.detect_ask(tail)
            end
          end
        end
        if type(tail_cache) == "table" and osc_state ~= "blocked" then
          tail_cache[cache_key] = {
            osc_state = osc_state,
            osc_kind = osc_kind,
            osc_msg = osc_msg,
            updated_at = updated_at,
            pid = pid,
            limit_hit = (pane_state == "limit_hit"),
            reset_epoch = reset_epoch,
            reset_at = reset_at,
            ask_reason = ask_reason,
            ask_text = ask_text,
            url = pane_url,
            url_kind = url_kind,
            pr_number = pr_number,
            checked_at = now,
          }
        end
      end
    end
  end

  if not pane_url and wt.repo_url then
    pane_url, url_kind = wt.repo_url, "repo"
  end

  local pane = {
    session_id = sid,
    session_label = clean(sess.label),
    block_id = bid,
    block_label = clean(blk.label),
    harness = harness or "unknown",
    other = other,
    pid = pid,
    state = pane_state,
    kind = osc_kind,
    ask_reason = ask_reason,
    ask = nil,
    choice = choice,
    background_tasks = bg,
    repo = wt.repo,
    repo_slug = wt.repo_slug,
    branch = wt.branch,
    is_worktree = wt.is_worktree,
    url = pane_url,
    url_kind = url_kind,
    pr_number = pr_number,
    reset_epoch = reset_epoch,
    reset_at = reset_at,
    updated_at = updated_at,
    updated_epoch = updated_epoch,
  }
  pane.bucket, pane.reason = M.classify_pane(pane, now, stale_seconds)
  pane.ask = (choice and choice.question)
    or ask_text
    or (pane.bucket == "needs_you" and osc_msg ~= "" and osc_msg or nil)
  pane.can_choose = choice ~= nil and osc_state == "blocked"
  pane.can_reply = (not other) and pane_state ~= "exited" and osc_state ~= "blocked" and harness ~= "opencode"
  return pane
end

--- Gather and classify live Rex panes into attention-sorted 3-bucket triage output.
function M.gather_triage(rex_api, opts, state)
  opts = type(opts) == "table" and opts or {}
  state = type(state) == "table" and state or {}
  local include_all = opts.all_sessions == true
  local stale_seconds = math.max(0, tonumber(opts.stale_days) or M.DEFAULT_STALE_DAYS) * 86400
  local away_min_seconds = opts.away_min_seconds ~= nil and math.max(0, tonumber(opts.away_min_seconds) or M.DEFAULT_AWAY_MIN_SECONDS) or M.DEFAULT_AWAY_MIN_SECONDS
  local now = opts.now or now_epoch(rex_api)

  local ls = rex_api.call("session.list", {})
  if type(ls) ~= "table" or type(ls.sessions) ~= "table" then
    return nil, "unable to list Rex sessions"
  end

  if type(state.attached_sessions) ~= "table" then
    state.attached_sessions = {}
  end
  if type(state.wt_cache) ~= "table" or (now - (state.wt_cache_at or 0)) >= 30 then
    state.wt_cache = {}
    state.wt_cache_at = now
  end
  if type(state.tail_cache) ~= "table" then
    state.tail_cache = {}
  end
  local active_sids = {}
  local wt_cache = state.wt_cache
  local tail_cache = opts.use_tail_cache == false and nil or state.tail_cache
  local panes = {}
  for _, sess in ipairs(ls.sessions) do
    local sid = type(sess) == "table" and sess.session_id or nil
    if type(sid) == "string" and sid ~= "" then
      active_sids[sid] = true
      if not state.attached_sessions[sid] then
        rex_api.call("session.attach", { session_id = sid })
        state.attached_sessions[sid] = true
      end
      local listed = rex_api.call("session.list_blocks", { session_id = sid })
      if type(listed) ~= "table" then
        rex_api.call("session.attach", { session_id = sid })
        listed = rex_api.call("session.list_blocks", { session_id = sid })
      end
      for _, blk in ipairs(type(listed) == "table" and listed.blocks or {}) do
        if type(blk) == "table" and type(blk.block_id) == "string"
          and (blk.creator_name == nil or blk.creator_name == "com.superlogical.terminal")
        then
          local pane = inspect_triage_pane(
            rex_api, sess, blk, sid, include_all, now, stale_seconds, wt_cache, state.attached_sessions, tail_cache
          )
          if pane then
            panes[#panes + 1] = pane
          end
        end
      end
    end
  end
  for sid in pairs(state.attached_sessions) do
    if not active_sids[sid] then
      state.attached_sessions[sid] = nil
    end
  end

  M.sort_panes(panes)
  local counts = {
    needs_you = 0,
    working = 0,
    quiet = 0,
    total = #panes,
    limit_hit = 0,
    blocked = 0,
    error = 0,
    soonest_reset_epoch = nil,
  }
  for _, p in ipairs(panes) do
    counts[p.bucket] = (counts[p.bucket] or 0) + 1
    if p.state == "limit_hit" then
      counts.limit_hit = counts.limit_hit + 1
      if type(p.reset_epoch) == "number" and p.reset_epoch > now then
        if not counts.soonest_reset_epoch or p.reset_epoch < counts.soonest_reset_epoch then
          counts.soonest_reset_epoch = p.reset_epoch
        end
      end
    elseif p.state == "blocked" then
      counts.blocked = counts.blocked + 1
    elseif p.state == "error" then
      counts.error = counts.error + 1
    end
  end

  local delta, away_note = M.compute_away_delta(state.panes, panes, state.last_viewed_at, now, away_min_seconds)
  if opts.update_state ~= false then
    state.last_viewed_at = now
    state.panes = M.snapshot_panes_index(panes)
  end

  return {
    observed_at = now,
    counts = counts,
    away_note = away_note,
    delta = delta,
    panes = panes,
  }
end

--- TOCTOU-safe reply dispatch: re-reads target pane right before pasting + Enter.
function M.dispatch_reply(rex_api, data)
  if type(data) ~= "table" or type(data.session_id) ~= "string" or data.session_id == ""
    or type(data.block_id) ~= "string" or data.block_id == ""
    or type(data.text) ~= "string"
  then
    return { ok = false, result = "failed", reason = "missing session_id, block_id, or text" }
  end
  local sid, bid = data.session_id, data.block_id
  local status = terminal_call(rex_api, sid, bid, "program_status", {})
  local root = extract_root_and_bg(type(status) == "table" and status.records or {})

  if root then
    local live_pid = (type(root.owner) == "table" and type(root.owner.pid) == "number")
      and root.owner.pid or nil
    if data.expected_pid ~= nil and live_pid ~= data.expected_pid then
      return { ok = false, result = "gone", reason = "owner pid changed" }
    end
    if root.state == "blocked" then
      return { ok = false, result = "blocked", reason = "pane is waiting for a choice" }
    end
    if data.expected_state ~= nil and root.state ~= data.expected_state then
      return { ok = false, result = "changed", reason = "state changed to " .. tostring(root.state) }
    end
    if data.expected_updated_at ~= nil and root.updated_at ~= data.expected_updated_at then
      return { ok = false, result = "changed", reason = "updated_at changed" }
    end
  else
    local proc = terminal_call(rex_api, sid, bid, "process", {})
    local harness, _, live_pid, is_bare_shell = extract_process_info(proc, nil)
    if not harness or is_bare_shell or (type(proc) == "table" and proc.last_exit ~= nil) then
      return { ok = false, result = "gone", reason = "agent is no longer running" }
    end
    if data.expected_pid ~= nil and live_pid ~= data.expected_pid then
      return { ok = false, result = "gone", reason = "owner pid changed" }
    end
    if data.expected_state ~= nil or data.expected_updated_at ~= nil then
      return { ok = false, result = "gone", reason = "root program_status record missing" }
    end
  end

  local pasted, err = rex_api.call("com.superlogical.terminal.input", {
    session_id = sid,
    block_id = bid,
    args = { parts = { { paste = data.text }, { key = "enter" } } },
  })
  if pasted then
    return { ok = true, result = "sent" }
  end
  if not is_method_not_found(err) then
    return { ok = false, result = "failed", reason = clean(err) }
  end

  -- Rex 1.0 fallback over RPC: bracketed paste event, then Enter only if paste succeeded.
  local ok1, err1 = rex_api.call("block.event", {
    session_id = sid,
    block_id = bid,
    event = { type = "paste", payload = { text = data.text } },
  })
  if not ok1 then
    return { ok = false, result = "failed", reason = clean(err1) }
  end
  local ok2, err2 = rex_api.call("com.superlogical.terminal.write", {
    session_id = sid,
    block_id = bid,
    args = { data = "\r" },
  })
  if ok2 then
    return { ok = true, result = "sent" }
  end
  return { ok = false, result = "failed", reason = clean(err2) }
end

--- TOCTOU-safe numbered choice dispatch: re-reads program_status + live screen right before key.
function M.dispatch_choice(rex_api, data)
  if type(data) ~= "table" or type(data.session_id) ~= "string" or data.session_id == ""
    or type(data.block_id) ~= "string" or data.block_id == ""
    or type(data.choice) ~= "number" or type(data.expected_prompt) ~= "string"
  then
    return { ok = false, result = "failed", reason = "missing session_id, block_id, choice, or expected_prompt" }
  end
  local n = math.floor(data.choice)
  if n ~= data.choice or not (n >= 1 and n <= 9) then
    return { ok = false, result = "changed", reason = "choice out of range 1..9" }
  end

  local sid, bid = data.session_id, data.block_id
  local status = terminal_call(rex_api, sid, bid, "program_status", {})
  local root = extract_root_and_bg(type(status) == "table" and status.records or {})
  if not root then
    return { ok = false, result = "gone", reason = "no root program_status record" }
  end
  local live_pid = type(root.owner) == "table" and root.owner.pid or nil
  if data.expected_pid ~= nil and live_pid ~= data.expected_pid then
    return { ok = false, result = "gone", reason = "owner pid changed" }
  end
  local harness = M.normalize_harness(root.effective_app) or M.normalize_harness(root.app)
  if data.only_claude_code ~= false and harness ~= "claude-code" then
    return { ok = false, result = "changed", reason = "unsupported choice harness: " .. tostring(harness or "unknown") }
  end
  if root.state ~= "blocked" then
    return { ok = false, result = "changed", reason = "state is now " .. tostring(root.state) }
  end
  if root.kind ~= "permission" and root.kind ~= "question" then
    return { ok = false, result = "changed", reason = "unsupported prompt kind: " .. tostring(root.kind) }
  end
  if data.expected_kind ~= nil and root.kind ~= data.expected_kind then
    return { ok = false, result = "changed", reason = "prompt kind changed to " .. tostring(root.kind) }
  end
  if data.expected_updated_at ~= nil and root.updated_at ~= data.expected_updated_at then
    return { ok = false, result = "changed", reason = "prompt updated_at changed" }
  end

  local fmt = terminal_call(rex_api, sid, bid, "format", { trim = true })
  if type(fmt) ~= "table" or type(fmt.content) ~= "string" or fmt.id ~= nil then
    return { ok = false, result = "changed", reason = "unable to read full terminal screen" }
  end
  local live = M.read_choice_prompt(fmt.content, root.kind)
  if not live then
    return { ok = false, result = "changed", reason = "prompt no longer visible or parseable" }
  end
  live.at = root.updated_at

  local expected = {
    kind = data.expected_kind or root.kind,
    at = data.expected_updated_at ~= nil and data.expected_updated_at or root.updated_at,
    text = data.expected_prompt,
  }
  if not M.same_prompt(live, expected) then
    return { ok = false, result = "changed", reason = "prompt changed before dispatch" }
  end

  local option = live.options[n]
  if not option or option.own then
    return { ok = false, result = "changed", reason = "choice unavailable or requires free text" }
  end

  local key = tostring(n)
  local sent, err = rex_api.call("com.superlogical.terminal.input", {
    session_id = sid,
    block_id = bid,
    args = { parts = { { key = key } } },
  })
  if sent then
    return { ok = true, result = "sent", choice = n, label = option.label }
  end
  if not is_method_not_found(err) then
    return { ok = false, result = "failed", reason = clean(err) }
  end

  local ok2, err2 = rex_api.call("com.superlogical.terminal.write", {
    session_id = sid,
    block_id = bid,
    args = { data = key },
  })
  if ok2 then
    return { ok = true, result = "sent", choice = n, label = option.label }
  end
  return { ok = false, result = "failed", reason = clean(err2) }
end

--- Focus a target block (or session fallback) in Rex.
function M.focus_pane(rex_api, data)
  if type(rex_api) ~= "table" or type(rex_api.call) ~= "function" then
    return { ok = false, result = "failed", reason = "rex.call unavailable" }
  end
  if type(data) ~= "table" or type(data.session_id) ~= "string" or data.session_id == "" then
    return { ok = false, result = "failed", reason = "missing session_id" }
  end
  local sid = data.session_id
  local bid = type(data.block_id) == "string" and data.block_id or ""

  if bid ~= "" then
    local ok_b, err_b = rex_api.call("block.focus", { session_id = sid, block_id = bid })
    if ok_b then
      return { ok = true, result = "focused" }
    end
    if not is_method_not_found(err_b) then
      return { ok = false, result = "failed", reason = clean(err_b) }
    end
  end

  local ok_s, err_s = rex_api.call("session.focus", { session_id = sid })
  if ok_s then
    return { ok = true, result = "focused" }
  end
  return { ok = false, result = "failed", reason = clean(err_s) }
end

--- Fetch the last N non-empty lines of a terminal block for live tail preview.
function M.fetch_pane_tail(rex_api, session_id, block_id, max_lines, attached_sessions)
  if type(rex_api) ~= "table" or type(rex_api.call) ~= "function" then
    return nil, "rex.call unavailable"
  end
  if type(session_id) ~= "string" or session_id == "" or type(block_id) ~= "string" or block_id == "" then
    return nil, "missing target"
  end
  local limit = math.max(1, math.min(40, tonumber(max_lines) or 10))
  local fmt, err = terminal_call(
    rex_api,
    session_id,
    block_id,
    "format",
    { trim = true, unwrap = true },
    attached_sessions
  )
  if type(fmt) ~= "table" or type(fmt.content) ~= "string" then
    return nil, clean(err or "unable to read terminal")
  end
  local tail = tail_utf8_slice(fmt.content, 8192)
  local all_lines = {}
  for line in (tail .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local cleaned = plain(line):gsub("%s+$", "")
    if cleaned ~= "" then
      all_lines[#all_lines + 1] = cleaned
    end
  end
  local out = {}
  local start_idx = math.max(1, #all_lines - limit + 1)
  for i = start_idx, #all_lines do
    out[#out + 1] = all_lines[i]
  end
  return out
end

--- Safely open a validated https:// PR, CI, issue, or repository URL via Rex runtime RPCs.
function M.open_url(rex_api, data)
  local url = type(data) == "table" and data.url or (type(data) == "string" and data or nil)
  if not is_safe_https_url(url) then
    return { ok = false, result = "invalid", reason = "URL must be a safe https:// link" }
  end
  if type(rex_api) ~= "table" then
    return { ok = false, result = "unsupported", reason = "rex API unavailable", url = url }
  end
  if type(rex_api.open_url) == "function" then
    local ok, res, err = pcall(rex_api.open_url, url)
    if ok and res ~= false then
      return { ok = true, result = "opened", url = url }
    end
    return { ok = false, result = "failed", reason = clean(err or res or "open_url failed"), url = url }
  end
  if type(rex_api.call) == "function" then
    for _, method in ipairs({ "ui.open_url", "system.open_url" }) do
      local ok_r, err_r = rex_api.call(method, { url = url })
      if ok_r then
        return { ok = true, result = "opened", url = url }
      end
      if not is_method_not_found(err_r) then
        return { ok = false, result = "failed", reason = clean(err_r or "open_url failed"), url = url }
      end
    end
  end
  return { ok = false, result = "unsupported", reason = "open_url unavailable", url = url }
end

return M
