local M = {}

---@alias AgentState "starting"|"idle"|"thinking"|"executing"|"awaiting_input"|"errored"|"exited"

---@class SuperHarnessSession
---@field id string
---@field name string Human-friendly session name
---@field adapter table
---@field backend string "nvim_term"|"tmux"|"zellij"
---@field bufnr integer|nil
---@field winid integer|nil
---@field job_id integer|nil
---@field external_id string|nil Tmux pane/window or Zellij session id
---@field cwd string
---@field layout string
---@field state AgentState
---@field started_at integer
---@field last_activity integer
---@field last_prompt string
---@field zoomed boolean
---@field saved_layout_dims? table
---@field idle_timer? any

---@type table<string, SuperHarnessSession>
M.sessions = {}
---@type string[]
M.order = {}
---@type string|nil
M.active_id = nil
---@type table<string, integer>
M._counters = {}
---@type integer|nil
M.last_code_win = nil
---@type { bufnr: integer, start_line: integer, end_line: integer, time_ms: integer, consumed: boolean }|nil
M.pending_selection = nil
---@type { bufnr: integer|nil, path: string, rel_path: string, filename: string, enabled: boolean }|nil
M.ref_file = nil

local uv = vim.uv or vim.loop

--- Record a visual selection from a code buffer for auto-attach when focusing a harness
---@param sel { bufnr: integer, start_line: integer, end_line: integer }|nil
function M.set_pending_selection(sel)
  if not sel or not sel.bufnr or not sel.start_line or not sel.end_line then
    M.pending_selection = nil
    return
  end
  local now_ms = (uv and uv.now and uv.now()) or (os.time() * 1000)
  M.pending_selection = {
    bufnr = sel.bufnr,
    start_line = math.min(sel.start_line, sel.end_line),
    end_line = math.max(sel.start_line, sel.end_line),
    time_ms = now_ms,
    consumed = false,
  }
end

--- Clear any pending visual selection
function M.clear_pending_selection()
  M.pending_selection = nil
end

--- Set or clear the originating source file reference ([filename]) for the harness window
---@param ref { bufnr?: integer, path?: string, rel_path?: string, filename?: string, enabled?: boolean }|nil
---@return { bufnr: integer|nil, path: string, rel_path: string, filename: string, enabled: boolean }|nil
function M.set_ref_file(ref)
  if not ref or (not ref.path and not ref.rel_path) then
    M.ref_file = nil
    return nil
  end
  local path = ref.path or ref.rel_path
  local rel_path = ref.rel_path or ref.path
  local filename = ref.filename
  if not filename or filename == "" then
    filename = vim.fn.fnamemodify(path, ":t")
    if filename == "" then
      filename = rel_path
    end
  end
  M.ref_file = {
    bufnr = ref.bufnr,
    path = path,
    rel_path = rel_path,
    filename = filename,
    enabled = ref.enabled ~= false,
  }
  return M.ref_file
end

--- Get the active originating source file reference
---@param opts? { include_disabled?: boolean }
---@return { bufnr: integer|nil, path: string, rel_path: string, filename: string, enabled: boolean }|nil
function M.get_ref_file(opts)
  if not M.ref_file then
    return nil
  end
  if not (opts and opts.include_disabled) and M.ref_file.enabled == false then
    return nil
  end
  return M.ref_file
end

--- Toggle the originating source file reference enabled/disabled state
---@return { bufnr: integer|nil, path: string, rel_path: string, filename: string, enabled: boolean }|nil
function M.toggle_ref_file()
  if not M.ref_file then
    return nil
  end
  M.ref_file.enabled = not (M.ref_file.enabled ~= false)
  return M.ref_file
end

--- Clear the originating source file reference
function M.clear_ref_file()
  M.ref_file = nil
end

--- Consume the pending visual selection once if still fresh and valid
---@param max_age_ms? integer
---@return { bufnr: integer, start_line: integer, end_line: integer, time_ms: integer, consumed: boolean }|nil
function M.consume_pending_selection(max_age_ms)
  local sel = M.pending_selection
  if not sel or sel.consumed then
    return nil
  end
  local now_ms = (uv and uv.now and uv.now()) or (os.time() * 1000)
  local limit = max_age_ms or 5000
  if limit > 0 and (now_ms - (sel.time_ms or 0)) > limit then
    M.pending_selection = nil
    return nil
  end
  if not vim.api.nvim_buf_is_valid(sel.bufnr) then
    M.pending_selection = nil
    return nil
  end
  sel.consumed = true
  return sel
end

--- Generate a unique session ID
---@param adapter_name string
---@param custom_name? string
---@return string
function M.next_id(adapter_name, custom_name)
  if custom_name and custom_name ~= "" and not M.sessions[custom_name] then
    return custom_name
  end
  M._counters[adapter_name] = (M._counters[adapter_name] or 0) + 1
  return string.format("%s#%d", adapter_name, M._counters[adapter_name])
end

--- Register a newly created session
---@param sess SuperHarnessSession
function M.add(sess)
  M.sessions[sess.id] = sess
  table.insert(M.order, sess.id)
  M.active_id = sess.id
end

--- Remove a session from registry
---@param id string
function M.remove(id)
  M.sessions[id] = nil
  M.order = vim.tbl_filter(function(x)
    return x ~= id
  end, M.order)
  if M.active_id == id then
    M.active_id = M.order[#M.order]
  end
end

--- Get session by ID
---@param id? string
---@return SuperHarnessSession|nil
function M.get(id)
  if id and M.sessions[id] then
    return M.sessions[id]
  end
  return nil
end

--- Get active session (falling back to most recent live session)
---@return SuperHarnessSession|nil
function M.get_active()
  if M.active_id and M.sessions[M.active_id] then
    return M.sessions[M.active_id]
  end
  for i = #M.order, 1, -1 do
    local s = M.sessions[M.order[i]]
    if s and s.state ~= "exited" then
      M.active_id = s.id
      return s
    end
  end
  return nil
end

--- Set active session by ID
---@param id string
---@return boolean
function M.set_active(id)
  if M.sessions[id] then
    M.active_id = id
    return true
  end
  return false
end

--- List all sessions in creation order
---@return SuperHarnessSession[]
function M.list()
  local out = {}
  for _, id in ipairs(M.order) do
    if M.sessions[id] then
      table.insert(out, M.sessions[id])
    end
  end
  return out
end

--- Reset all state (used by :SuperHarnessReload)
function M.reset()
  M.sessions = {}
  M.order = {}
  M.active_id = nil
  M._counters = {}
  M.pending_selection = nil
  M.ref_file = nil
end

return M
