-- Rex 1.1+ Lua block integration for rex-status (loaded via rex.plugin).
-- Gracefully degrades on Rex < 1.1 where rex.block_type is unavailable.
local triage = require("rex_status.triage")

local M = {}
M.FLAVOR = "andrew-bierman.rex-status.triage"

local function truncate(text, max_len)
  text = tostring(text or "")
  if max_len <= 0 then return "" end
  if #text <= max_len then return text end
  if max_len == 1 then
    local b = text:byte(1)
    return (b and b < 128) and text:sub(1, 1) or ""
  end
  local cut = max_len - 1
  while cut > 0 do
    local next_b = text:byte(cut + 1)
    if not next_b or next_b < 128 or next_b >= 192 then
      break
    end
    cut = cut - 1
  end
  return text:sub(1, cut) .. "…"
end

--- Register the Rex 1.1+ triage block type against the supplied rex runtime (defaults to _G.rex).
function M.register(rex_api, settings)
  rex_api = rex_api or _G.rex
  settings = type(settings) == "table" and settings or {}
  if type(rex_api) ~= "table" or type(rex_api.block_type) ~= "function" then
    return nil, "rex.block_type requires Rex Server 1.1+"
  end

  local view_state = {}
  local TriageBlock = rex_api.block_type({
    name = M.FLAVOR,
    title = "Rex Status",
    description = "Attention-sorted agent triage (needs_you, working, quiet) with worktree resolution and away-note.",
  })

  local function refresh(self)
    local snap = triage.gather_triage(rex_api, {
      stale_days = settings.stale_days,
      away_min_seconds = settings.away_min_seconds,
      all_sessions = settings.all_sessions,
    }, view_state)
    if snap then
      self.snapshot = snap
      local count = #snap.panes
      if count == 0 then
        self.selected = 0
      elseif (self.selected or 0) < 1 or self.selected > count then
        self.selected = 1
      end
    end
  end

  function TriageBlock:create()
    self.selected = 1
    self.snapshot = {
      counts = { needs_you = 0, working = 0, quiet = 0, total = 0 },
      panes = {},
    }
    refresh(self)
    if type(self.every) == "function" then
      local interval = math.max(1, tonumber(settings.refresh_seconds) or 5)
      self:every(interval, function()
        refresh(self)
        if type(self.redraw) == "function" then self:redraw() end
      end)
    end
  end

  function TriageBlock:key(event)
    local key = type(event) == "table" and event.key or ""
    local total = self.snapshot and #self.snapshot.panes or 0
    if (key == "j" or key == "down") and total > 0 then
      self.selected = math.min(total, (self.selected or 1) + 1)
    elseif (key == "k" or key == "up") and total > 0 then
      self.selected = math.max(1, (self.selected or 1) - 1)
    elseif key == "home" and total > 0 then
      self.selected = 1
    elseif (key == "end" or key == "G") and total > 0 then
      self.selected = total
    elseif key == "g" then
      refresh(self)
    end
    if type(self.redraw) == "function" then self:redraw() end
  end

  function TriageBlock:draw(screen)
    local snap = self.snapshot or { counts = { needs_you = 0, working = 0, quiet = 0 }, panes = {} }
    local width = math.max(20, (screen and screen.width) or 80)
    local height = math.max(5, (screen and screen.height) or 24)
    local y = 1
    local counts = snap.counts or { needs_you = 0, working = 0, quiet = 0 }
    screen:print(
      2,
      y,
      truncate(
        string.format(
          "Rex Status  %d needs you  %d working  %d quiet",
          counts.needs_you or 0,
          counts.working or 0,
          counts.quiet or 0
        ),
        width - 3
      )
    )
    y = y + 1
    if snap.away_note and snap.away_note.text then
      screen:print(
        2,
        y,
        truncate("While away (" .. (snap.away_note.away_for or "") .. "): " .. snap.away_note.text, width - 3)
      )
      y = y + 1
    end
    y = y + 1

    local rows = {}
    local last_bucket = nil
    local titles = { needs_you = "NEEDS YOU", working = "WORKING", quiet = "QUIET" }
    local selected_row = 1
    for idx, pane in ipairs(snap.panes or {}) do
      if pane.bucket ~= last_bucket then
        last_bucket = pane.bucket
        rows[#rows + 1] = { text = titles[pane.bucket] or tostring(pane.bucket) }
      end
      local cursor = idx == self.selected and ">" or " "
      local tag = triage.format_repo_tag(pane.repo, pane.branch)
      local detail = pane.ask or pane.reason or pane.state or ""
      local label = (pane.session_label and pane.session_label ~= "") and pane.session_label or pane.session_id
      local line = string.format("%s [%s] %s (%s) %s", cursor, tostring(pane.harness or "unknown"), label, tag, detail)
      rows[#rows + 1] = { text = line, pane_idx = idx }
      if idx == self.selected then
        selected_row = #rows
      end
    end

    local avail = math.max(1, height - y)
    if #rows == 0 then
      if y < height then
        screen:print(2, y, truncate("No active agent panes.", width - 3))
      end
    else
      local start_row = 1
      if #rows > avail and selected_row > avail then
        start_row = selected_row - avail + 1
      end
      for r = start_row, math.min(#rows, start_row + avail - 1) do
        screen:print(2, y, truncate(rows[r].text, width - 3))
        y = y + 1
      end
    end
    screen:print(2, height, truncate("j/k move  g refresh  G/home/end jump", width - 3))
  end

  TriageBlock.methods = {
    triage = {
      description = "Return attention-sorted agent panes with worktree resolution and away-note delta.",
      run = function(self)
        refresh(self)
        return self.snapshot
      end,
    },
    reply = {
      description = "TOCTOU-safe reply to an agent pane after re-reading its live status.",
      run = function(_, args)
        return triage.dispatch_reply(rex_api, args)
      end,
    },
    choose = {
      description = "TOCTOU-safe numbered choice dispatch after re-reading the target prompt.",
      run = function(_, args)
        return triage.dispatch_choice(rex_api, args)
      end,
    },
  }

  return TriageBlock
end

-- Auto-register when loaded directly as a Rex 1.1+ rex.plugin module.
if type(_G.rex) == "table" and type(_G.rex.block_type) == "function" then
  M.register(_G.rex, type(_G.rex.settings) == "table" and _G.rex.settings or {})
end

return M
