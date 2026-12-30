-- Pure Lua 5.1 triage orchestration, live Rex RPC gathering, and TOCTOU-safe
-- reply/choice/focus/URL dispatch for rex-status.
-- Pure worktree/time/URL helpers live in rex_status.triage_worktree;
-- ask/limit/choice-prompt detection, classification, sorting, and away-delta
-- live in rex_status.triage_detect. All public M.* exports are preserved here.
local wt_mod = require("rex_status.triage_worktree")
local detect = require("rex_status.triage_detect")

local M = {}

-- Re-export worktree/time/URL constants & helpers.
M.DEFAULT_STALE_DAYS = wt_mod.DEFAULT_STALE_DAYS
M.DEFAULT_AWAY_MIN_SECONDS = wt_mod.DEFAULT_AWAY_MIN_SECONDS
M.MAX_RESET_IN_SECONDS = wt_mod.MAX_RESET_IN_SECONDS
M.clean = wt_mod.clean
M.plain = wt_mod.plain
M.now_epoch = wt_mod.now_epoch
M.parse_iso_epoch = wt_mod.parse_iso_epoch
M.format_age = wt_mod.format_age
M.format_countdown = wt_mod.format_countdown
M.parse_reset_in_seconds = wt_mod.parse_reset_in_seconds
M.parse_github_repo_slug = wt_mod.parse_github_repo_slug
M.is_safe_https_url = wt_mod.is_safe_https_url
M.extract_pr_ci_url = wt_mod.extract_pr_ci_url
M.normalize_harness = wt_mod.normalize_harness
M.resolve_worktree = wt_mod.resolve_worktree
M.format_repo_tag = wt_mod.format_repo_tag

-- Re-export detection/classification/away-delta helpers.
M.first_sentence = detect.first_sentence
M.is_yours = detect.is_yours
M.asks = detect.asks
M.is_limit_text = detect.is_limit_text
M.split_recap = detect.split_recap
M.detect_ask = detect.detect_ask
M.read_choice_prompt = detect.read_choice_prompt
M.same_prompt = detect.same_prompt
M.classify_pane = detect.classify_pane
M.sort_panes = detect.sort_panes
M.compute_away_delta = detect.compute_away_delta
M.snapshot_panes_index = detect.snapshot_panes_index

local clean = wt_mod.clean
local plain = wt_mod.plain
local now_epoch = wt_mod.now_epoch
local format_utc_iso = wt_mod.format_utc_iso
local is_safe_https_url = wt_mod.is_safe_https_url

local INTERACTIVE_SHELLS = { sh = true, bash = true, zsh = true, fish = true, dash = true }
local PROC_HARNESS_FIELDS = { "script", "argv0", "invoked_path", "name", "path" }
local OPEN_URL_METHODS = { "ui.open_url", "system.open_url" }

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
      for i = 1, #PROC_HARNESS_FIELDS do
        local h = M.normalize_harness(node[PROC_HARNESS_FIELDS[i]])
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

local function inspect_triage_pane(rex_api, sess, blk, sid, include_all, now, stale_seconds, wt_cache, wt_config_cache, attached_sessions, tail_cache)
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

  local wt = M.resolve_worktree(cwd or "", wt_cache, wt_config_cache)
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
    state.wt_config_cache = {}
    state.wt_cache_at = now
  elseif type(state.wt_config_cache) ~= "table" then
    state.wt_config_cache = {}
  end
  if type(state.tail_cache) ~= "table" then
    state.tail_cache = {}
  end
  local active_sids = {}
  local active_pane_keys = {}
  local wt_cache = state.wt_cache
  local wt_config_cache = state.wt_config_cache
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
          active_pane_keys[tostring(sid) .. "|" .. tostring(blk.block_id)] = true
          local pane = inspect_triage_pane(
            rex_api, sess, blk, sid, include_all, now, stale_seconds, wt_cache, wt_config_cache, state.attached_sessions, tail_cache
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
  if type(state.tail_cache) == "table" then
    for key in pairs(state.tail_cache) do
      if not active_pane_keys[key] then
        state.tail_cache[key] = nil
      end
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
  local attached = {}
  local status = terminal_call(rex_api, sid, bid, "program_status", {}, attached)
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
    local proc = terminal_call(rex_api, sid, bid, "process", {}, attached)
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
  local attached = {}
  local status = terminal_call(rex_api, sid, bid, "program_status", {}, attached)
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

  local fmt = terminal_call(rex_api, sid, bid, "format", { trim = true }, attached)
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
  local rev = {}
  local pos = #tail
  if pos >= 1 and tail:byte(pos) == 10 then
    pos = pos - 1
  end
  while pos >= 1 and #rev < limit do
    local prev_nl = pos
    while prev_nl >= 1 and tail:byte(prev_nl) ~= 10 do
      prev_nl = prev_nl - 1
    end
    local seg_end = pos
    if seg_end > prev_nl and tail:byte(seg_end) == 13 then
      seg_end = seg_end - 1
    end
    if seg_end > prev_nl then
      local cr = seg_end
      while cr > prev_nl and tail:byte(cr) ~= 13 do
        cr = cr - 1
      end
      local seg_start = cr > prev_nl and (cr + 1) or (prev_nl + 1)
      if seg_start <= seg_end then
        local cleaned = plain(tail:sub(seg_start, seg_end)):gsub("%s+$", "")
        if cleaned ~= "" then
          rev[#rev + 1] = cleaned
        end
      end
    end
    pos = prev_nl - 1
  end
  local out = {}
  for i = #rev, 1, -1 do
    out[#out + 1] = rev[i]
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
    for i = 1, #OPEN_URL_METHODS do
      local ok_r, err_r = rex_api.call(OPEN_URL_METHODS[i], { url = url })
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
