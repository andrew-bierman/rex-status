-- Rex 1.1+ Lua block integration for rex-status (loaded via rex.plugin).
-- Gracefully degrades on Rex < 1.1 where rex.block_type is unavailable.
local triage = require("rex_status.triage")
local render = require("rex_status.block_render")

local M = {}
M.FLAVOR = "andrew-bierman.rex-status.triage"

local FILTER_CYCLE = render.FILTER_CYCLE
local SORT_CYCLE = render.SORT_CYCLE
local BUCKET_BY_KEY = render.BUCKET_BY_KEY
local DEFAULT_QUICK_REPLIES = render.DEFAULT_QUICK_REPLIES

--- Register the Rex 1.1+ triage block type against the supplied rex runtime (defaults to _G.rex).
function M.register(rex_api, settings)
  rex_api = rex_api or _G.rex
  settings = type(settings) == "table" and settings or {}
  if type(rex_api) ~= "table" or type(rex_api.block_type) ~= "function" then
    return nil, "rex.block_type requires Rex Server 1.1+"
  end

  local quick_replies = {}
  local raw_qr = type(settings.quick_replies) == "table" and settings.quick_replies or DEFAULT_QUICK_REPLIES
  for _, v in ipairs(raw_qr) do
    if type(v) == "string" and v ~= "" and #quick_replies < 9 then
      quick_replies[#quick_replies + 1] = v
    end
  end
  if #quick_replies == 0 then
    quick_replies = DEFAULT_QUICK_REPLIES
  end

  local view_state = {}
  local TriageBlock = rex_api.block_type({
    name = M.FLAVOR,
    title = "Rex Status",
    description = "Attention-sorted agent triage (needs_you, working, quiet) with worktree resolution and away-note.",
  })

  local function ensure_search_haystacks(self, panes, snap_seq)
    if self._haystacks_seq == snap_seq and type(self._search_haystacks) == "table" then
      return self._search_haystacks
    end
    local hs = {}
    for i = 1, #panes do
      hs[i] = render.build_search_haystack(panes[i])
    end
    self._search_haystacks = hs
    self._haystacks_seq = snap_seq
    return hs
  end

  local function current_visible(self)
    local panes = (self.snapshot and self.snapshot.panes) or {}
    local snap_seq = self._snapshot_seq or 0
    local pin_seq = self._pin_seq or 0
    local bf = self.bucket_filter or "all"
    local rf = self.repo_filter or "all"
    local hf = self.harness_filter or "all"
    local hq = self.hide_quiet == true
    local ao = self.alerts_only == true
    local sq = self.search_query or ""
    local sm = self.sort_mode or "attention"
    local cache = self._visible_cache
    if cache
      and cache.snap_seq == snap_seq
      and cache.pin_seq == pin_seq
      and cache.bf == bf
      and cache.rf == rf
      and cache.hf == hf
      and cache.hq == hq
      and cache.ao == ao
      and cache.sq == sq
      and cache.sm == sm
    then
      return cache.visible, cache.pos_by_idx
    end
    local haystacks = sq ~= "" and ensure_search_haystacks(self, panes, snap_seq) or nil
    local visible = render.filter_panes(panes, bf, sq, rf, hf, hq, haystacks, ao)
    render.sort_visible_items(visible, sm, self.pinned)
    local pos_by_idx = {}
    for i = 1, #visible do
      pos_by_idx[visible[i].orig_idx] = i
    end
    self._visible_cache = {
      snap_seq = snap_seq,
      pin_seq = pin_seq,
      bf = bf,
      rf = rf,
      hf = hf,
      hq = hq,
      ao = ao,
      sq = sq,
      sm = sm,
      visible = visible,
      pos_by_idx = pos_by_idx,
    }
    return visible, pos_by_idx
  end

  local function cached_filter_values(self, field)
    local snap_seq = self._snapshot_seq or 0
    local fcache = self._filter_values_cache
    if not fcache or fcache.snap_seq ~= snap_seq then
      fcache = { snap_seq = snap_seq }
      self._filter_values_cache = fcache
    end
    if fcache[field] == nil then
      local panes = (self.snapshot and self.snapshot.panes) or {}
      fcache[field] = render.collect_filter_values(panes, field)
    end
    return fcache[field]
  end

  local function current_plan(self, visible)
    local snap_seq = self._snapshot_seq or 0
    local pin_seq = self._pin_seq or 0
    local sm = self.sort_mode or "attention"
    local sel = self.selected or 0
    local pcache = self._plan_cache
    if pcache
      and pcache.visible == visible
      and pcache.snap_seq == snap_seq
      and pcache.pin_seq == pin_seq
      and pcache.sm == sm
      and pcache.sel == sel
    then
      return pcache.plan, pcache.selected_row, pcache.selected_pane
    end
    local plan, selected_row, selected_pane = render.plan_display_rows(visible, sm, sel, self.pinned)
    self._plan_cache = {
      visible = visible,
      snap_seq = snap_seq,
      pin_seq = pin_seq,
      sm = sm,
      sel = sel,
      plan = plan,
      selected_row = selected_row,
      selected_pane = selected_pane,
    }
    return plan, selected_row, selected_pane
  end

  local function current_bucket_bar(self, counts, panes, width)
    local snap_seq = self._snapshot_seq or 0
    local bf = self.bucket_filter or "all"
    local wide = (width == nil or width >= 85)
    local bcache = self._bucket_bar_cache
    if bcache and bcache.snap_seq == snap_seq and bcache.bf == bf and bcache.wide == wide then
      return bcache.bar
    end
    local bar = render.build_bucket_bar(counts, bf, panes, width)
    self._bucket_bar_cache = { snap_seq = snap_seq, bf = bf, wide = wide, bar = bar }
    return bar
  end

  local function cached_table_count(self, tbl, seq_field, count_field, seen_seq_field)
    local seq = self[seq_field] or 0
    if self[seen_seq_field] == seq and self[count_field] ~= nil then
      return self[count_field]
    end
    local n = 0
    for _ in pairs(tbl or {}) do
      n = n + 1
    end
    self[seen_seq_field] = seq
    self[count_field] = n
    return n
  end

  local function format_cached_row(self, entry, width, now_ts, is_marked)
    local snap_seq = self._snapshot_seq or 0
    local minute_bucket = (now_ts and now_ts > 0) and math.floor(now_ts / 60) or 0
    if not render.row_is_minute_stable(entry.pane, now_ts) then
      return render.format_pane_row(entry.pane, entry.is_sel, width, now_ts, is_marked, entry.is_pinned)
    end
    local rcache = self._row_cache
    if not rcache
      or rcache.snap_seq ~= snap_seq
      or rcache.width ~= width
      or rcache.minute_bucket ~= minute_bucket
    then
      rcache = { snap_seq = snap_seq, width = width, minute_bucket = minute_bucket, rows = {} }
      self._row_cache = rcache
    end
    local flags = (entry.is_sel and 1 or 0) + (is_marked and 2 or 0) + (entry.is_pinned and 4 or 0)
    local key = entry.pane_idx * 8 + flags
    local cached = rcache.rows[key]
    if cached ~= nil then
      return cached
    end
    local formatted = render.format_pane_row(entry.pane, entry.is_sel, width, now_ts, is_marked, entry.is_pinned)
    rcache.rows[key] = formatted
    return formatted
  end

  local function select_idx(self, idx)
    local panes = (self.snapshot and self.snapshot.panes) or {}
    local pane = idx and panes[idx] or nil
    if pane then
      self.selected = idx
      self.selected_key = render.pane_key(pane)
    else
      self.selected = 0
      self.selected_key = nil
    end
  end

  local function clamp_selection(self)
    local visible, pos_by_idx = current_visible(self)
    local count = #visible
    if count == 0 then
      select_idx(self, 0)
      self.scroll_top = 1
      return visible, pos_by_idx
    end
    local cur = self.selected or 0
    if pos_by_idx[cur] then
      local panes = (self.snapshot and self.snapshot.panes) or {}
      if panes[cur] then
        self.selected_key = render.pane_key(panes[cur])
      end
      return visible, pos_by_idx
    end
    select_idx(self, visible[1].orig_idx)
    self.scroll_top = 1
    return visible, pos_by_idx
  end

  local function selected_pane_info(self)
    local panes = (self.snapshot and self.snapshot.panes) or {}
    local cur = self.selected or 0
    return panes[cur]
  end

  local function set_notice(self, text, is_error)
    self.status_notice = {
      text = tostring(text or ""),
      is_error = is_error == true,
      at = triage.now_epoch(rex_api),
    }
  end

  local function has_active_filters(self)
    return (self.bucket_filter or "all") ~= "all"
      or (self.repo_filter or "all") ~= "all"
      or (self.harness_filter or "all") ~= "all"
      or self.hide_quiet == true
      or self.alerts_only == true
      or (self.search_query or "") ~= ""
  end

  local function reset_all_filters(self)
    self.bucket_filter = "all"
    self.repo_filter = "all"
    self.harness_filter = "all"
    self.hide_quiet = false
    self.alerts_only = false
    self.search_query = ""
    self.scroll_top = 1
    clamp_selection(self)
  end

  local function refresh(self)
    self.refreshing = true
    local started = os.clock()
    local snap = triage.gather_triage(rex_api, {
      stale_days = settings.stale_days,
      away_min_seconds = settings.away_min_seconds,
      all_sessions = settings.all_sessions,
    }, view_state)
    local elapsed_ms = math.max(0, math.floor((os.clock() - started) * 1000))
    self.refreshing = false
    if self.refresh_interval then
      self.countdown = self.refresh_interval
    end
    if snap then
      self.snapshot = snap
      self._snapshot_seq = (self._snapshot_seq or 0) + 1
      self._tail_cache = {}
      self._row_cache = nil
      self._filter_values_cache = nil
      self.last_error = nil
      self.last_refresh_at = triage.now_epoch(rex_api)
      self.last_refresh_ms = elapsed_ms

      -- Preserve selection by stable session:block key and prune exited panes from pins/marks.
      local live_keys = {}
      local matched_idx = nil
      local want_key = self.selected_key
      local panes = snap.panes or {}
      for i = 1, #panes do
        local k = render.pane_key(panes[i])
        live_keys[k] = true
        if want_key and k == want_key then
          matched_idx = i
        end
      end
      if want_key then
        self.selected = matched_idx or 0
      end
      if type(self.pinned) == "table" then
        local pruned_pins = false
        for k in pairs(self.pinned) do
          if not live_keys[k] then
            self.pinned[k] = nil
            pruned_pins = true
          end
        end
        if pruned_pins then
          self._pin_seq = (self._pin_seq or 0) + 1
        end
      end
      if type(self.marked) == "table" then
        local pruned_marks = false
        for k in pairs(self.marked) do
          if not live_keys[k] then
            self.marked[k] = nil
            pruned_marks = true
          end
        end
        if pruned_marks then
          self._mark_seq = (self._mark_seq or 0) + 1
        end
      end
      clamp_selection(self)
    else
      self.last_error = "Unable to query Rex sessions"
    end
  end

  local function ensure_tail_lines(self, pane, now_ts)
    if type(pane) ~= "table" then return nil, "no pane selected" end
    self._tail_cache = self._tail_cache or {}
    local k = render.pane_key(pane)
    local entry = self._tail_cache[k]
    if entry
      and entry.updated_at == pane.updated_at
      and (not now_ts or not entry.fetched_at or (now_ts - entry.fetched_at) < 5)
    then
      return entry.lines, entry.err
    end
    local lines, err = triage.fetch_pane_tail(
      rex_api,
      pane.session_id,
      pane.block_id,
      10,
      view_state.attached_sessions
    )
    self._tail_cache[k] = {
      lines = lines,
      err = err,
      updated_at = pane.updated_at,
      fetched_at = now_ts or 0,
    }
    return lines, err
  end

  function TriageBlock:create()
    local interval = math.max(1, tonumber(settings.refresh_seconds) or 5)
    self.selected = 1
    self.selected_key = nil
    self.scroll_top = 1
    self._last_page_size = 10
    self.bucket_filter = "all"
    self.repo_filter = "all"
    self.harness_filter = "all"
    self.hide_quiet = false
    self.alerts_only = false
    self.sort_mode = "attention"
    self.marked = {}
    self.pinned = {}
    self._snapshot_seq = 0
    self._pin_seq = 0
    self._mark_seq = 0
    self._visible_cache = nil
    self._plan_cache = nil
    self._bucket_bar_cache = nil
    self._row_cache = nil
    self._filter_values_cache = nil
    self._search_haystacks = nil
    self._haystacks_seq = nil
    self._tail_cache = {}
    self.search_query = ""
    self.search_active = false
    self.reply_active = false
    self.reply_text = ""
    self.reply_target = nil
    self.template_active = false
    self.template_targets = nil
    self.choice_active = false
    self.choice_target = nil
    self.status_notice = nil
    self.last_error = nil
    self.show_detail = false
    self.show_tail = false
    self.show_help = false
    self.paused = false
    self.refreshing = false
    self.refresh_interval = interval
    self.countdown = interval
    self.last_refresh_at = nil
    self.last_refresh_ms = nil
    self.snapshot = {
      counts = { needs_you = 0, working = 0, quiet = 0, total = 0 },
      panes = {},
    }
    refresh(self)
    if type(self.every) == "function" then
      self:every(1, function()
        if self.paused then return end
        if (self.refresh_interval or 1) <= 1 then
          refresh(self)
        else
          self.countdown = (self.countdown or self.refresh_interval) - 1
          if self.countdown <= 0 then
            refresh(self)
          end
        end
        if type(self.redraw) == "function" then self:redraw() end
      end)
    end
  end

  local function append_ascii_char(buf, key, event)
    if key == "backspace" then
      return #buf > 0 and buf:sub(1, #buf - 1) or buf, true
    end
    local ch = (type(event) == "table" and type(event.text) == "string" and #event.text == 1 and event.text)
      or (#key == 1 and key)
    if ch and ch:byte(1) >= 32 and ch:byte(1) <= 126 then
      return buf .. ch, true
    end
    return buf, false
  end

  local function handle_search_key(self, key, event)
    if key == "escape" then
      if (self.search_query or "") ~= "" then
        self.search_query = ""
      else
        self.search_active = false
      end
      clamp_selection(self)
      return true
    elseif key == "enter" or key == "return" then
      self.search_active = false
      clamp_selection(self)
      return true
    end
    local next_q, handled = append_ascii_char(self.search_query or "", key, event)
    if handled then
      self.search_query = next_q
      clamp_selection(self)
      return true
    end
    return false
  end

  local function send_reply_to_target(self, target, text)
    local res = triage.dispatch_reply(rex_api, {
      session_id = target.session_id,
      block_id = target.block_id,
      text = text,
      expected_pid = target.pid,
      expected_state = target.state,
      expected_updated_at = target.updated_at,
    })
    if res and res.ok then
      set_notice(self, "Sent reply to " .. tostring(target.label or target.session_id), false)
      refresh(self)
    else
      local result = res and res.result or "failed"
      local reason = res and res.reason or "dispatch failed"
      set_notice(self, string.format("Reply %s: %s", tostring(result), tostring(reason)), true)
      if result == "changed" or result == "blocked" or result == "gone" then
        refresh(self)
      end
    end
  end

  local function handle_reply_key(self, key, event)
    if key == "escape" then
      self.reply_active = false
      self.reply_text = ""
      self.reply_target = nil
      set_notice(self, "Reply cancelled", false)
      return true
    elseif key == "enter" or key == "return" then
      local target = self.reply_target
      local text = self.reply_text or ""
      self.reply_active = false
      self.reply_text = ""
      self.reply_target = nil
      if not target or text:match("^%s*$") then
        set_notice(self, "Reply cancelled (empty)", false)
        return true
      end
      send_reply_to_target(self, target, text)
      return true
    end
    local next_text, handled = append_ascii_char(self.reply_text or "", key, event)
    if handled then
      self.reply_text = next_text
      return true
    end
    return false
  end

  local function make_reply_target(pane)
    return {
      session_id = pane.session_id,
      block_id = pane.block_id,
      label = render.pane_label(pane),
      pid = pane.pid,
      state = pane.state,
      updated_at = pane.updated_at,
    }
  end

  local function collect_batch_panes(self, predicate)
    local visible = current_visible(self)
    local marked = self.marked or {}
    local has_marked = next(marked) ~= nil
    local out = {}
    for _, item in ipairs(visible) do
      local pane = item.pane
      local key = render.pane_key(pane)
      local matches_scope = has_marked and marked[key] or (not has_marked and pane.bucket == "needs_you")
      if matches_scope and predicate(pane) then
        out[#out + 1] = pane
      end
    end
    return out, has_marked
  end

  local function handle_template_key(self, key)
    if key == "escape" or key == "t" or key == "T" then
      self.template_active = false
      self.template_targets = nil
      return true
    end
    local n = tonumber(key)
    if n and n >= 1 and n <= #quick_replies and math.floor(n) == n then
      local targets = self.template_targets or {}
      local text = quick_replies[n]
      self.template_active = false
      self.template_targets = nil
      if #targets == 1 and text then
        send_reply_to_target(self, targets[1], text)
      elseif #targets > 1 and text then
        local ok_count = 0
        for _, target in ipairs(targets) do
          local res = triage.dispatch_reply(rex_api, {
            session_id = target.session_id,
            block_id = target.block_id,
            text = text,
            expected_pid = target.pid,
            expected_state = target.state,
            expected_updated_at = target.updated_at,
          })
          if res and res.ok then
            ok_count = ok_count + 1
            if self.marked then
              self.marked[tostring(target.session_id) .. ":" .. tostring(target.block_id)] = nil
              self._mark_seq = (self._mark_seq or 0) + 1
            end
          end
        end
        set_notice(
          self,
          string.format("Batch sent '%s' to %d/%d panes", text, ok_count, #targets),
          ok_count < #targets
        )
        refresh(self)
      end
      return true
    end
    return false
  end

  local function handle_choice_key(self, key)
    if key == "escape" or key == "c" then
      self.choice_active = false
      self.choice_target = nil
      return true
    end
    local n = tonumber(key)
    if n and n >= 1 and n <= 9 and math.floor(n) == n then
      local target = self.choice_target
      local opts = (target and type(target.choice) == "table" and type(target.choice.options) == "table")
        and target.choice.options or {}
      local chosen_opt = nil
      for i, opt in ipairs(opts) do
        if (tonumber(opt.num or opt.n) or i) == n then
          chosen_opt = opt
          break
        end
      end
      if not chosen_opt then
        set_notice(self, string.format("Choice #%d unavailable", n), true)
        return true
      end
      if chosen_opt.own then
        self.choice_active = false
        self.choice_target = nil
        set_notice(self, string.format("Option #%d requires custom text — press o to focus pane", n), true)
        return true
      end
      self.choice_active = false
      self.choice_target = nil
      local res = triage.dispatch_choice(rex_api, {
        session_id = target.session_id,
        block_id = target.block_id,
        choice = n,
        expected_prompt = target.choice.text,
        expected_pid = target.pid,
        expected_kind = target.choice.kind,
        expected_updated_at = target.choice.updated_at or target.updated_at,
      })
      if res and res.ok then
        set_notice(self, string.format("Sent choice #%d to %s", n, tostring(target.label or target.session_id)), false)
        refresh(self)
      else
        local result = res and res.result or "failed"
        local reason = res and res.reason or "dispatch failed"
        set_notice(self, string.format("Choice %s: %s", tostring(result), tostring(reason)), true)
        refresh(self)
      end
      return true
    end
    return false
  end

  local function copy_to_clipboard(text)
    if type(rex_api.set_clipboard) == "function" then
      pcall(rex_api.set_clipboard, text)
    elseif type(rex_api.clipboard_set) == "function" then
      pcall(rex_api.clipboard_set, text)
    end
  end

  function TriageBlock:key(event)
    local key = type(event) == "table" and tostring(event.key or "") or ""
    if self.reply_active and handle_reply_key(self, key, event) then
      if type(self.redraw) == "function" then self:redraw() end
      return
    end
    if self.template_active and handle_template_key(self, key) then
      if type(self.redraw) == "function" then self:redraw() end
      return
    end
    if self.choice_active and handle_choice_key(self, key) then
      if type(self.redraw) == "function" then self:redraw() end
      return
    end
    if self.search_active and handle_search_key(self, key, event) then
      if type(self.redraw) == "function" then self:redraw() end
      return
    end

    local visible, pos_by_idx = current_visible(self)
    local vcount = #visible
    local pos = pos_by_idx[self.selected or 0] or 0

    local function jump_matching(predicate, direction, empty_notice, fallback_bucket)
      local target_idx = nil
      if direction > 0 then
        local first_match, next_match = nil, nil
        for i = 1, vcount do
          local item = visible[i]
          if predicate(item.pane) then
            if not first_match then first_match = item.orig_idx end
            if i > pos and not next_match then next_match = item.orig_idx end
          end
        end
        target_idx = next_match or first_match
      else
        local last_match, prev_match = nil, nil
        for i = vcount, 1, -1 do
          local item = visible[i]
          if predicate(item.pane) then
            if not last_match then last_match = item.orig_idx end
            if i < pos and not prev_match then prev_match = item.orig_idx end
          end
        end
        target_idx = prev_match or last_match
      end
      if target_idx then
        select_idx(self, target_idx)
        return
      end
      -- Fall back across all panes if the current bucket filter hid matching panes.
      local panes = (self.snapshot and self.snapshot.panes) or {}
      local fallback_idx = nil
      if direction > 0 then
        for i = 1, #panes do
          if predicate(panes[i]) then fallback_idx = i; break end
        end
      else
        for i = #panes, 1, -1 do
          if predicate(panes[i]) then fallback_idx = i; break end
        end
      end
      if not fallback_idx then
        set_notice(self, empty_notice, false)
        return
      end
      if fallback_bucket then
        if (self.bucket_filter or "all") ~= "all" and self.bucket_filter ~= fallback_bucket then
          self.bucket_filter = fallback_bucket
        end
      elseif (self.bucket_filter or "all") ~= "all" then
        self.bucket_filter = "all"
      end
      select_idx(self, fallback_idx)
      clamp_selection(self)
    end

    if key == "?" then
      self.show_help = not self.show_help
    elseif key == "escape" then
      if self.status_notice then
        self.status_notice = nil
      elseif self.show_help then
        self.show_help = false
      elseif self.show_tail then
        self.show_tail = false
      elseif self.show_detail then
        self.show_detail = false
      elseif has_active_filters(self) then
        reset_all_filters(self)
      end
    elseif key == "0" then
      if has_active_filters(self) then
        reset_all_filters(self)
        set_notice(self, "Cleared all filters", false)
      end
    elseif (key == "j" or key == "down") and vcount > 0 then
      local next_pos = math.min(vcount, math.max(1, pos) + 1)
      select_idx(self, visible[next_pos].orig_idx)
    elseif (key == "k" or key == "up") and vcount > 0 then
      local prev_pos = math.max(1, (pos > 0 and pos or 1) - 1)
      select_idx(self, visible[prev_pos].orig_idx)
    elseif (key == "pagedown" or key == "pgdn" or key == "]") and vcount > 0 then
      local step = math.max(1, self._last_page_size or 10)
      local next_pos = math.min(vcount, math.max(1, pos) + step)
      select_idx(self, visible[next_pos].orig_idx)
    elseif (key == "pageup" or key == "pgup" or key == "[") and vcount > 0 then
      local step = math.max(1, self._last_page_size or 10)
      local prev_pos = math.max(1, (pos > 0 and pos or 1) - step)
      select_idx(self, visible[prev_pos].orig_idx)
    elseif key == "home" and vcount > 0 then
      select_idx(self, visible[1].orig_idx)
    elseif (key == "end" or key == "G") and vcount > 0 then
      select_idx(self, visible[vcount].orig_idx)
    elseif BUCKET_BY_KEY[key] then
      local target_bucket = BUCKET_BY_KEY[key]
      if (self.bucket_filter or "all") ~= "all" and self.bucket_filter ~= target_bucket then
        self.bucket_filter = target_bucket
      end
      local panes = (self.snapshot and self.snapshot.panes) or {}
      for idx, pane in ipairs(panes) do
        if pane.bucket == target_bucket then
          select_idx(self, idx)
          break
        end
      end
      clamp_selection(self)
    elseif key == "f" or key == "tab" then
      self.bucket_filter = render.cycle_in_list(FILTER_CYCLE, self.bucket_filter or "all")
      clamp_selection(self)
    elseif key == "z" then
      self.hide_quiet = not self.hide_quiet
      clamp_selection(self)
      set_notice(self, self.hide_quiet and "Focus mode: quiet panes hidden" or "Focus mode off", false)
    elseif key == "!" then
      self.alerts_only = not self.alerts_only
      clamp_selection(self)
      set_notice(self, self.alerts_only and "Alerts filter: limit/blocked/error only" or "Alerts filter off", false)
    elseif key == "l" then
      local pane = selected_pane_info(self)
      local repo = pane and pane.repo or nil
      if type(repo) ~= "string" or repo == "" then
        set_notice(self, "Selected pane has no repository", true)
      elseif (self.repo_filter or "all") == repo then
        self.repo_filter = "all"
        clamp_selection(self)
        set_notice(self, "Cleared repo filter", false)
      else
        self.repo_filter = repo
        clamp_selection(self)
        set_notice(self, "Filtered to repo: " .. repo, false)
      end
    elseif key == "R" then
      local repos = cached_filter_values(self, "repo")
      self.repo_filter = render.cycle_in_list(repos, self.repo_filter or "all")
      clamp_selection(self)
    elseif key == "H" then
      local harnesses = cached_filter_values(self, "harness")
      self.harness_filter = render.cycle_in_list(harnesses, self.harness_filter or "all")
      clamp_selection(self)
    elseif key == "P" then
      local pane = selected_pane_info(self)
      if pane then
        local k = render.pane_key(pane)
        self.pinned = self.pinned or {}
        if self.pinned[k] then
          self.pinned[k] = nil
          set_notice(self, "Unpinned " .. render.pane_label(pane), false)
        else
          self.pinned[k] = true
          set_notice(self, "Pinned " .. render.pane_label(pane), false)
        end
        self._pin_seq = (self._pin_seq or 0) + 1
        clamp_selection(self)
      end
    elseif key == "s" then
      self.sort_mode = render.cycle_in_list(SORT_CYCLE, self.sort_mode or "attention")
      clamp_selection(self)
    elseif key == "x" then
      local pane = selected_pane_info(self)
      if pane then
        local k = render.pane_key(pane)
        self.marked = self.marked or {}
        if self.marked[k] then
          self.marked[k] = nil
        else
          self.marked[k] = true
        end
        self._mark_seq = (self._mark_seq or 0) + 1
      end
    elseif key == "V" then
      self.marked = self.marked or {}
      local all_marked = vcount > 0
      for _, item in ipairs(visible) do
        if not self.marked[render.pane_key(item.pane)] then
          all_marked = false
          break
        end
      end
      for _, item in ipairs(visible) do
        self.marked[render.pane_key(item.pane)] = not all_marked and true or nil
      end
      self._mark_seq = (self._mark_seq or 0) + 1
    elseif key == "X" then
      self.marked = {}
      self._mark_seq = (self._mark_seq or 0) + 1
    elseif key == "n" then
      jump_matching(function(p) return p.bucket == "needs_you" end, 1, "No panes need you", "needs_you")
    elseif key == "N" then
      jump_matching(function(p) return p.bucket == "needs_you" end, -1, "No panes need you", "needs_you")
    elseif key == "a" then
      jump_matching(render.is_alert_pane, 1, "No active alert panes", nil)
    elseif key == "A" then
      jump_matching(render.is_alert_pane, -1, "No active alert panes", nil)
    elseif key == "/" then
      self.search_active = true
      self.show_help = false
    elseif key == "i" or key == "m" then
      local pane = selected_pane_info(self)
      if not pane then
        set_notice(self, "No pane selected", true)
      elseif not pane.can_reply then
        local hint = pane.can_choose and "Pane is waiting for a choice (press c)" or "Cannot reply to selected pane"
        set_notice(self, hint, true)
      else
        self.reply_active = true
        self.reply_text = ""
        self.reply_target = make_reply_target(pane)
        self.show_help = false
        self.status_notice = nil
      end
    elseif key == "t" then
      local pane = selected_pane_info(self)
      if not pane then
        set_notice(self, "No pane selected", true)
      elseif not pane.can_reply then
        local hint = pane.can_choose and "Pane is waiting for a choice (press c or y)" or "Cannot reply to selected pane"
        set_notice(self, hint, true)
      else
        self.template_active = true
        self.template_targets = { make_reply_target(pane) }
        self.show_help = false
        self.status_notice = nil
      end
    elseif key == "T" then
      local batch = collect_batch_panes(self, function(p) return p.can_reply == true end)
      if #batch == 0 then
        set_notice(self, "No replyable marked or needs_you panes", true)
      else
        local targets = {}
        for _, p in ipairs(batch) do
          targets[#targets + 1] = make_reply_target(p)
        end
        self.template_active = true
        self.template_targets = targets
        self.show_help = false
        self.status_notice = nil
      end
    elseif key == "y" then
      local pane = selected_pane_info(self)
      if not pane or not pane.can_choose or type(pane.choice) ~= "table"
        or type(pane.choice.options) ~= "table" or #pane.choice.options == 0
      then
        set_notice(self, "No active choice prompt to approve", true)
      else
        local first_opt = pane.choice.options[1]
        local num = tonumber(first_opt and (first_opt.num or first_opt.n)) or 1
        local res = triage.dispatch_choice(rex_api, {
          session_id = pane.session_id,
          block_id = pane.block_id,
          choice = num,
          expected_prompt = pane.choice.text,
          expected_pid = pane.pid,
          expected_kind = pane.choice.kind,
          expected_updated_at = pane.choice.updated_at or pane.updated_at,
        })
        if res and res.ok then
          set_notice(self, string.format("Approved #%d on %s", num, render.pane_label(pane)), false)
          refresh(self)
        else
          local result = res and res.result or "failed"
          local reason = res and res.reason or "dispatch failed"
          set_notice(self, string.format("Approve %s: %s", tostring(result), tostring(reason)), true)
          refresh(self)
        end
      end
    elseif key == "Y" then
      local batch = collect_batch_panes(self, function(p)
        return p.can_choose == true
          and type(p.choice) == "table"
          and type(p.choice.options) == "table"
          and #p.choice.options > 0
      end)
      if #batch == 0 then
        set_notice(self, "No marked or needs_you choice prompts to approve", true)
      else
        local ok_count = 0
        for _, pane in ipairs(batch) do
          local first_opt = pane.choice.options[1]
          local num = tonumber(first_opt and (first_opt.num or first_opt.n)) or 1
          local res = triage.dispatch_choice(rex_api, {
            session_id = pane.session_id,
            block_id = pane.block_id,
            choice = num,
            expected_prompt = pane.choice.text,
            expected_pid = pane.pid,
            expected_kind = pane.choice.kind,
            expected_updated_at = pane.choice.updated_at or pane.updated_at,
          })
          if res and res.ok then
            ok_count = ok_count + 1
            if self.marked then
              self.marked[render.pane_key(pane)] = nil
              self._mark_seq = (self._mark_seq or 0) + 1
            end
          end
        end
        set_notice(
          self,
          string.format("Batch approved %d/%d panes", ok_count, #batch),
          ok_count < #batch
        )
        refresh(self)
      end
    elseif key == "c" then
      local pane = selected_pane_info(self)
      if not pane or not pane.can_choose or type(pane.choice) ~= "table"
        or type(pane.choice.options) ~= "table" or #pane.choice.options == 0
      then
        set_notice(self, "No active choice prompt on selected pane", true)
      else
        self.choice_active = true
        self.choice_target = {
          session_id = pane.session_id,
          block_id = pane.block_id,
          label = render.pane_label(pane),
          pid = pane.pid,
          updated_at = pane.updated_at,
          choice = pane.choice,
        }
        self.show_help = false
        self.status_notice = nil
      end
    elseif key == "o" then
      local pane = selected_pane_info(self)
      if not pane then
        set_notice(self, "No pane selected", true)
      else
        local res = triage.focus_pane(rex_api, { session_id = pane.session_id, block_id = pane.block_id })
        if res and res.ok then
          set_notice(self, "Focused " .. render.pane_label(pane), false)
        else
          set_notice(self, "Jump failed: " .. tostring(res and res.reason or "unavailable"), true)
        end
      end
    elseif key == "u" then
      local pane = selected_pane_info(self)
      if not pane then
        set_notice(self, "No pane selected", true)
      else
        local url = pane.url or pane.repo_url
        if type(url) ~= "string" or url == "" then
          set_notice(self, "No PR/CI/repo URL for selected pane", true)
        else
          local res = triage.open_url(rex_api, { url = url })
          if res and res.ok then
            set_notice(self, "Opened " .. url, false)
          elseif res and res.result == "unsupported" then
            copy_to_clipboard(url)
            set_notice(self, "Copied URL: " .. url, false)
          else
            set_notice(self, "Open URL failed: " .. tostring(res and res.reason or "unavailable"), true)
          end
        end
      end
    elseif key == "v" then
      if vcount > 0 then
        self.show_tail = not self.show_tail
        if self.show_tail then
          self.show_detail = false
        end
      end
    elseif key == "w" then
      local pane = selected_pane_info(self)
      if not pane then
        set_notice(self, "No pane selected", true)
      else
        local target = render.pane_key(pane)
        copy_to_clipboard(target)
        local tag = triage.format_repo_tag(pane.repo, pane.branch)
        set_notice(self, string.format("Copied %s (%s)", target, tag), false)
      end
    elseif key == "d" or key == "enter" or key == "return" or key == "space" then
      if vcount > 0 then
        self.show_detail = not self.show_detail
        if self.show_detail then
          self.show_tail = false
        end
      end
    elseif key == "p" then
      self.paused = not self.paused
    elseif key == "g" or key == "r" then
      refresh(self)
    end
    if type(self.redraw) == "function" then self:redraw() end
  end

  function TriageBlock:draw(screen)
    local snap = self.snapshot or { counts = { needs_you = 0, working = 0, quiet = 0 }, panes = {} }
    local width = math.max(20, (screen and screen.width) or 80)
    local height = math.max(5, (screen and screen.height) or 24)
    local now_ts = triage.now_epoch(rex_api)
    local y = 1
    local counts = snap.counts or { needs_you = 0, working = 0, quiet = 0 }

    local pin_count = cached_table_count(self, self.pinned, "_pin_seq", "_pin_count", "_pin_count_seq")
    local mark_count = cached_table_count(self, self.marked, "_mark_seq", "_mark_count", "_mark_count_seq")
    local header = render.build_header_line({
      counts = counts,
      panes = snap.panes,
      width = width,
      now_ts = now_ts,
      refreshing = self.refreshing,
      last_error = self.last_error,
      paused = self.paused,
      last_refresh_at = self.last_refresh_at,
      last_refresh_ms = self.last_refresh_ms,
      refresh_interval = self.refresh_interval,
      countdown = self.countdown,
      health = snap.health,
      bucket_filter = self.bucket_filter,
      hide_quiet = self.hide_quiet,
      alerts_only = self.alerts_only,
      repo_filter = self.repo_filter,
      harness_filter = self.harness_filter,
      sort_mode = self.sort_mode,
      pin_count = pin_count,
      mark_count = mark_count,
      search_active = self.search_active,
      search_query = self.search_query,
    })
    screen:print(2, y, render.truncate(header, width - 3))
    y = y + 1

    if width >= 68 and height >= 8 and ((counts.total or 0) > 0 or (self.bucket_filter or "all") ~= "all") then
      screen:print(2, y, render.truncate(current_bucket_bar(self, counts, snap.panes, width), width - 3))
      y = y + 1
    end

    if snap.away_note and snap.away_note.text then
      screen:print(
        2,
        y,
        render.truncate("While away (" .. (snap.away_note.away_for or "") .. "): " .. snap.away_note.text, width - 3)
      )
      y = y + 1
    end
    y = y + 1

    if self.show_help then
      for _, line in ipairs(render.build_help_lines()) do
        if y >= height then break end
        screen:print(2, y, render.truncate(line, width - 3))
        y = y + 1
      end
      screen:print(2, height, render.truncate("? close help  esc back", width - 3))
      return
    end

    local visible = current_visible(self)
    local plan, selected_row, selected_pane = current_plan(self, visible)

    local overlay_lines = {}
    if self.choice_active and self.choice_target then
      overlay_lines = render.build_choice_lines(self.choice_target)
    elseif self.template_active and self.template_targets then
      overlay_lines = render.build_template_lines(self.template_targets, quick_replies)
    elseif self.show_tail and selected_pane then
      local tail_lines, tail_err = ensure_tail_lines(self, selected_pane, now_ts)
      overlay_lines = render.build_tail_lines(selected_pane, tail_lines, tail_err)
    elseif self.show_detail and selected_pane then
      overlay_lines = render.build_detail_lines(selected_pane, now_ts)
    end
    local overlay_reserved = #overlay_lines > 0 and math.min(#overlay_lines, math.max(2, math.floor(height / 3))) or 0

    if self.status_notice and self.status_notice.at and now_ts and now_ts > 0 then
      local ttl = self.status_notice.is_error and 12 or 8
      if (now_ts - self.status_notice.at) >= ttl then
        self.status_notice = nil
      end
    end

    local notice_line = nil
    if self.reply_active and self.reply_target then
      notice_line = string.format("Reply %s: %s_", tostring(self.reply_target.label or ""), tostring(self.reply_text or ""))
    elseif self.status_notice and self.status_notice.text and self.status_notice.text ~= "" then
      local prefix = self.status_notice.is_error and "(!) " or "✓ "
      notice_line = prefix .. self.status_notice.text
    elseif self.last_error and self.last_error ~= "" then
      notice_line = "(!) " .. tostring(self.last_error)
    end
    local notice_reserved = (notice_line and height >= 5) and 1 or 0
    local avail = math.max(1, height - y - overlay_reserved - notice_reserved)
    self._last_page_size = avail

    local scroll_tag = ""
    if #plan == 0 then
      self.scroll_top = 1
      if y < height then
        local empty_msg = has_active_filters(self)
          and "No matching agent panes."
          or "No active agent panes."
        screen:print(2, y, render.truncate(empty_msg, width - 3))
      end
    else
      local start_row, end_row = render.compute_viewport(#plan, selected_row, avail, self.scroll_top)
      self.scroll_top = start_row
      if #plan > avail then
        scroll_tag = string.format("[%d-%d/%d] ", start_row, end_row, #plan)
      end
      local marked = self.marked
      for r = start_row, end_row do
        local entry = plan[r]
        local line_text
        if entry.header then
          line_text = entry.header
        else
          local is_marked = (marked and marked[render.pane_key(entry.pane)] == true) or false
          line_text = format_cached_row(self, entry, width, now_ts, is_marked)
        end
        screen:print(2, y, render.truncate(line_text, width - 3))
        y = y + 1
      end
    end

    if overlay_reserved > 0 then
      for i = 1, overlay_reserved do
        if y >= height - notice_reserved then break end
        screen:print(2, y, render.truncate(overlay_lines[i], width - 3))
        y = y + 1
      end
    end

    if notice_reserved > 0 and y < height then
      screen:print(2, height - 1, render.truncate(notice_line, width - 3))
    end

    local footer
    if self.reply_active then
      footer = "enter send  backspace delete  esc cancel"
    elseif self.template_active then
      footer = "1-9 send template  esc/t cancel"
    elseif self.choice_active then
      footer = "1-9 send choice  esc/c cancel"
    elseif self.search_active then
      footer = "type to filter  enter keep  esc clear"
    elseif width < 55 then
      footer = scroll_tag .. "j/k n/N a/A z/! v i/t/c/y o/u ? help"
    else
      footer = scroll_tag .. "j/k [/] n/N a/A 1-3/f/z/!/0 l/R/H P s x i/t/c/y Y/T o/u v/d/w ? help"
    end
    screen:print(2, height, render.truncate(footer, width - 3))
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
    focus = {
      description = "Focus a target block or session in Rex.",
      run = function(_, args)
        return triage.focus_pane(rex_api, args)
      end,
    },
    open_url = {
      description = "Open a validated https:// PR, CI, or repository URL via Rex.",
      run = function(_, args)
        return triage.open_url(rex_api, args)
      end,
    },
  }

  return TriageBlock
end

M._internal = {
  format_pane_row = render.format_pane_row,
  plan_display_rows = render.plan_display_rows,
  build_display_rows = render.build_display_rows,
  build_bucket_bar = render.build_bucket_bar,
  build_header_line = render.build_header_line,
  build_quota_badge = render.build_quota_badge,
  build_search_haystack = render.build_search_haystack,
  build_detail_lines = render.build_detail_lines,
  build_tail_lines = render.build_tail_lines,
  sort_visible_items = render.sort_visible_items,
  filter_panes = render.filter_panes,
  collect_filter_values = render.collect_filter_values,
  compute_viewport = render.compute_viewport,
  is_alert_pane = render.is_alert_pane,
  row_is_minute_stable = render.row_is_minute_stable,
}

-- Auto-register when loaded directly as a Rex 1.1+ rex.plugin module.
if type(_G.rex) == "table" and type(_G.rex.block_type) == "function" then
  M.register(_G.rex, type(_G.rex.settings) == "table" and _G.rex.settings or {})
end

return M
