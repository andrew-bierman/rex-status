-- Pure Lua 5.1 ask/limit/choice-prompt detection, pane classification, sorting,
-- and away-delta calculation extracted from rex_status.triage.
local wt = require("rex_status.triage_worktree")

local M = {}

local clean = wt.clean
local plain = wt.plain

local RULE = "─"
local DASHES = "╌"
local POINTER = "❯"

local BUCKET_ORDER = { needs_you = 1, working = 2, quiet = 3 }
local CHROME_RULES = { RULE, DASHES, "═", "━" }
local ASK_VERBS = { "tell me", "let me know", "reply", "say" }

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

local LIMIT_PHRASES = {
  "hit your usage limit",
  "hit your limit",
  "usage limit reached",
  "usage limit exceeded",
  "claude usage limit",
  "claude ai usage limit",
  "rate limit reached",
  "rate limit exceeded",
  "exceeded your quota",
  "exceeded your current quota",
  "quota reached",
  "quota exhausted",
  "quota exceeded",
  "please switch to gemini models",
  "resource_exhausted",
  "out of credits",
  "out of extra usage",
}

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
  for i = 1, #ASK_VERBS do
    local verb = ASK_VERBS[i]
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

local function trim_right_end(text, stop, floor)
  local i = stop
  while i > floor do
    local b = text:byte(i)
    if b ~= 32 and (b < 9 or b > 13) then break end
    i = i - 1
  end
  return i
end

function M.is_limit_text(text)
  if type(text) ~= "string" or text == "" then return false end
  local low = text:lower()
  if not (low:find("limit", 1, true)
    or low:find("quota", 1, true)
    or low:find("usage", 1, true)
    or low:find("credits", 1, true)
    or low:find("capacity", 1, true)
    or low:find("gemini", 1, true)
    or low:find("resource_exhausted", 1, true))
  then
    return false
  end
  local s = low:gsub("’", "'"):gsub("%s+", " ")
  if s:find("disk quota", 1, true) then return false end
  for i = 1, #LIMIT_PHRASES do
    if s:find(LIMIT_PHRASES[i], 1, true) ~= nil then
      return true
    end
  end
  local you_hit_or_reached = (s:find("%f[%a]you've hit your ") or s:find("%f[%a]you have hit your ")
    or s:find("%f[%a]you've reached your ") or s:find("%f[%a]you have reached your ")) ~= nil
  if you_hit_or_reached and (s:find("%f[%a]limit%f[%A]") ~= nil or s:find("%f[%a]quota%f[%A]") ~= nil) then
    return true
  end
  local you_exhausted = (s:find("%f[%a]you've exhausted your ") or s:find("%f[%a]you have exhausted your ")) ~= nil
  if you_exhausted and (s:find("%f[%a]quota%f[%A]") ~= nil or s:find("%f[%a]capacity%f[%A]") ~= nil) then
    return true
  end
  return s:match("you'?ve? %a+ your [%w%-]+ limit") ~= nil
end

function M.split_recap(text)
  local s = clean(text):gsub("%s*%(turn off recaps in /config%)%s*$", "")
  local from, to = s:find("%f[%a]Next[:,]%s*")
  if not from then
    from = s:find("%f[%a]Next I ")
    to = from and (from + 4) or nil
  end
  for i = 1, #NEXT_PATTERNS do
    if from then break end
    from, to = s:find(NEXT_PATTERNS[i])
  end
  if not from then return s, nil end
  local ask = s:sub(to + 1):gsub("^to ", "")
  if ask == "" then return clean(s:sub(1, from - 1)), nil end
  return clean(s:sub(1, from - 1)), ask:sub(1, 1):upper() .. ask:sub(2)
end

local function is_chrome_line(line)
  local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
  if trimmed == "" then return true end
  for i = 1, #CHROME_RULES do
    local ch = CHROME_RULES[i]
    if #trimmed >= 10 * #ch and trimmed:gsub(ch, "") == "" then return true end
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
  local pos, len = 1, #text
  while pos <= len do
    local nl = text:find("\n", pos, true)
    local line_end = nl and (nl - 1) or len
    local trimmed_end = trim_right_end(text, line_end, pos - 1)
    raw[#raw + 1] = trimmed_end >= pos and text:sub(pos, trimmed_end) or ""
    if not nl then break end
    pos = nl + 1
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
      local l = line
      if l:find("[", 1, true) then
        l = l:gsub("%[([^%]]*)%]%([^%)]*%)", "%1")
      end
      if l:find("~~", 1, true) then
        l = l:gsub("~~", "")
      end
      l = l:gsub("^%s*>%s*", "")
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

local function last_non_empty_line(text)
  local e = trim_right_end(text, #text, 0)
  if e == 0 then return nil, 0 end
  local s = e
  while s >= 1 and text:byte(s) ~= 10 do
    s = s - 1
  end
  return text:sub(s + 1, e), s
end

--- Strictly parse Claude Code's numbered permission/question prompt from terminal text.
function M.read_choice_prompt(screen, kind)
  if kind ~= "permission" and kind ~= "question" then return nil end
  local text = tostring(screen or "")
  -- Fast reject on the trailing footer line in O(tail) before touching scrollback above.
  local tail_line, nl_pos = last_non_empty_line(text)
  if not tail_line or not footer_fits(tail_line, kind) then return nil end
  if tail_line:find("%c") or is_cut(tail_line) then return nil end

  -- Walk backward from the footer to the horizontal prompt rule without splitting earlier scrollback.
  local rev = { tail_line }
  local found_rule = false
  local pos = nl_pos
  while pos >= 1 do
    local line_end = pos - 1
    local prev_nl = line_end
    while prev_nl >= 1 and text:byte(prev_nl) ~= 10 do
      prev_nl = prev_nl - 1
    end
    local trimmed_end = trim_right_end(text, line_end, prev_nl)
    local line = trimmed_end > prev_nl and text:sub(prev_nl + 1, trimmed_end) or ""
    if line:find("%c") or is_cut(line) then return nil end
    rev[#rev + 1] = line
    if #line >= 20 * #RULE and only(line, RULE) then
      found_rule = true
      break
    end
    pos = prev_nl
  end
  if not found_rule then return nil end

  local count = #rev
  local lines = {}
  for i = 1, count do
    lines[i] = rev[count - i + 1]
  end
  local first, last = 1, count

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
  stale_seconds = stale_seconds or (wt.DEFAULT_STALE_DAYS * 86400)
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
  away_min_seconds = away_min_seconds ~= nil and away_min_seconds or wt.DEFAULT_AWAY_MIN_SECONDS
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
      away_for = wt.format_age(elapsed),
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

return M
