local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local adapters = require("super_harness.adapters")
local git = require("super_harness.context.git")
local context = require("super_harness.context")
local sync = require("super_harness.sync")
local review = require("super_harness.review")
local window = require("super_harness.ui.window")

local nvim_term = require("super_harness.backends.nvim_term")
local tmux = require("super_harness.backends.tmux")
local zellij = require("super_harness.backends.zellij")

local M = {}

local BACKENDS = {
  nvim_term = nvim_term,
  tmux = tmux,
  zellij = zellij,
}

local function get_backend(name)
  return BACKENDS[name or config.options.backend or "nvim_term"] or nvim_term
end

--- Spawn a new agent session
---@param adapter_name? string
---@param opts? table
---@return SuperHarnessSession|nil, string|nil
function M.spawn(adapter_name, opts)
  opts = opts or {}
  local adapter = adapter_name and adapters.get(adapter_name, true) or adapters.resolve_default()
  if not adapter then
    return nil, "No agent adapter resolved"
  end
  if not adapters.is_installed(adapter) then
    local err = string.format("Agent binary '%s' (%s) is not installed on $PATH", adapter.bin, adapter.label)
    log.error(err)
    return nil, err
  end

  -- Track current code window before opening harness
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  if log.is_code_buffer(cur_buf) then
    state.last_code_win = cur_win
    sync.capture_ref_file(cur_buf, { preserve_disabled = true })
  elseif not state.get_ref_file({ include_disabled = true }) then
    sync.capture_ref_file(nil, { preserve_disabled = true })
  end

  local cwd = opts.cwd
  if not cwd or cwd == "" then
    cwd = config.options.session.start_in_project_root and git.project_root() or vim.fn.getcwd()
  end
  opts.cwd = cwd

  local backend_name = opts.backend or (opts.layout == "detached" and "tmux" or config.options.backend)
  local backend = get_backend(backend_name)
  return backend.spawn(adapter, opts)
end

--- Normalize layout alias strings ("side"|"sidebar"|"left"|"right"|"float"|"bottom"|"tab"|...)
---@param layout? string
---@param drawer_position? string
---@return string|nil norm_layout, string|nil norm_drawer_pos
function M.normalize_layout(layout, drawer_position)
  if not layout or layout == "" then
    return nil, drawer_position
  end
  local l = tostring(layout):lower()
  if l == "side" or l == "sidebar" or l == "vertical" or l == "drawer" then
    return "drawer", drawer_position
  elseif l == "left" then
    return "drawer", "left"
  elseif l == "right" then
    return "drawer", "right"
  elseif l == "horizontal" or l == "bottom" then
    return "bottom", drawer_position
  elseif l == "float" or l == "floating" then
    return "float", drawer_position
  elseif l == "tab" or l == "background" or l == "detached" then
    return l, drawer_position
  end
  return l, drawer_position
end

local function docked_fallback(sess)
  if sess and sess.docked_layout and sess.docked_layout ~= "float" and sess.docked_layout ~= "background" and sess.docked_layout ~= "detached" then
    return sess.docked_layout
  end
  local cfg_layout = config.options.ui.layout or "drawer"
  if cfg_layout ~= "float" and cfg_layout ~= "background" and cfg_layout ~= "detached" then
    return cfg_layout
  end
  return "drawer"
end

--- Show an existing session
---@param id? string
---@param layout? string
---@param opts? { drawer_position?: string }
---@return boolean
function M.show(id, layout, opts)
  opts = opts or {}
  local sess = id and state.get(id) or state.get_active()
  if not sess then
    return false
  end
  state.set_active(sess.id)
  if sess.backend ~= "nvim_term" or not sess.bufnr or not vim.api.nvim_buf_is_valid(sess.bufnr) then
    return true
  end

  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  if log.is_code_buffer(cur_buf) then
    state.last_code_win = cur_win
    sync.capture_ref_file(cur_buf, { preserve_disabled = true })
  elseif not state.get_ref_file({ include_disabled = true }) then
    sync.capture_ref_file(nil, { preserve_disabled = true })
  end

  local norm_layout, norm_pos = M.normalize_layout(layout, opts.drawer_position)
  local prev_layout = sess.layout
  local prev_pos = sess.drawer_position or (config.options.ui.drawer or {}).position or "right"
  local target_layout = norm_layout or (sess.layout ~= "background" and sess.layout) or config.options.ui.layout or "drawer"
  local target_pos = norm_pos or prev_pos

  local title = window.build_title(sess)
  if window.is_visible(sess) then
    local layout_changed = norm_layout ~= nil and norm_layout ~= prev_layout
    local pos_changed = norm_pos ~= nil and target_layout == "drawer" and norm_pos ~= prev_pos
    if layout_changed or pos_changed then
      pcall(vim.cmd, "stopinsert")
      window.hide(sess)
      sess.layout = target_layout
      sess.drawer_position = target_pos
      if target_layout ~= "float" and target_layout ~= "background" and target_layout ~= "detached" then
        sess.docked_layout = target_layout
      end
      sess.winid = window.open(sess.bufnr, target_layout, title, { drawer_position = target_pos })
    else
      vim.api.nvim_set_current_win(sess.winid)
    end
  else
    sess.layout = target_layout
    sess.drawer_position = target_pos
    if target_layout ~= "float" and target_layout ~= "background" and target_layout ~= "detached" then
      sess.docked_layout = target_layout
    end
    sess.winid = window.open(sess.bufnr, target_layout, title, { drawer_position = target_pos })
  end
  window.update_chrome(sess)

  if config.options.ui.nvim_prompt and sess.state ~= "exited" then
    local ok_in, input_ui = pcall(require, "super_harness.ui.input")
    if ok_in and input_ui.open then
      input_ui.open()
      return true
    end
  end

  if sess.winid and vim.api.nvim_win_is_valid(sess.winid) and config.options.ui.auto_insert and sess.state ~= "exited" then
    vim.cmd("startinsert")
  end
  return true
end

function M.hide(id)
  local sess = id and state.get(id) or state.get_active()
  return window.hide(sess)
end

function M.zoom(id)
  local sess = id and state.get(id) or state.get_active()
  if not sess then
    return false
  end
  if not window.is_visible(sess) then
    M.show(sess.id)
  end
  return window.zoom(sess)
end

--- Move or switch the active/target harness window to another layout/position.
--- Supports: "toggle" (Float <-> Side/Docked), "cycle", "side"|"sidebar"|"drawer", "right", "left", "float", "bottom", "tab", "background".
---@param target? string
---@param id? string
---@return boolean, SuperHarnessSession|nil
function M.set_layout(target, id)
  local sess = id and state.get(id) or state.get_active()
  local arg = target and tostring(target):lower() or "toggle"

  if not sess or sess.state == "exited" then
    local norm_l, norm_p = M.normalize_layout(arg)
    if not norm_l or arg == "toggle" or arg == "cycle" then
      norm_l = config.options.ui.layout or "drawer"
    end
    local s = M.spawn(nil, { layout = norm_l, drawer_position = norm_p })
    return s ~= nil, s
  end

  local cur_layout = sess.layout or config.options.ui.layout or "drawer"
  local cur_pos = sess.drawer_position or (config.options.ui.drawer or {}).position or "right"
  local target_layout, target_pos

  if arg == "toggle" or arg == "" then
    if cur_layout == "float" then
      target_layout = docked_fallback(sess)
      target_pos = cur_pos
    else
      target_layout = "float"
      target_pos = cur_pos
    end
  elseif arg == "cycle" then
    if cur_layout == "drawer" and cur_pos == "right" then
      target_layout, target_pos = "bottom", cur_pos
    elseif cur_layout == "bottom" then
      target_layout, target_pos = "drawer", "left"
    elseif cur_layout == "drawer" and cur_pos == "left" then
      target_layout, target_pos = "float", "right"
    else
      target_layout, target_pos = "drawer", "right"
    end
  else
    target_layout, target_pos = M.normalize_layout(arg, cur_pos)
  end

  if not target_layout then
    return false, sess
  end

  local was_visible = window.is_visible(sess)
  local changed = (target_layout ~= cur_layout) or (target_layout == "drawer" and target_pos ~= cur_pos)
  if was_visible and changed then
    pcall(vim.cmd, "stopinsert")
    window.hide(sess)
  end

  sess.layout = target_layout
  if target_pos then
    sess.drawer_position = target_pos
  end
  if target_layout ~= "float" and target_layout ~= "background" and target_layout ~= "detached" then
    sess.docked_layout = target_layout
  end

  if target_layout == "background" then
    if window.is_visible(sess) then
      window.hide(sess)
    end
  else
    M.show(sess.id, target_layout, { drawer_position = target_pos })
  end

  local label = target_layout == "drawer" and ("drawer (" .. (sess.drawer_position or "right") .. ")") or target_layout
  log.info(string.format("Harness layout → %s", label))
  return true, sess
end

--- Toggle the active/target harness pane between Floating and Side/Docked layout
---@param id? string
---@return boolean, SuperHarnessSession|nil
function M.toggle_layout(id)
  return M.set_layout("toggle", id)
end

--- Quick-cycle to the next (+1) or previous (-1) live session
---@param delta integer
---@return SuperHarnessSession|nil
function M.cycle(delta)
  local live = {}
  for _, s in ipairs(state.list()) do
    if s.state ~= "exited" then
      table.insert(live, s)
    end
  end
  if #live == 0 then
    log.info("No active agent sessions.")
    return nil
  end
  if #live == 1 then
    M.show(live[1].id)
    return live[1]
  end

  local active = state.get_active()
  local cur_idx = 1
  for i, s in ipairs(live) do
    if active and s.id == active.id then
      cur_idx = i
      break
    end
  end

  local next_idx = ((cur_idx - 1 + (delta or 1)) % #live) + 1
  local target = live[next_idx]
  local was_visible = active and window.is_visible(active)
  local prev_layout = active and active.layout or nil
  local prev_pos = active and active.drawer_position or nil
  if was_visible and active.id ~= target.id then
    M.hide(active.id)
  end
  M.show(target.id, prev_layout, { drawer_position = prev_pos })
  log.info(string.format("Switched session → %s (%d/%d)", target.id, next_idx, #live))
  return target
end

--- Toggle active session (or a specific adapter / layout)
---@param adapter_name? string
---@param opts? table
---@return SuperHarnessSession|nil
function M.toggle(adapter_name, opts)
  opts = opts or {}
  local req_layout, req_pos = M.normalize_layout(opts.layout, opts.drawer_position)

  if adapter_name and adapter_name ~= "" then
    local resolved = adapters.get(adapter_name, true)
    local target_name = resolved and resolved.name or adapter_name
    for i = #state.order, 1, -1 do
      local s = state.get(state.order[i])
      if s and s.adapter.name == target_name and s.state ~= "exited" then
        local desired_layout = req_layout
        if not desired_layout and opts.prefer_docked and config.options.ui.layout ~= "float" then
          desired_layout = docked_fallback(s)
        end
        if window.is_visible(s) then
          local pos_diff = req_pos ~= nil and (desired_layout or s.layout) == "drawer" and req_pos ~= s.drawer_position
          if (desired_layout and desired_layout ~= s.layout) or pos_diff then
            pcall(vim.cmd, "stopinsert")
            M.hide(s.id)
            M.show(s.id, desired_layout or s.layout, { drawer_position = req_pos })
          else
            M.hide(s.id)
          end
        else
          M.show(s.id, desired_layout, { drawer_position = req_pos })
        end
        return s
      end
    end
    local s = M.spawn(adapter_name, vim.tbl_extend("force", opts, { layout = req_layout or opts.layout, drawer_position = req_pos }))
    return s
  end

  local active = state.get_active()
  if active and active.state ~= "exited" then
    local desired_layout = req_layout
    if not desired_layout and opts.prefer_docked and config.options.ui.layout ~= "float" then
      desired_layout = docked_fallback(active)
    end
    if window.is_visible(active) then
      local pos_diff = req_pos ~= nil and (desired_layout or active.layout) == "drawer" and req_pos ~= active.drawer_position
      if (desired_layout and desired_layout ~= active.layout) or pos_diff then
        pcall(vim.cmd, "stopinsert")
        M.hide(active.id)
        M.show(active.id, desired_layout or active.layout, { drawer_position = req_pos })
      else
        M.hide(active.id)
      end
    else
      M.show(active.id, desired_layout, { drawer_position = req_pos })
    end
    return active
  end

  local s = M.spawn(nil, vim.tbl_extend("force", opts, { layout = req_layout or opts.layout, drawer_position = req_pos }))
  return s
end

local BUSY_STATES = {
  thinking = true,
  executing = true,
  awaiting_input = true,
}

--- Enqueue a follow-up prompt on a session to auto-dispatch once it becomes idle
---@param text string
---@param opts? { id?: string, context_items?: table[], submit?: boolean, focus?: boolean, record_history?: boolean }
---@return boolean, integer|string
function M.enqueue(text, opts)
  opts = opts or {}
  local sess = opts.id and state.get(opts.id) or state.get_active()
  if not sess or sess.state == "exited" then
    local err
    sess, err = M.spawn()
    if not sess then
      return false, err or "No active session"
    end
  end

  local final_text = text or ""
  if opts.context_items and #opts.context_items > 0 then
    final_text = adapters.format_payload(sess.adapter, text, opts.context_items)
  end
  if vim.trim(final_text) == "" then
    return false, "Empty payload"
  end

  sess.prompt_queue = sess.prompt_queue or {}
  table.insert(sess.prompt_queue, {
    text = final_text,
    opts = {
      id = sess.id,
      submit = opts.submit,
      focus = opts.focus,
      record_history = opts.record_history,
      bypass_queue = true,
    },
    queued_at = os.time(),
  })
  return true, #sess.prompt_queue
end

--- List queued prompts for a session (defaults to active session)
---@param id? string
---@return table[]
function M.list_queue(id)
  local sess = id and state.get(id) or state.get_active()
  if not sess or not sess.prompt_queue then
    return {}
  end
  return sess.prompt_queue
end

--- Clear queued prompts for a session (defaults to active session)
---@param id? string
---@return integer cleared
function M.clear_queue(id)
  local sess = id and state.get(id) or state.get_active()
  if not sess or not sess.prompt_queue then
    return 0
  end
  local n = #sess.prompt_queue
  sess.prompt_queue = {}
  return n
end

--- Return total queued prompts across all live sessions
---@return integer
function M.total_queued()
  local total = 0
  for _, s in ipairs(state.list()) do
    if s.state ~= "exited" and s.prompt_queue then
      total = total + #s.prompt_queue
    end
  end
  return total
end

--- Dispatch the next queued prompt if the session is idle
---@param id? string
---@return boolean dispatched
function M.flush_queue(id)
  local sess = id and state.get(id) or state.get_active()
  if not sess or sess.state ~= "idle" or not sess.prompt_queue or #sess.prompt_queue == 0 then
    return false
  end
  local item = table.remove(sess.prompt_queue, 1)
  if not item or not item.text then
    return false
  end
  local ok = M.send(item.text, item.opts)
  if ok then
    log.info(string.format("Dispatched queued prompt to %s (%d remaining)", sess.id, #sess.prompt_queue))
  end
  return ok == true
end

--- Send prompt / context items to active or target session (with pre-prompt flush & baseline)
---@param text? string
---@param opts? { id?: string, context_items?: table[], submit?: boolean, focus?: boolean, record_history?: boolean, queue?: boolean, bypass_queue?: boolean }
---@return boolean, string|nil
function M.send(text, opts)
  opts = opts or {}
  local sess = opts.id and state.get(opts.id) or state.get_active()
  if not sess or sess.state == "exited" then
    local err
    sess, err = M.spawn()
    if not sess then
      return false, err or "No active session"
    end
  end

  if opts.queue == true or (not opts.bypass_queue and config.options.session.queue_when_busy == true and BUSY_STATES[sess.state]) then
    local ok_q, pos_or_err = M.enqueue(text, vim.tbl_extend("force", opts, { id = sess.id }))
    if ok_q then
      log.info(string.format("Prompt queued for %s (#%d in queue)", sess.id, pos_or_err))
      return true, nil
    end
    return false, tostring(pos_or_err)
  end

  local final_text = text or ""
  if opts.context_items and #opts.context_items > 0 then
    final_text = adapters.format_payload(sess.adapter, text, opts.context_items)
  end
  if vim.trim(final_text) == "" then
    return false, "Empty payload"
  end

  if opts.submit == false and not final_text:find("\n", 1, true) and not final_text:match("%s$") then
    final_text = final_text .. " "
  end

  -- Buffer Sync Shield: pre-prompt auto-flush & per-prompt change baseline
  sync.flush_modified()
  if opts.submit ~= false and config.options.context.track_prompt_changes ~= false then
    review.begin_prompt_turn(sess, final_text)
  else
    review.mark_baseline(sess.cwd)
  end

  local backend = get_backend(sess.backend)
  local ok, err = backend.send(sess, final_text, { submit = opts.submit })
  if not ok then
    return false, err
  end

  if opts.submit ~= false then
    sess.last_prompt = log.truncate(final_text:gsub("\n", " "), 120)
    local ok_tr, transcript = pcall(require, "super_harness.ui.transcript")
    if ok_tr and transcript.record_question then
      transcript.record_question(sess, final_text)
    end
    if opts.record_history ~= false then
      context.record_history(final_text, sess.adapter.name)
    end
    local ok_cs, changes_sidebar = pcall(require, "super_harness.ui.changes_sidebar")
    if ok_cs and changes_sidebar.sync_update_async then
      vim.schedule(function()
        changes_sidebar.sync_update_async(sess.cwd)
      end)
    elseif ok_cs and changes_sidebar.sync_update then
      vim.schedule(function()
        changes_sidebar.sync_update(sess.cwd)
      end)
    end
  end

  if opts.focus then
    M.show(sess.id)
  end
  return true, nil
end

--- Broadcast prompt to multiple live sessions (Arena / Swarm Mode)
---@param text string
---@param session_ids? string[]
---@param opts? table
---@return integer sent_count
function M.broadcast(text, session_ids, opts)
  opts = opts or {}
  local targets = {}
  if session_ids and #session_ids > 0 then
    for _, id in ipairs(session_ids) do
      local s = state.get(id)
      if s and s.state ~= "exited" then
        table.insert(targets, id)
      end
    end
  else
    for _, s in ipairs(state.list()) do
      if s.state ~= "exited" then
        table.insert(targets, s.id)
      end
    end
  end

  local count = 0
  for i, id in ipairs(targets) do
    local ok = M.send(text, {
      id = id,
      context_items = opts.context_items,
      submit = opts.submit,
      focus = false,
      record_history = (i == 1),
    })
    if ok then
      count = count + 1
    end
  end
  return count
end

function M.kill(id)
  local sess = id and state.get(id) or state.get_active()
  if not sess then
    return false
  end
  get_backend(sess.backend).kill(sess)
  return true
end

function M.kill_all()
  for _, id in ipairs(vim.deepcopy(state.order)) do
    M.kill(id)
  end
end

return M
