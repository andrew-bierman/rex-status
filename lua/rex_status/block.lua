-- Rex 1.1+ Lua block integration for rex-status (loaded via rex.plugin).
-- Gracefully degrades on Rex < 1.1 where rex.block_type is unavailable.
local triage = require("rex_status.triage")

local M = {}
M.FLAVOR = "andrew-bierman.rex-status.triage"

local FILTER_CYCLE = { "all", "needs_you", "working", "quiet" }
local SORT_CYCLE = { "attention", "recent", "repo" }
local BUCKET_TITLES = { needs_you = "NEEDS YOU", working = "WORKING", quiet = "QUIET" }
local BUCKET_BY_KEY = { ["1"] = "needs_you", ["2"] = "working", ["3"] = "quiet" }
local DEFAULT_QUICK_REPLIES = {
  "Continue",
  "Yes, proceed",
  "Run tests",
  "Commit & push",
  "Status?",
}
local SHORT_HARNESS = {
  ["claude-code"] = "cc",
  codex = "cx",
  opencode = "oc",
  agy = "agy",
  pi = "pi",
  unknown = "?",
}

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

local function format_age_short(epoch, now_ts)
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

local function build_search_haystack(pane)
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

local function pane_matches_search(pane, query_lower, haystack)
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

local function filter_panes(panes, bucket_filter, search_query, repo_filter, harness_filter, hide_quiet, haystacks)
  local out = {}
  local q = tostring(search_query or ""):lower()
  local bf = bucket_filter or "all"
  local rf = repo_filter or "all"
  local hf = harness_filter or "all"
  local hq = hide_quiet == true and bf == "all"
  for idx, pane in ipairs(panes or {}) do
    if (bf == "all" or pane.bucket == bf)
      and (not hq or pane.bucket ~= "quiet")
      and (rf == "all" or tostring(pane.repo or "") == rf)
      and (hf == "all" or tostring(pane.harness or "") == hf)
      and pane_matches_search(pane, q, haystacks and haystacks[idx] or nil)
    then
      out[#out + 1] = { orig_idx = idx, pane = pane }
    end
  end
  return out
end

local function collect_filter_values(panes, field)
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

local function cycle_in_list(list, current)
  for i, name in ipairs(list) do
    if name == current then
      return list[(i % #list) + 1]
    end
  end
  return list[1]
end

local function pane_key(pane)
  if type(pane) ~= "table" then return "" end
  return tostring(pane.session_id or "") .. ":" .. tostring(pane.block_id or "")
end

local function sort_visible_items(items, sort_mode, pinned)
  local has_pinned = type(pinned) == "table" and next(pinned) ~= nil
  if sort_mode == "recent" then
    table.sort(items, function(a, b)
      if has_pinned then
        local pa = pinned[pane_key(a.pane)] == true
        local pb = pinned[pane_key(b.pane)] == true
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
        local pa = pinned[pane_key(a.pane)] == true
        local pb = pinned[pane_key(b.pane)] == true
        if pa ~= pb then return pa end
      end
      local ba = tostring(a.pane.branch or ""):lower()
      local bb = tostring(b.pane.branch or ""):lower()
      if ba ~= bb then return ba < bb end
      return a.orig_idx < b.orig_idx
    end)
  elseif has_pinned then
    table.sort(items, function(a, b)
      local pa = pinned[pane_key(a.pane)] == true
      local pb = pinned[pane_key(b.pane)] == true
      if pa ~= pb then return pa end
      return a.orig_idx < b.orig_idx
    end)
  end
  return items
end

local function pane_reset_countdown(pane, now_ts)
  if type(pane) ~= "table" or not now_ts or now_ts <= 0 then return "" end
  local epoch = tonumber(pane.reset_epoch)
  if not epoch and type(pane.reset_at) == "string" and pane.reset_at ~= "" then
    epoch = triage.parse_iso_epoch(pane.reset_at)
  end
  if not epoch or epoch <= now_ts then return "" end
  return triage.format_countdown(epoch - now_ts)
end

local function build_row_hints(pane, compact)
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

local function format_pane_row(pane, is_selected, width, now_ts, is_marked, is_pinned)
  local badge = (is_pinned and "★" or "") .. (is_marked and "*" or "")
  local cursor = (is_selected and ">" or " ") .. badge
  local harness = tostring(pane.harness or "unknown")
  local label = (pane.session_label and pane.session_label ~= "") and pane.session_label or tostring(pane.session_id or "")
  local detail = pane.ask or pane.reason or pane.state or ""
  if pane.state == "limit_hit" then
    local cd = pane_reset_countdown(pane, now_ts)
    if cd ~= "" then
      detail = "limit (" .. cd .. ")"
    end
  end
  local tag = triage.format_repo_tag(pane.repo, pane.branch)
  local age = format_age_short(pane.updated_epoch, now_ts)
  local age_str = age ~= "" and (" " .. age) or ""

  if width < 55 then
    local repo_part = (pane.repo and pane.repo ~= "") and (" " .. tostring(pane.repo)) or ""
    local wt_part = pane.is_worktree and "*" or ""
    local hint_str = build_row_hints(pane, true)
    return string.format("%s [%s] %s%s%s %s%s", cursor, harness, label, repo_part, wt_part, detail, hint_str)
  end

  if width >= 95 then
    local wt_tag = pane.is_worktree and " [wt]" or ""
    local hint_str = build_row_hints(pane, false)
    return string.format("%s [%s] %s (%s)%s%s %s%s", cursor, harness, label, tag, wt_tag, age_str, detail, hint_str)
  end

  local hint_str = build_row_hints(pane, true)
  return string.format("%s [%s] %s (%s)%s %s%s", cursor, harness, label, tag, age_str, detail, hint_str)
end

local function plan_display_rows(visible, sort_mode, selected_idx, pinned)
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
    local is_pinned = (pinned and pinned[pane_key(pane)] == true) or false
    if mode == "attention" then
      local group_key = is_pinned and "__pinned__" or pane.bucket
      if group_key ~= last_group then
        last_group = group_key
        plan[#plan + 1] = {
          header = is_pinned and "PINNED" or (BUCKET_TITLES[pane.bucket] or tostring(pane.bucket)),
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

local function build_display_rows(visible, sort_mode, selected_idx, marked, width, now_ts, pinned)
  local plan, selected_row, selected_pane = plan_display_rows(visible, sort_mode, selected_idx, pinned)
  local rows = {}
  for i = 1, #plan do
    local entry = plan[i]
    if entry.header then
      rows[i] = { text = entry.header }
    else
      local is_marked = (marked and marked[pane_key(entry.pane)] == true) or false
      rows[i] = {
        text = format_pane_row(entry.pane, entry.is_sel, width, now_ts, is_marked, entry.is_pinned),
        pane_idx = entry.pane_idx,
      }
    end
  end
  return rows, selected_row, selected_pane
end

local function build_detail_lines(pane, now_ts)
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
  local age = format_age_short(pane.updated_epoch, now_ts)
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
    local cd = pane_reset_countdown(pane, now_ts)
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
      lines[#lines + 1] = string.format("    [%s] %s", tostring(opt.num or "?"), tostring(opt.label or ""))
    end
  end
  if type(pane.background_tasks) == "table" and #pane.background_tasks > 0 then
    lines[#lines + 1] = "  bg: " .. table.concat(pane.background_tasks, ", ")
  end
  return lines
end

local function pane_label(pane)
  if type(pane) ~= "table" then return "" end
  if pane.session_label and pane.session_label ~= "" then
    return tostring(pane.session_label)
  end
  return tostring(pane.session_id or "")
end

local function build_choice_lines(target)
  if type(target) ~= "table" or type(target.choice) ~= "table" then return {} end
  local lines = {}
  local q = tostring(target.choice.question or "Choose an option:")
  lines[#lines + 1] = string.format("CHOOSE (%s): %s", tostring(target.label or ""), q)
  local opts = type(target.choice.options) == "table" and target.choice.options or {}
  for i, opt in ipairs(opts) do
    local num = opt.num or i
    local suffix = opt.own and " (custom text)" or ""
    lines[#lines + 1] = string.format("  [%s] %s%s", tostring(num), tostring(opt.label or ""), suffix)
  end
  return lines
end

local function build_template_lines(targets, templates)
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

local function build_bucket_bar(counts, bucket_filter, panes, width)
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
      local short = SHORT_HARNESS[h] or h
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

local function build_tail_lines(pane, tail_lines, tail_err)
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

local function build_quota_badge(counts, panes, now_ts)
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

local function build_header_line(opts)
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
    local age = format_age_short(opts.last_refresh_at, now_ts)
    local ms_part = (width >= 55 and opts.last_refresh_ms) and string.format(" %dms", opts.last_refresh_ms) or ""
    local next_part = ""
    if (opts.refresh_interval or 1) > 1 and opts.countdown and opts.countdown > 0 then
      next_part = width < 55 and string.format("/%ds", opts.countdown) or string.format(" ↻%ds", opts.countdown)
    end
    status_parts[#status_parts + 1] = (age ~= "" and ("● " .. age) or "●") .. next_part .. ms_part
  end
  local quota_badge = build_quota_badge(counts, opts.panes, now_ts)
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
  if (opts.repo_filter or "all") ~= "all" then
    status_parts[#status_parts + 1] = "[R:" .. tostring(opts.repo_filter) .. "]"
  end
  if (opts.harness_filter or "all") ~= "all" then
    local hf_name = tostring(opts.harness_filter)
    status_parts[#status_parts + 1] = "[H:" .. (SHORT_HARNESS[hf_name] or hf_name) .. "]"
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

local function build_help_lines()
  return {
    "KEYBINDINGS:",
    "  j/k, up/down   Move selection",
    "  1 / 2 / 3      Jump to needs_you / working / quiet",
    "  n / N          Jump to next / previous needs_you pane",
    "  f / tab        Cycle bucket filter (all/needs_you/working/quiet)",
    "  z              Toggle focus mode (hide quiet panes)",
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
      hs[i] = build_search_haystack(panes[i])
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
      and cache.sq == sq
      and cache.sm == sm
    then
      return cache.visible
    end
    local haystacks = sq ~= "" and ensure_search_haystacks(self, panes, snap_seq) or nil
    local visible = filter_panes(panes, bf, sq, rf, hf, hq, haystacks)
    sort_visible_items(visible, sm, self.pinned)
    self._visible_cache = {
      snap_seq = snap_seq,
      pin_seq = pin_seq,
      bf = bf,
      rf = rf,
      hf = hf,
      hq = hq,
      sq = sq,
      sm = sm,
      visible = visible,
    }
    return visible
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
    local plan, selected_row, selected_pane = plan_display_rows(visible, sm, sel, self.pinned)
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
    local bar = build_bucket_bar(counts, bf, panes, width)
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

  local function clamp_selection(self)
    local visible = current_visible(self)
    local count = #visible
    if count == 0 then
      self.selected = 0
      return visible
    end
    local cur = self.selected or 0
    for _, item in ipairs(visible) do
      if item.orig_idx == cur then
        return visible
      end
    end
    self.selected = visible[1].orig_idx
    return visible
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
      self.last_error = nil
      self.last_refresh_at = triage.now_epoch(rex_api)
      self.last_refresh_ms = elapsed_ms
      clamp_selection(self)
    else
      self.last_error = "Unable to query Rex sessions"
    end
  end

  local function ensure_tail_lines(self, pane, now_ts)
    if type(pane) ~= "table" then return nil, "no pane selected" end
    self._tail_cache = self._tail_cache or {}
    local k = pane_key(pane)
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
    self.bucket_filter = "all"
    self.repo_filter = "all"
    self.harness_filter = "all"
    self.hide_quiet = false
    self.sort_mode = "attention"
    self.marked = {}
    self.pinned = {}
    self._snapshot_seq = 0
    self._pin_seq = 0
    self._mark_seq = 0
    self._visible_cache = nil
    self._plan_cache = nil
    self._bucket_bar_cache = nil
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
      label = pane_label(pane),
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
      local key = pane_key(pane)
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
        if (tonumber(opt.num) or i) == n then
          chosen_opt = opt
          break
        end
      end
      if not chosen_opt then
        set_notice(self, string.format("Choice #%d unavailable", n), true)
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

    local visible = current_visible(self)
    local vcount = #visible
    local pos = 0
    for i, item in ipairs(visible) do
      if item.orig_idx == self.selected then
        pos = i
        break
      end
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
      elseif (self.bucket_filter or "all") ~= "all"
        or (self.repo_filter or "all") ~= "all"
        or (self.harness_filter or "all") ~= "all"
        or self.hide_quiet
        or (self.search_query or "") ~= ""
      then
        self.bucket_filter = "all"
        self.repo_filter = "all"
        self.harness_filter = "all"
        self.hide_quiet = false
        self.search_query = ""
        clamp_selection(self)
      end
    elseif (key == "j" or key == "down") and vcount > 0 then
      local next_pos = math.min(vcount, math.max(1, pos) + 1)
      self.selected = visible[next_pos].orig_idx
    elseif (key == "k" or key == "up") and vcount > 0 then
      local prev_pos = math.max(1, (pos > 0 and pos or 1) - 1)
      self.selected = visible[prev_pos].orig_idx
    elseif key == "home" and vcount > 0 then
      self.selected = visible[1].orig_idx
    elseif (key == "end" or key == "G") and vcount > 0 then
      self.selected = visible[vcount].orig_idx
    elseif BUCKET_BY_KEY[key] then
      local target_bucket = BUCKET_BY_KEY[key]
      if (self.bucket_filter or "all") ~= "all" and self.bucket_filter ~= target_bucket then
        self.bucket_filter = target_bucket
      end
      local panes = (self.snapshot and self.snapshot.panes) or {}
      for idx, pane in ipairs(panes) do
        if pane.bucket == target_bucket then
          self.selected = idx
          break
        end
      end
      clamp_selection(self)
    elseif key == "f" or key == "tab" then
      self.bucket_filter = cycle_in_list(FILTER_CYCLE, self.bucket_filter or "all")
      clamp_selection(self)
    elseif key == "z" then
      self.hide_quiet = not self.hide_quiet
      clamp_selection(self)
      set_notice(self, self.hide_quiet and "Focus mode: quiet panes hidden" or "Focus mode off", false)
    elseif key == "R" then
      local panes = (self.snapshot and self.snapshot.panes) or {}
      local repos = collect_filter_values(panes, "repo")
      self.repo_filter = cycle_in_list(repos, self.repo_filter or "all")
      clamp_selection(self)
    elseif key == "H" then
      local panes = (self.snapshot and self.snapshot.panes) or {}
      local harnesses = collect_filter_values(panes, "harness")
      self.harness_filter = cycle_in_list(harnesses, self.harness_filter or "all")
      clamp_selection(self)
    elseif key == "P" then
      local pane = selected_pane_info(self)
      if pane then
        local k = pane_key(pane)
        self.pinned = self.pinned or {}
        if self.pinned[k] then
          self.pinned[k] = nil
          set_notice(self, "Unpinned " .. pane_label(pane), false)
        else
          self.pinned[k] = true
          set_notice(self, "Pinned " .. pane_label(pane), false)
        end
        self._pin_seq = (self._pin_seq or 0) + 1
        clamp_selection(self)
      end
    elseif key == "s" then
      self.sort_mode = cycle_in_list(SORT_CYCLE, self.sort_mode or "attention")
      clamp_selection(self)
    elseif key == "x" then
      local pane = selected_pane_info(self)
      if pane then
        local k = pane_key(pane)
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
        if not self.marked[pane_key(item.pane)] then
          all_marked = false
          break
        end
      end
      for _, item in ipairs(visible) do
        self.marked[pane_key(item.pane)] = not all_marked and true or nil
      end
      self._mark_seq = (self._mark_seq or 0) + 1
    elseif key == "X" then
      self.marked = {}
      self._mark_seq = (self._mark_seq or 0) + 1
    elseif key == "n" then
      local panes = (self.snapshot and self.snapshot.panes) or {}
      local cur = self.selected or 0
      local first_match, next_match = nil, nil
      for idx, pane in ipairs(panes) do
        if pane.bucket == "needs_you" then
          if not first_match then first_match = idx end
          if idx > cur and not next_match then next_match = idx end
        end
      end
      local target_idx = next_match or first_match
      if not target_idx then
        set_notice(self, "No panes need you", false)
      else
        if (self.bucket_filter or "all") ~= "all" and self.bucket_filter ~= "needs_you" then
          self.bucket_filter = "needs_you"
        end
        self.selected = target_idx
        clamp_selection(self)
      end
    elseif key == "N" then
      local panes = (self.snapshot and self.snapshot.panes) or {}
      local cur = self.selected or 0
      local last_match, prev_match = nil, nil
      for idx = #panes, 1, -1 do
        if panes[idx].bucket == "needs_you" then
          if not last_match then last_match = idx end
          if idx < cur and not prev_match then prev_match = idx end
        end
      end
      local target_idx = prev_match or last_match
      if not target_idx then
        set_notice(self, "No panes need you", false)
      else
        if (self.bucket_filter or "all") ~= "all" and self.bucket_filter ~= "needs_you" then
          self.bucket_filter = "needs_you"
        end
        self.selected = target_idx
        clamp_selection(self)
      end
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
        self.reply_target = {
          session_id = pane.session_id,
          block_id = pane.block_id,
          label = pane_label(pane),
          pid = pane.pid,
          state = pane.state,
          updated_at = pane.updated_at,
        }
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
        local num = tonumber(first_opt and first_opt.num) or 1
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
          set_notice(self, string.format("Approved #%d on %s", num, pane_label(pane)), false)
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
          local num = tonumber(first_opt and first_opt.num) or 1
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
              self.marked[pane_key(pane)] = nil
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
          label = pane_label(pane),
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
          set_notice(self, "Focused " .. pane_label(pane), false)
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
            if type(rex_api.set_clipboard) == "function" then
              pcall(rex_api.set_clipboard, url)
            elseif type(rex_api.clipboard_set) == "function" then
              pcall(rex_api.clipboard_set, url)
            end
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
        local target = pane_key(pane)
        if type(rex_api.set_clipboard) == "function" then
          pcall(rex_api.set_clipboard, target)
        elseif type(rex_api.clipboard_set) == "function" then
          pcall(rex_api.clipboard_set, target)
        end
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
    local header = build_header_line({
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
      repo_filter = self.repo_filter,
      harness_filter = self.harness_filter,
      sort_mode = self.sort_mode,
      pin_count = pin_count,
      mark_count = mark_count,
      search_active = self.search_active,
      search_query = self.search_query,
    })
    screen:print(2, y, truncate(header, width - 3))
    y = y + 1

    if width >= 68 and height >= 8 and ((counts.total or 0) > 0 or (self.bucket_filter or "all") ~= "all") then
      screen:print(2, y, truncate(current_bucket_bar(self, counts, snap.panes, width), width - 3))
      y = y + 1
    end

    if snap.away_note and snap.away_note.text then
      screen:print(
        2,
        y,
        truncate("While away (" .. (snap.away_note.away_for or "") .. "): " .. snap.away_note.text, width - 3)
      )
      y = y + 1
    end
    y = y + 1

    if self.show_help then
      for _, line in ipairs(build_help_lines()) do
        if y >= height then break end
        screen:print(2, y, truncate(line, width - 3))
        y = y + 1
      end
      screen:print(2, height, truncate("? close help  esc back", width - 3))
      return
    end

    local visible = current_visible(self)
    local plan, selected_row, selected_pane = current_plan(self, visible)

    local overlay_lines = {}
    if self.choice_active and self.choice_target then
      overlay_lines = build_choice_lines(self.choice_target)
    elseif self.template_active and self.template_targets then
      overlay_lines = build_template_lines(self.template_targets, quick_replies)
    elseif self.show_tail and selected_pane then
      local tail_lines, tail_err = ensure_tail_lines(self, selected_pane, now_ts)
      overlay_lines = build_tail_lines(selected_pane, tail_lines, tail_err)
    elseif self.show_detail and selected_pane then
      overlay_lines = build_detail_lines(selected_pane, now_ts)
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

    local scroll_tag = ""
    if #plan == 0 then
      if y < height then
        local has_filter = (self.bucket_filter or "all") ~= "all"
          or (self.repo_filter or "all") ~= "all"
          or (self.harness_filter or "all") ~= "all"
          or self.hide_quiet
          or (self.search_query or "") ~= ""
        local empty_msg = has_filter
          and "No matching agent panes."
          or "No active agent panes."
        screen:print(2, y, truncate(empty_msg, width - 3))
      end
    else
      local start_row = 1
      if #plan > avail and selected_row > avail then
        start_row = selected_row - avail + 1
      end
      local end_row = math.min(#plan, start_row + avail - 1)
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
          local is_marked = (marked and marked[pane_key(entry.pane)] == true) or false
          line_text = format_pane_row(entry.pane, entry.is_sel, width, now_ts, is_marked, entry.is_pinned)
        end
        screen:print(2, y, truncate(line_text, width - 3))
        y = y + 1
      end
    end

    if overlay_reserved > 0 then
      for i = 1, overlay_reserved do
        if y >= height - notice_reserved then break end
        screen:print(2, y, truncate(overlay_lines[i], width - 3))
        y = y + 1
      end
    end

    if notice_reserved > 0 and y < height then
      screen:print(2, height - 1, truncate(notice_line, width - 3))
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
      footer = scroll_tag .. "j/k n/N z v i/t/c/y o/u ? help"
    else
      footer = scroll_tag .. "j/k n/N 1-3/f/z R/H P s x i/t/c/y Y/T o/u v/d/w ? help"
    end
    screen:print(2, height, truncate(footer, width - 3))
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
  format_pane_row = format_pane_row,
  plan_display_rows = plan_display_rows,
  build_display_rows = build_display_rows,
  build_bucket_bar = build_bucket_bar,
  build_header_line = build_header_line,
  build_quota_badge = build_quota_badge,
  build_search_haystack = build_search_haystack,
  build_detail_lines = build_detail_lines,
  build_tail_lines = build_tail_lines,
  sort_visible_items = sort_visible_items,
  filter_panes = filter_panes,
  collect_filter_values = collect_filter_values,
}

-- Auto-register when loaded directly as a Rex 1.1+ rex.plugin module.
if type(_G.rex) == "table" and type(_G.rex.block_type) == "function" then
  M.register(_G.rex, type(_G.rex.settings) == "table" and _G.rex.settings or {})
end

return M