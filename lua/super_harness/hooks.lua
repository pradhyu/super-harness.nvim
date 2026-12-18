local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")

local M = {}

M._events_received = 0
M._last_event = nil

local function emit(pattern, data)
  vim.schedule(function()
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = pattern, data = data or {} })
  end)
end

--- Return the path to the bundled `bin/super-harness-hook` executable
---@return string|nil
function M.get_hook_bin()
  local ok_s, sync = pcall(require, "super_harness.sync")
  local bin_dir = (ok_s and sync.get_bin_dir) and sync.get_bin_dir() or nil
  if bin_dir then
    local p = bin_dir .. "/super-harness-hook"
    if vim.fn.filereadable(p) == 1 then
      return p
    end
  end
  return nil
end

local function resolve_session(payload)
  local sid = payload.super_harness_id or payload.harness_id
  if sid and sid ~= "" then
    local s = state.get(sid)
    if s then
      return s
    end
  end
  return state.get_active()
end

local function refresh_editor_views(cwd)
  local ok_rel, reloader = pcall(require, "super_harness.sync.reloader")
  if ok_rel and reloader.check_and_reload then
    pcall(reloader.check_and_reload, { force = true })
  end
  local ok_in, inline = pcall(require, "super_harness.review.inline")
  if ok_in and inline.refresh_all_async then
    pcall(inline.refresh_all_async)
  elseif ok_in and inline.refresh_all then
    pcall(inline.refresh_all)
  end
  local ok_cs, cs = pcall(require, "super_harness.ui.changes_sidebar")
  if ok_cs and cs.sync_update_async then
    pcall(cs.sync_update_async, cwd)
  elseif ok_cs and cs.sync_update then
    pcall(cs.sync_update, cwd)
  end
end

--- Handle a structured agent lifecycle hook event (PreToolUse, PostToolUse, Notification, PermissionRequest, Stop)
---@param payload table
---@return table result
function M.on_event(payload)
  if type(payload) ~= "table" then
    return { ok = false, error = "Invalid hook payload" }
  end

  local raw_event = tostring(payload.hook_event_name or payload.event or "")
  local event = raw_event:lower()
  local tool_name = tostring(payload.tool_name or (payload.tool and payload.tool.name) or "")
  local sess = resolve_session(payload)

  M._events_received = M._events_received + 1
  M._last_event = {
    event = raw_event,
    tool_name = tool_name,
    session_id = sess and sess.id or nil,
    time = os.time(),
  }

  log.trace("hook", string.format("Received `%s` (tool=%s, session=%s)", raw_event, tool_name ~= "" and tool_name or "-", sess and sess.id or "-"))
  emit("SuperHarnessHook", {
    event = raw_event,
    tool_name = tool_name,
    session_id = sess and sess.id or nil,
    payload = payload,
  })

  if event == "pretooluse" or event == "pre_tool_use" then
    if sess and sess.state ~= "exited" then
      if sess.state ~= "executing" then
        sess.state = "executing"
        emit("SuperHarnessState", { id = sess.id, adapter = sess.adapter.name, state = "executing", source = "hook" })
      end
      sess.last_activity = os.time()
    end
    local lower_tool = tool_name:lower()
    if lower_tool:find("edit", 1, true) or lower_tool:find("write", 1, true) or lower_tool:find("patch", 1, true) then
      local ok_rel, reloader = pcall(require, "super_harness.sync.reloader")
      if ok_rel and reloader.flush_modified then
        pcall(reloader.flush_modified)
      end
    end
    return { ok = true, handled = "PreToolUse" }
  end

  if event == "posttooluse" or event == "post_tool_use" then
    if sess then
      sess.last_activity = os.time()
    end
    vim.schedule(function()
      refresh_editor_views(sess and sess.cwd or nil)
    end)
    return { ok = true, handled = "PostToolUse" }
  end

  if event == "notification" or event == "permissionrequest" or event == "permission_request" or event == "awaiting_input" then
    local msg = tostring(payload.message or payload.title or "")
    if sess and sess.state ~= "exited" then
      sess.state = "awaiting_input"
      sess.last_activity = os.time()
      emit("SuperHarnessState", { id = sess.id, adapter = sess.adapter.name, state = "awaiting_input", source = "hook" })
      local ok_nt, nvim_term = pcall(require, "super_harness.backends.nvim_term")
      if ok_nt and nvim_term._notify_session then
        local body = msg ~= "" and msg or string.format("%s %s needs your attention", sess.adapter.icon or "󰚩", sess.id)
        vim.schedule(function()
          nvim_term._notify_session(sess, "attention", "SuperHarness: Attention Needed", body, vim.log.levels.WARN)
        end)
      end
    elseif msg ~= "" then
      log.warn(msg)
    end
    return { ok = true, handled = "Notification" }
  end

  if event == "stop" or event == "subagentstop" or event == "subagent_stop" or event == "turncomplete" or event == "idle" then
    if sess and sess.state ~= "exited" then
      local was_idle = (sess.state == "idle")
      sess.state = "idle"
      sess.last_activity = os.time()
      local ok_tr, transcript = pcall(require, "super_harness.ui.transcript")
      if ok_tr and transcript.finish_turn then
        pcall(transcript.finish_turn, sess)
      end
      emit("SuperHarnessState", { id = sess.id, adapter = sess.adapter.name, state = "idle", source = "hook" })
      emit("SuperHarnessIdle", { id = sess.id, adapter = sess.adapter.name, source = "hook" })
      if not was_idle then
        local ok_nt, nvim_term = pcall(require, "super_harness.backends.nvim_term")
        if ok_nt and nvim_term._notify_session then
          local body = string.format("%s %s finished its turn", sess.adapter.icon or "󰚩", sess.id)
          vim.schedule(function()
            nvim_term._notify_session(sess, "complete", "SuperHarness: Agent Done", body, vim.log.levels.INFO)
          end)
        end
      end
    else
      vim.schedule(function()
        refresh_editor_views(nil)
      end)
    end
    return { ok = true, handled = "Stop" }
  end

  return { ok = true, handled = "custom" }
end

--- RPC entry point called by `bin/super-harness-hook` with raw JSON payload string
---@param json_str string
---@return string encoded_result
function M.on_event_json(json_str)
  local ok, decoded = pcall(vim.json.decode, tostring(json_str or "{}"))
  local res
  if not ok or type(decoded) ~= "table" then
    res = { ok = false, error = "Invalid JSON" }
  else
    res = M.on_event(decoded)
  end
  local ok_e, out = pcall(vim.json.encode, res)
  return ok_e and out or '{"ok":false}'
end

--- Build a Claude Code settings.json hooks snippet pointing to `super-harness-hook`
---@param hook_bin? string
---@return table
function M.claude_hooks_config(hook_bin)
  local cmd = hook_bin or M.get_hook_bin() or "super-harness-hook"
  local entry = {
    matcher = "",
    hooks = {
      { type = "command", command = cmd },
    },
  }
  return {
    hooks = {
      PreToolUse = { vim.deepcopy(entry) },
      PostToolUse = { vim.deepcopy(entry) },
      Notification = { vim.deepcopy(entry) },
      Stop = { vim.deepcopy(entry) },
    },
  }
end

--- Merge SuperHarness lifecycle hooks into project `.claude/settings.local.json` or user `~/.claude/settings.json`
---@param scope? "project"|"user"
---@param root? string
---@return boolean ok, string path_or_err
function M.install_claude_hooks(scope, root)
  local hook_bin = M.get_hook_bin() or "super-harness-hook"
  local target_path
  if scope == "user" then
    target_path = vim.fn.expand("~/.claude/settings.json")
  else
    local git = require("super_harness.context.git")
    local base = root or git.project_root() or vim.fn.getcwd()
    target_path = base:gsub("/+$", "") .. "/.claude/settings.local.json"
  end

  local existing = log.read_json(target_path) or {}
  if type(existing.hooks) ~= "table" then
    existing.hooks = {}
  end

  local desired = M.claude_hooks_config(hook_bin).hooks
  for ev_name, entries in pairs(desired) do
    if type(existing.hooks[ev_name]) ~= "table" then
      existing.hooks[ev_name] = {}
    end
    local already = false
    for _, item in ipairs(existing.hooks[ev_name]) do
      if type(item) == "table" and type(item.hooks) == "table" then
        for _, h in ipairs(item.hooks) do
          if type(h) == "table" and type(h.command) == "string" and h.command:find("super-harness-hook", 1, true) then
            h.command = hook_bin
            already = true
          end
        end
      end
    end
    if not already then
      table.insert(existing.hooks[ev_name], entries[1])
    end
  end

  if not log.write_json(target_path, existing) then
    return false, "Failed to write " .. target_path
  end
  log.trace("hook", "Installed Claude Code lifecycle hooks into `" .. target_path .. "`")
  return true, target_path
end

function M.status()
  return {
    hook_bin = M.get_hook_bin(),
    events_received = M._events_received,
    last_event = M._last_event,
    enabled = (config.options.hooks or {}).enabled ~= false,
  }
end

return M
