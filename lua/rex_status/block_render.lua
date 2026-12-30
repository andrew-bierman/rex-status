-- Pure Lua 5.1 rendering, filtering, sorting, and viewport layout helpers for rex_status.block.
local triage = require("rex_status.triage")

local M = {}

M.FILTER_CYCLE = { "all", "needs_you", "working", "quiet" }
M.SORT_CYCLE = { "attention", "recent", "repo" }
M.BUCKET_TITLES = { needs_you = "NEEDS YOU", working = "WORKING", quiet = "QUIET" }
M.BUCKET_BY_KEY = { ["1"] = "needs_you", ["2"] = "working", ["3"] = "quiet" }
M.DEFAULT_QUICK_REPLIES = {
  "Continue",
  "Yes, proceed",
  "Run tests",
  "Commit & push",
  "Status?",
}
M.SHORT_HARNESS = {
  ["claude-code"] = "cc",
  codex = "cx",
  opencode = "oc",
  agy = "agy",
  pi = "pi",
  unknown = "?",
}

function M.truncate(text, max_len)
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

function M.format_age_short(epoch, now_ts)
  local ts = tonumber(epoch)
  if not ts or ts <= 0 or not now_ts or now_ts <= 0 then return "" end
  local diff = math.max(0, math.floor(now_ts - ts))
  if diff < 60 then return string.format("%ds", diff) end
  if diff < 3600 then return string.format("%dm", math.floor(diff / 60)) end
  if diff < 86400 then return string.format("%dh", math.floor(diff / 3600)) end
  return string.format("%dd", math.floor(diff / 86400))
end

local function field_matches(val, query_lower)
  return val ~= nil and tostring(val):lower():find(query_lower, 1, true) ~= nil
end

function M.build_search_haystack(pane)
  if type(pane) ~= "table" then return "" end
  local parts = {}
  local fields = {
    pane.harness,
    pane.session_label,
    pane.session_id,
    pane.block_label,
    pane.repo,
    pane.repo_slug,
    pane.branch,
    pane.ask,
    pane.reason,
    pane.state,
    pane.bucket,
    pane.url,
  }
  for i = 1, #fields do
    local v = fields[i]
    if v ~= nil and v ~= "" then
      parts[#parts + 1] = tostring(v)
    end
  end
  return table.concat(parts, "\0"):lower()
end

function M.pane_matches_search(pane, query_lower, haystack)
  if query_lower == "" then return true end
  if haystack ~= nil then
    return haystack:find(query_lower, 1, true) ~= nil
  end
  return field_matches(pane.harness, query_lower)
    or field_matches(pane.session_label, query_lower)
    or field_matches(pane.session_id, query_lower)
    or field_matches(pane.block_label, query_lower)
    or field_matches(pane.repo, query_lower)
    or field_matches(pane.repo_slug, query_lower)
    or field_matches(pane.branch, query_lower)
    or field_matches(pane.ask, query_lower)
    or field_matches(pane.reason, query_lower)
    or field_matches(pane.state, query_lower)
    or field_matches(pane.bucket, query_lower)
    or field_matches(pane.url, query_lower)
end

function M.is_alert_pane(pane)
  if type(pane) ~= "table" then return false end
  return pane.state == "limit_hit"
    or pane.state == "blocked"
    or pane.state == "error"
    or pane.can_choose == true
end

function M.filter_panes(panes, bucket_filter, search_query, repo_filter, harness_filter, hide_quiet, haystacks, alerts_only)
  local out = {}
  local q = tostring(search_query or ""):lower()
  local bf = bucket_filter or "all"
  local rf = repo_filter or "all"
  local hf = harness_filter or "all"
  local hq = hide_quiet == true and bf == "all"
  local ao = alerts_only == true
  for idx, pane in ipairs(panes or {}) do
    if (bf == "all" or pane.bucket == bf)
      and (not hq or pane.bucket ~= "quiet")
      and (not ao or M.is_alert_pane(pane))
      and (rf == "all" or tostring(pane.repo or "") == rf)
      and (hf == "all" or tostring(pane.harness or "") == hf)
      and M.pane_matches_search(pane, q, haystacks and haystacks[idx] or nil)
    then
      out[#out + 1] = { orig_idx = idx, pane = pane }
    end
  end
  return out
end

function M.collect_filter_values(panes, field)
  local seen = {}
  local vals = {}
  for _, pane in ipairs(panes or {}) do
    local v = pane[field]
    if type(v) == "string" and v ~= "" and not seen[v] then
      seen[v] = true
      vals[#vals + 1] = v
    end
  end
  table.sort(vals, function(a, b) return a:lower() < b:lower() end)
  local out = { "all" }
  for _, v in ipairs(vals) do
    out[#out + 1] = v
  end
  return out
end

function M.cycle_in_list(list, current)
  for i, name in ipairs(list) do
    if name == current then
      return list[(i % #list) + 1]
    end
  end
  return list[1]
end

function M.pane_key(pane)
  if type(pane) ~= "table" then return "" end
  return tostring(pane.session_id or "") .. ":" .. tostring(pane.block_id or "")
end

function M.pane_label(pane)
  if type(pane) ~= "table" then return "" end
  if pane.session_label and pane.session_label ~= "" then
    return tostring(pane.session_label)
  end
  return tostring(pane.session_id or "")
end

function M.sort_visible_items(items, sort_mode, pinned)
  local has_pinned = type(pinned) == "table" and next(pinned) ~= nil
  if sort_mode == "recent" then
    table.sort(items, function(a, b)
      if has_pinned then
        local pa = pinned[M.pane_key(a.pane)] == true
        local pb = pinned[M.pane_key(b.pane)] == true
        if pa ~= pb then return pa end
      end
      local ua = tonumber(a.pane.updated_epoch) or 0
      local ub = tonumber(b.pane.updated_epoch) or 0
      if ua ~= ub then return ua > ub end
      return a.orig_idx < b.orig_idx
    end)
  elseif sort_mode == "repo" then
    table.sort(items, function(a, b)
      local ra = tostring(a.pane.repo or ""):lower()
      local rb = tostring(b.pane.repo or ""):lower()
      if ra ~= rb then return ra < rb end
      if has_pinned then
        local pa = pinned[M.pane_key(a.pane)] == true
        local pb = pinned[M.pane_key(b.pane)] == true
        if pa ~= pb then return pa end
      end
      local ba = tostring(a.pane.branch or ""):lower()
      local bb = tostring(b.pane.branch or ""):lower()
      if ba ~= bb then return ba < bb end
      return a.orig_idx < b.orig_idx
    end)
  elseif has_pinned then
    table.sort(items, function(a, b)
      local pa = pinned[M.pane_key(a.pane)] == true
      local pb = pinned[M.pane_key(b.pane)] == true
      if pa ~= pb then return pa end
      return a.orig_idx < b.orig_idx
    end)
  end
  return items
end

function M.pane_reset_countdown(pane, now_ts)
  if type(pane) ~= "table" or not now_ts or now_ts <= 0 then return "", nil end
  local epoch = tonumber(pane.reset_epoch)
  if not epoch and type(pane.reset_at) == "string" and pane.reset_at ~= "" then
    epoch = triage.parse_iso_epoch(pane.reset_at)
  end
  if not epoch or epoch <= now_ts then return "", nil end
  local remaining = epoch - now_ts
  return triage.format_countdown(remaining), remaining
end

--- True when a formatted pane row stays identical for the rest of the current minute.
function M.row_is_minute_stable(pane, now_ts)
  if type(pane) ~= "table" or not now_ts or now_ts <= 0 then return false end
  local ts = tonumber(pane.updated_epoch)
  if ts and ts > 0 and (now_ts - ts) < 60 then
    return false
  end
  if pane.state == "limit_hit" then
    local _, remaining = M.pane_reset_countdown(pane, now_ts)
    if remaining and remaining < 60 then
      return false
    end
  end
  return true
end

function M.build_row_hints(pane, compact)
  local hints = {}
  if type(pane.choice) == "table" and type(pane.choice.options) == "table" and #pane.choice.options > 0 then
    hints[#hints + 1] = compact and "C" or string.format("choice:%d", #pane.choice.options)
  elseif pane.can_choose then
    hints[#hints + 1] = "C"
  end
  if pane.url_kind == "pr" and pane.pr_number then
    hints[#hints + 1] = string.format("PR#%d", pane.pr_number)
  elseif pane.url_kind == "ci" then
    hints[#hints + 1] = "CI"
  end
  if type(pane.background_tasks) == "table" and #pane.background_tasks > 0 then
    hints[#hints + 1] = string.format("bg:%d", #pane.background_tasks)
  end
  if pane.can_reply then
    hints[#hints + 1] = "R"
  end
  return #hints > 0 and (" [" .. table.concat(hints, " ") .. "]") or ""
end

function M.format_pane_row(pane, is_selected, width, now_ts, is_marked, is_pinned)
  local badge = (is_pinned and "★" or "") .. (is_marked and "*" or "")
  local cursor = (is_selected and ">" or " ") .. badge
  local harness = tostring(pane.harness or "unknown")
  local label = (pane.session_label and pane.session_label ~= "") and pane.session_label or tostring(pane.session_id or "")
  local detail = pane.ask or pane.reason or pane.state or ""
  if pane.state == "limit_hit" then
    local cd = M.pane_reset_countdown(pane, now_ts)
    if cd ~= "" then
      detail = "limit (" .. cd .. ")"
    end
  end
  local tag = triage.format_repo_tag(pane.repo, pane.branch)
  local age = M.format_age_short(pane.updated_epoch, now_ts)
  local age_str = age ~= "" and (" " .. age) or ""

  if width < 55 then
    local repo_part = (pane.repo and pane.repo ~= "") and (" " .. tostring(pane.repo)) or ""
    local wt_part = pane.is_worktree and "*" or ""
    local hint_str = M.build_row_hints(pane, true)
    return string.format("%s [%s] %s%s%s %s%s", cursor, harness, label, repo_part, wt_part, detail, hint_str)
  end

  if width >= 95 then
    local wt_tag = pane.is_worktree and " [wt]" or ""
    local hint_str = M.build_row_hints(pane, false)
    return string.format("%s [%s] %s (%s)%s%s %s%s", cursor, harness, label, tag, wt_tag, age_str, detail, hint_str)
  end

  local hint_str = M.build_row_hints(pane, true)
  return string.format("%s [%s] %s (%s)%s %s%s", cursor, harness, label, tag, age_str, detail, hint_str)
end

function M.plan_display_rows(visible, sort_mode, selected_idx, pinned)
  local plan = {}
  local last_group = nil
  local selected_row = 1
  local selected_pane = nil
  local mode = sort_mode or "attention"

  local repo_counts = {}
  if mode == "repo" then
    for _, item in ipairs(visible) do
      local rname = (item.pane.repo and item.pane.repo ~= "") and tostring(item.pane.repo) or "(no repo)"
      repo_counts[rname] = (repo_counts[rname] or 0) + 1
    end
  end

  for _, item in ipairs(visible) do
    local pane = item.pane
    local idx = item.orig_idx
    local is_pinned = (pinned and pinned[M.pane_key(pane)] == true) or false
    if mode == "attention" then
      local group_key = is_pinned and "__pinned__" or pane.bucket
      if group_key ~= last_group then
        last_group = group_key
        plan[#plan + 1] = {
          header = is_pinned and "PINNED" or (M.BUCKET_TITLES[pane.bucket] or tostring(pane.bucket)),
        }
      end
    elseif mode == "repo" then
      local rname = (pane.repo and pane.repo ~= "") and tostring(pane.repo) or "(no repo)"
      if rname ~= last_group then
        last_group = rname
        plan[#plan + 1] = { header = string.format("REPO: %s (%d)", rname, repo_counts[rname] or 1) }
      end
    end
    local is_sel = (idx == selected_idx)
    if is_sel then
      selected_pane = pane
    end
    plan[#plan + 1] = {
      pane = pane,
      pane_idx = idx,
      is_sel = is_sel,
      is_pinned = is_pinned,
    }
    if is_sel then
      selected_row = #plan
    end
  end

  return plan, selected_row, selected_pane
end

function M.build_display_rows(visible, sort_mode, selected_idx, marked, width, now_ts, pinned)
  local plan, selected_row, selected_pane = M.plan_display_rows(visible, sort_mode, selected_idx, pinned)
  local rows = {}
  for i = 1, #plan do
    local entry = plan[i]
    if entry.header then
      rows[i] = { text = entry.header }
    else
      local is_marked = (marked and marked[M.pane_key(entry.pane)] == true) or false
      rows[i] = {
        text = M.format_pane_row(entry.pane, entry.is_sel, width, now_ts, is_marked, entry.is_pinned),
        pane_idx = entry.pane_idx,
      }
    end
  end
  return rows, selected_row, selected_pane
end

--- Compute sticky viewport [start_row, end_row] so moving within the window does not jump.
function M.compute_viewport(total_rows, selected_row, avail, prev_scroll_top)
  if total_rows <= 0 or avail <= 0 then
    return 1, 0
  end
  if total_rows <= avail then
    return 1, total_rows
  end
  local max_start = total_rows - avail + 1
  local start_row = tonumber(prev_scroll_top) or 1
  if start_row < 1 then start_row = 1 end
  if start_row > max_start then start_row = max_start end
  local sel = math.max(1, math.min(total_rows, tonumber(selected_row) or 1))
  if sel < start_row then
    start_row = sel
  elseif sel > start_row + avail - 1 then
    start_row = sel - avail + 1
  end
  -- Keep the group header immediately above the selected row visible when scrolling up to row 2.
  if start_row == 2 and sel == 2 then
    start_row = 1
  end
  local end_row = math.min(total_rows, start_row + avail - 1)
  return start_row, end_row
end

function M.build_detail_lines(pane, now_ts)
  if type(pane) ~= "table" then return {} end
  local lines = {}
  local tag = triage.format_repo_tag(pane.repo, pane.branch)
  local wt_tag = pane.is_worktree and " [wt]" or ""
  lines[#lines + 1] = string.format(
    "DETAIL: %s | %s | %s%s",
    tostring(pane.session_id or ""),
    tostring(pane.block_id or ""),
    tag,
    wt_tag
  )
  local age = M.format_age_short(pane.updated_epoch, now_ts)
  local age_part = age ~= "" and (" age=" .. age) or ""
  local pid_part = pane.pid and (" pid=" .. tostring(pane.pid)) or ""
  lines[#lines + 1] = string.format(
    "  state=%s bucket=%s reason=%s%s%s reply=%s choose=%s",
    tostring(pane.state or ""),
    tostring(pane.bucket or ""),
    tostring(pane.reason or ""),
    age_part,
    pid_part,
    tostring(pane.can_reply == true),
    tostring(pane.can_choose == true)
  )
  if pane.reset_at and pane.reset_at ~= "" then
    local cd = M.pane_reset_countdown(pane, now_ts)
    local suffix = cd ~= "" and (" (in " .. cd .. ")") or ""
    lines[#lines + 1] = "  reset_at: " .. tostring(pane.reset_at) .. suffix
  end
  if pane.url and pane.url ~= "" then
    lines[#lines + 1] = "  url: " .. tostring(pane.url)
  end
  if pane.ask and pane.ask ~= "" then
    lines[#lines + 1] = "  ask: " .. tostring(pane.ask)
  end
  if pane.tail_preview and pane.tail_preview ~= "" then
    lines[#lines + 1] = "  tail: " .. tostring(pane.tail_preview)
  end
  if type(pane.choice) == "table" and type(pane.choice.options) == "table" then
    for _, opt in ipairs(pane.choice.options) do
      lines[#lines + 1] = string.format("    [%s] %s", tostring(opt.num or opt.n or "?"), tostring(opt.label or ""))
    end
  end
  if type(pane.background_tasks) == "table" and #pane.background_tasks > 0 then
    lines[#lines + 1] = "  bg: " .. table.concat(pane.background_tasks, ", ")
  end
  return lines
end

function M.build_choice_lines(target)
  if type(target) ~= "table" or type(target.choice) ~= "table" then return {} end
  local lines = {}
  local q = tostring(target.choice.question or "Choose an option:")
  lines[#lines + 1] = string.format("CHOOSE (%s): %s", tostring(target.label or ""), q)
  local opts = type(target.choice.options) == "table" and target.choice.options or {}
  for i, opt in ipairs(opts) do
    local num = opt.num or opt.n or i
    local suffix = opt.own and " (custom text)" or ""
    lines[#lines + 1] = string.format("  [%s] %s%s", tostring(num), tostring(opt.label or ""), suffix)
  end
  return lines
end

function M.build_template_lines(targets, templates)
  if type(targets) ~= "table" then return {} end
  local header
  if #targets > 1 then
    header = string.format("BATCH QUICK REPLY (%d panes):", #targets)
  elseif targets[1] then
    header = string.format("QUICK REPLY (%s):", tostring(targets[1].label or ""))
  else
    return {}
  end
  local lines = { header }
  for i, tpl in ipairs(templates or {}) do
    if i > 9 then break end
    lines[#lines + 1] = string.format("  [%d] %s", i, tostring(tpl))
  end
  return lines
end

function M.build_bucket_bar(counts, bucket_filter, panes, width)
  local items = {
    { key = "1", id = "needs_you", label = "NEEDS YOU", count = counts.needs_you or 0 },
    { key = "2", id = "working", label = "WORKING", count = counts.working or 0 },
    { key = "3", id = "quiet", label = "QUIET", count = counts.quiet or 0 },
  }
  local parts = {}
  for _, item in ipairs(items) do
    if bucket_filter == item.id then
      parts[#parts + 1] = string.format("*%s:%s %d*", item.key, item.label, item.count)
    else
      parts[#parts + 1] = string.format("[%s:%s %d]", item.key, item.label, item.count)
    end
  end
  local bar = table.concat(parts, " ")
  if type(panes) == "table" and #panes > 0 and (width == nil or width >= 85) then
    local hcounts = {}
    local horder = {}
    local repos = {}
    local repo_n = 0
    for _, p in ipairs(panes) do
      local h = tostring(p.harness or "unknown")
      if not hcounts[h] then
        hcounts[h] = 0
        horder[#horder + 1] = h
      end
      hcounts[h] = hcounts[h] + 1
      if type(p.repo) == "string" and p.repo ~= "" and not repos[p.repo] then
        repos[p.repo] = true
        repo_n = repo_n + 1
      end
    end
    table.sort(horder)
    local hparts = {}
    for _, h in ipairs(horder) do
      local short = M.SHORT_HARNESS[h] or h
      hparts[#hparts + 1] = string.format("%s:%d", short, hcounts[h])
    end
    if repo_n > 0 then
      hparts[#hparts + 1] = string.format("%dr", repo_n)
    end
    if #hparts > 0 then
      bar = bar .. " | " .. table.concat(hparts, " ")
    end
  end
  return bar
end

function M.build_tail_lines(pane, tail_lines, tail_err)
  if type(pane) ~= "table" then return {} end
  local tag = triage.format_repo_tag(pane.repo, pane.branch)
  local lines = {
    string.format("TAIL (%s | %s):", tostring(pane.session_label or pane.session_id or ""), tag),
  }
  if tail_err and tail_err ~= "" then
    lines[#lines + 1] = "  (!) " .. tostring(tail_err)
  elseif type(tail_lines) ~= "table" or #tail_lines == 0 then
    lines[#lines + 1] = "  (empty terminal output)"
  else
    for _, line in ipairs(tail_lines) do
      lines[#lines + 1] = "  " .. tostring(line)
    end
  end
  return lines
end

function M.build_quota_badge(counts, panes, now_ts)
  local limit_count = type(counts) == "table" and tonumber(counts.limit_hit) or nil
  local soonest = type(counts) == "table" and tonumber(counts.soonest_reset_epoch) or nil
  if limit_count == nil and type(panes) == "table" then
    limit_count = 0
    for _, p in ipairs(panes) do
      if p.state == "limit_hit" then
        limit_count = limit_count + 1
        local ep = tonumber(p.reset_epoch)
        if not ep and type(p.reset_at) == "string" and p.reset_at ~= "" then
          ep = triage.parse_iso_epoch(p.reset_at)
        end
        if ep and now_ts and ep > now_ts and (not soonest or ep < soonest) then
          soonest = ep
        end
      end
    end
  end
  if not limit_count or limit_count <= 0 then
    return nil
  end
  local cd = (soonest and now_ts and soonest > now_ts) and triage.format_countdown(soonest - now_ts) or ""
  if cd ~= "" then
    return string.format("[!%d limit %s]", limit_count, cd)
  end
  return string.format("[!%d limit]", limit_count)
end

function M.build_header_line(opts)
  local counts = opts.counts or { needs_you = 0, working = 0, quiet = 0 }
  local width = opts.width or 80
  local now_ts = opts.now_ts
  local status_parts = {}
  if opts.refreshing then
    status_parts[#status_parts + 1] = "↻"
  elseif opts.last_error then
    status_parts[#status_parts + 1] = "ERR"
  elseif opts.paused then
    status_parts[#status_parts + 1] = width < 55 and "PAUSED" or "PAUSED (p)"
  else
    local age = M.format_age_short(opts.last_refresh_at, now_ts)
    local ms_part = (width >= 55 and opts.last_refresh_ms) and string.format(" %dms", opts.last_refresh_ms) or ""
    local next_part = ""
    if (opts.refresh_interval or 1) > 1 and opts.countdown and opts.countdown > 0 then
      next_part = width < 55 and string.format("/%ds", opts.countdown) or string.format(" ↻%ds", opts.countdown)
    end
    status_parts[#status_parts + 1] = (age ~= "" and ("● " .. age) or "●") .. next_part .. ms_part
  end
  local quota_badge = M.build_quota_badge(counts, opts.panes, now_ts)
  if quota_badge then
    status_parts[#status_parts + 1] = quota_badge
  end
  if type(opts.health) == "table" then
    if opts.health.board_starved then
      status_parts[#status_parts + 1] = "[!board]"
    end
    if opts.health.plugin_unhealthy then
      status_parts[#status_parts + 1] = "[!plugin]"
    end
  end
  if (opts.bucket_filter or "all") ~= "all" then
    status_parts[#status_parts + 1] = "[" .. tostring(opts.bucket_filter) .. "]"
  elseif opts.hide_quiet then
    status_parts[#status_parts + 1] = "[focus]"
  end
  if opts.alerts_only then
    status_parts[#status_parts + 1] = "[!alerts]"
  end
  if (opts.repo_filter or "all") ~= "all" then
    status_parts[#status_parts + 1] = "[R:" .. tostring(opts.repo_filter) .. "]"
  end
  if (opts.harness_filter or "all") ~= "all" then
    local hf_name = tostring(opts.harness_filter)
    status_parts[#status_parts + 1] = "[H:" .. (M.SHORT_HARNESS[hf_name] or hf_name) .. "]"
  end
  if (opts.sort_mode or "attention") ~= "attention" then
    status_parts[#status_parts + 1] = "[sort:" .. tostring(opts.sort_mode) .. "]"
  end
  local pin_count = opts.pin_count or 0
  if pin_count > 0 then
    status_parts[#status_parts + 1] = string.format("[★%d]", pin_count)
  end
  local mark_count = opts.mark_count or 0
  if mark_count > 0 then
    status_parts[#status_parts + 1] = string.format("[%d marked]", mark_count)
  end
  if opts.search_active or (opts.search_query or "") ~= "" then
    local cursor = opts.search_active and "_" or ""
    status_parts[#status_parts + 1] = "[/" .. tostring(opts.search_query or "") .. cursor .. "]"
  end

  local header_base
  if width < 55 then
    header_base = string.format(
      "Rex Status %d! %d~ %d.",
      counts.needs_you or 0,
      counts.working or 0,
      counts.quiet or 0
    )
  else
    header_base = string.format(
      "Rex Status  %d needs you  %d working  %d quiet",
      counts.needs_you or 0,
      counts.working or 0,
      counts.quiet or 0
    )
  end
  return header_base .. "  " .. table.concat(status_parts, " ")
end

function M.build_help_lines()
  return {
    "KEYBINDINGS:",
    "  j/k, up/down   Move selection",
    "  [/], pgup/pgdn Page up / page down",
    "  1 / 2 / 3      Jump to needs_you / working / quiet",
    "  n / N          Jump to next / previous needs_you pane",
    "  f / tab        Cycle bucket filter (all/needs_you/working/quiet)",
    "  z / ! / 0      Focus (hide quiet) / alerts only / reset all filters",
    "  R / H          Cycle repo filter / harness filter",
    "  s              Cycle sort mode (attention/recent/repo)",
    "  P              Pin / unpin selected pane (floats to top)",
    "  x / V / X      Toggle mark / mark all visible / clear marks",
    "  /              Search panes (Esc clears, Enter keeps)",
    "  i / m          Inline reply to selected pane",
    "  t / T          Quick-reply preset (selected / batch marked or needs_you)",
    "  c / y / Y      Choice picker / approve #1 / batch approve #1",
    "  o              Jump / focus selected pane",
    "  u              Open PR / CI / repo URL (clipboard fallback)",
    "  v              Toggle live terminal tail preview drawer",
    "  d / enter      Toggle selected pane detail drawer",
    "  w              Copy selected session:block target ID",
    "  g / r          Refresh now",
    "  p              Pause / resume auto-refresh",
    "  home / G / end Jump to first / last pane",
    "  ?              Close help",
  }
end

return M
