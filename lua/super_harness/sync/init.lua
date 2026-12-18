local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")
local watcher = require("super_harness.sync.watcher")
local reloader = require("super_harness.sync.reloader")

local uv = vim.uv or vim.loop

local M = {}

M.live_context_path = vim.fn.stdpath("state") .. "/super_harness/live_context.json"
M._live_ctx_timer = nil
M._last_live_ctx_key = nil

--- Get active Neovim RPC socket ($NVIM / vim.v.servername)
---@return string
function M.get_socket()
  if vim.v.servername and vim.v.servername ~= "" then
    return vim.v.servername
  end
  return vim.env.NVIM or ""
end

--- Return the bundled bin/ directory containing nvim-cli
---@return string|nil
function M.get_bin_dir()
  local src = debug.getinfo(1, "S").source:sub(2)
  local plugin_root = vim.fn.fnamemodify(src, ":p:h:h:h:h")
  local bin_dir = plugin_root .. "/bin"
  if vim.fn.isdirectory(bin_dir) == 1 then
    return bin_dir
  end
  return nil
end

--- Environment variables injected into spawned CLI agents (bidirectional RPC + bundled nvim-cli)
---@param meta { id: string, adapter: string, cwd: string }
---@return table<string, string>
function M.env_for_session(meta)
  local env = {
    SUPER_HARNESS_ID = tostring(meta.id or ""),
    SUPER_HARNESS_ADAPTER = tostring(meta.adapter or ""),
    SUPER_HARNESS_CWD = tostring(meta.cwd or vim.fn.getcwd()),
    SUPER_HARNESS_CONTEXT_FILE = M.live_context_path,
  }
  if config.options.rpc.inject_nvim_socket then
    local sock = M.get_socket()
    if sock ~= "" then
      env.NVIM = sock
      env.SUPER_HARNESS_SOCKET = sock
    end
  end
  local bin_dir = M.get_bin_dir()
  if config.options.rpc.prepend_cli_to_path and bin_dir then
    local cur_path = vim.env.PATH or ""
    if not cur_path:find(bin_dir, 1, true) then
      env.PATH = bin_dir .. (cur_path ~= "" and (":" .. cur_path) or "")
    end
  end
  if config.options.rpc.set_editor_env ~= false and env.NVIM and env.NVIM ~= "" and bin_dir then
    local editor_bin = bin_dir .. "/nvim-cli-editor"
    if vim.fn.executable(editor_bin) == 1 then
      env.EDITOR = editor_bin
      env.VISUAL = editor_bin
    elseif vim.fn.executable(bin_dir .. "/nvim-cli") == 1 then
      env.EDITOR = bin_dir .. "/nvim-cli edit --wait"
      env.VISUAL = env.EDITOR
    end
  end
  if bin_dir and vim.fn.filereadable(bin_dir .. "/super-harness-hook") == 1 then
    env.SUPER_HARNESS_HOOK_BIN = bin_dir .. "/super-harness-hook"
  end
  local ok_ide, ide = pcall(require, "super_harness.ide")
  if ok_ide and ide.env_vars then
    for k, v in pairs(ide.env_vars()) do
      env[k] = v
    end
  end
  return env
end

--- Find a valid code window (preferring state.last_code_win)
---@return integer|nil
function M.get_code_win()
  if state.last_code_win and vim.api.nvim_win_is_valid(state.last_code_win) then
    if log.is_code_buffer(vim.api.nvim_win_get_buf(state.last_code_win)) then
      return state.last_code_win
    end
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if log.is_code_buffer(vim.api.nvim_win_get_buf(win)) then
      return win
    end
  end
  return nil
end

--- Capture the originating code file as the harness reference ([filename])
---@param bufnr? integer
---@param opts? { root?: string, enabled?: boolean, preserve_disabled?: boolean }
---@return table|nil
function M.capture_ref_file(bufnr, opts)
  if config.options.context.keep_source_file_ref == false then
    return nil
  end
  opts = opts or {}
  local buf = bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not log.is_code_buffer(buf) or vim.api.nvim_buf_get_name(buf) == "" then
    buf = nil
    local cur = vim.api.nvim_get_current_buf()
    if log.is_code_buffer(cur) and vim.api.nvim_buf_get_name(cur) ~= "" then
      buf = cur
    else
      local code_win = M.get_code_win()
      if code_win and vim.api.nvim_win_is_valid(code_win) then
        local wb = vim.api.nvim_win_get_buf(code_win)
        if log.is_code_buffer(wb) and vim.api.nvim_buf_get_name(wb) ~= "" then
          buf = wb
        end
      end
      if not buf then
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
          if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buflisted and log.is_code_buffer(b) then
            if vim.api.nvim_buf_get_name(b) ~= "" then
              buf = b
              break
            end
          end
        end
      end
    end
  end
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not log.is_code_buffer(buf) then
    return nil
  end
  local path = vim.api.nvim_buf_get_name(buf)
  if not path or path == "" then
    return nil
  end
  local log_path = log.get_log_path and select(1, log.get_log_path()) or nil
  if log_path and vim.fn.fnamemodify(path, ":p") == vim.fn.fnamemodify(log_path, ":p") then
    return nil
  end
  local existing = state.get_ref_file({ include_disabled = true })
  local rel_path = git.rel_path(path, opts.root)
  local filename = vim.fn.fnamemodify(path, ":t")
  if filename == "" then
    filename = rel_path
  end
  local enabled = opts.enabled
  if enabled == nil then
    if opts.preserve_disabled and existing and existing.path == path then
      enabled = existing.enabled
    else
      enabled = true
    end
  end
  local changed = not existing
    or existing.path ~= path
    or existing.rel_path ~= rel_path
    or existing.bufnr ~= buf
    or existing.enabled ~= enabled
  local ref = state.set_ref_file({
    bufnr = buf,
    path = path,
    rel_path = rel_path,
    filename = filename,
    enabled = enabled,
  })
  if changed then
    log.trace("ref_file", string.format("Captured [%s] (`%s`, enabled=%s)", filename, rel_path, tostring(enabled)))
    local ok_w, win_ui = pcall(require, "super_harness.ui.window")
    if ok_w and win_ui.refresh_all_chrome then
      pcall(win_ui.refresh_all_chrome)
    end
  end
  return ref
end

--- Toggle the originating source file reference on/off (or capture from last code window if cleared)
---@return table|nil
function M.toggle_ref_file()
  local ref = state.get_ref_file({ include_disabled = true })
  if ref then
    ref = state.toggle_ref_file()
    local ok_w, win_ui = pcall(require, "super_harness.ui.window")
    if ok_w and win_ui.refresh_all_chrome then
      pcall(win_ui.refresh_all_chrome)
    end
    return ref
  end
  return M.capture_ref_file(nil, { enabled = true })
end

--- Clear the originating source file reference and refresh harness window chrome
function M.clear_ref_file()
  state.clear_ref_file()
  local ok_w, win_ui = pcall(require, "super_harness.ui.window")
  if ok_w and win_ui.refresh_all_chrome then
    pcall(win_ui.refresh_all_chrome)
  end
end

--- Open a file at line/col inside the user's code window (RPC-safe)
---@param path string
---@param line? integer
---@param col? integer
---@return boolean
function M.open_file(path, line, col)
  if not path or path == "" then
    return false
  end
  local win = M.get_code_win()
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
  else
    -- No code window open (e.g. harness is full-screen): open a left split with winfixbuf disabled
    vim.cmd("topleft vsplit")
    local new_win = vim.api.nvim_get_current_win()
    pcall(function()
      vim.wo[new_win].winfixbuf = false
    end)
  end
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  if line and tonumber(line) then
    local target_line = math.max(1, math.min(tonumber(line), vim.api.nvim_buf_line_count(0)))
    local target_col = math.max(0, (tonumber(col) or 1) - 1)
    pcall(vim.api.nvim_win_set_cursor, 0, { target_line, target_col })
  end
  return true
end

--- Build JSON-serializable editor context snapshot for external harnesses/MCP
---@param opts? { root?: string, branch?: string|false, include_branch?: boolean }
---@return table
function M.get_context_snapshot(opts)
  opts = opts or {}
  local win = M.get_code_win() or vim.api.nvim_get_current_win()
  local buf = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_buf(win) or vim.api.nvim_get_current_buf()
  local file = vim.api.nvim_buf_get_name(buf)
  local root = opts.root or git.project_root(file ~= "" and file or nil)
  local branch
  if opts.branch ~= nil then
    branch = opts.branch or nil
  else
    branch = git.git_branch(root)
  end
  local cursor = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_cursor(win) or { 1, 0 }

  local open_buffers = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buflisted and log.is_code_buffer(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        table.insert(open_buffers, {
          bufnr = b,
          path = name,
          rel_path = git.rel_path(name, root),
          modified = vim.bo[b].modified,
          filetype = vim.bo[b].filetype,
        })
      end
    end
  end

  local diags = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    table.insert(diags, {
      lnum = d.lnum + 1,
      col = d.col + 1,
      severity = d.severity,
      source = d.source or "",
      message = d.message or "",
    })
  end

  return {
    timestamp = os.time(),
    socket = M.get_socket(),
    project_root = root,
    git_branch = branch,
    active_file = file ~= "" and file or nil,
    active_rel_path = file ~= "" and git.rel_path(file, root) or nil,
    filetype = vim.bo[buf].filetype,
    cursor = { line = cursor[1], col = cursor[2] + 1 },
    diagnostics_count = #diags,
    diagnostics = diags,
    open_buffers = open_buffers,
  }
end

function M.write_live_context()
  if not config.options.rpc.enabled or not config.options.rpc.write_live_context then
    return false
  end
  return log.write_json(M.live_context_path, M.get_context_snapshot())
end

local function flush_live_context_async()
  if not config.options.rpc.enabled or not config.options.rpc.write_live_context then
    return
  end
  local win = M.get_code_win() or vim.api.nvim_get_current_win()
  local buf = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_buf(win) or vim.api.nvim_get_current_buf()
  local file = vim.api.nvim_buf_get_name(buf)
  local root = git.project_root(file ~= "" and file or nil)
  git.git_branch_async(root, function(branch)
    local snap = M.get_context_snapshot({ root = root, branch = branch or false })
    local key = table.concat({
      tostring(snap.project_root or ""),
      tostring(snap.git_branch or ""),
      tostring(snap.active_file or ""),
      tostring(snap.cursor and snap.cursor.line or 0),
      tostring(snap.cursor and snap.cursor.col or 0),
      tostring(snap.diagnostics_count or 0),
      tostring(#(snap.open_buffers or {})),
    }, "|")
    if key == M._last_live_ctx_key then
      return
    end
    M._last_live_ctx_key = key
    log.write_json_async(M.live_context_path, snap)
  end)
end

--- Non-blocking debounced live context writer (never blocks BufEnter/BufWritePost/CursorHold)
function M.write_live_context_async()
  if not config.options.rpc.enabled or not config.options.rpc.write_live_context then
    return
  end
  if not uv or not uv.new_timer then
    flush_live_context_async()
    return
  end
  if not M._live_ctx_timer then
    M._live_ctx_timer = uv.new_timer()
  end
  if M._live_ctx_timer then
    M._live_ctx_timer:stop()
    M._live_ctx_timer:start(200, 0, vim.schedule_wrap(flush_live_context_async))
  end
end

function M.flush_modified()
  return reloader.flush_modified()
end

function M.check_and_reload()
  return reloader.check_and_reload()
end

local function on_fs_change(target_dir)
  reloader.check_and_reload({ force = true })
  local ok_cs, cs = pcall(require, "super_harness.ui.changes_sidebar")
  if ok_cs and cs.sync_update_async then
    cs.sync_update_async(target_dir)
  elseif ok_cs and cs.sync_update then
    cs.sync_update(target_dir)
  end
  local ok_in, inline = pcall(require, "super_harness.review.inline")
  if ok_in and inline.refresh_all_async then
    pcall(inline.refresh_all_async)
  elseif ok_in and inline.refresh_all then
    pcall(inline.refresh_all)
  end
end

function M.watch_project(dir)
  if not config.options.sync.fs_watch then
    return false
  end
  local target_dir = dir or git.project_root()
  local ok = watcher.watch_recursive(target_dir, function()
    on_fs_change(target_dir)
  end)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and log.is_code_buffer(b) then
      watcher.watch_buffer(b, function()
        on_fs_change(target_dir)
      end)
    end
  end
  return ok
end

function M.teardown()
  if M._live_ctx_timer then
    pcall(function()
      M._live_ctx_timer:stop()
      M._live_ctx_timer:close()
    end)
    M._live_ctx_timer = nil
  end
  M._last_live_ctx_key = nil
  local ok_ide, ide = pcall(require, "super_harness.ide")
  if ok_ide and ide.stop then
    pcall(ide.stop)
  end
  watcher.stop_all()
  pcall(vim.api.nvim_del_augroup_by_name, "SuperHarnessSyncShield")
end

--- Setup Buffer Sync Shield autocmds, libuv watcher, bundled harness_neovim RPC server, and _G.SuperHarnessBridge
function M.setup()
  if config.options.sync.silent_autoread then
    vim.o.autoread = true
  end

  -- Initialize bundled harness_neovim bidirectional RPC layer (nvim-cli + :NvimCLI)
  if config.options.rpc.enabled then
    local ok_hn, hn = pcall(require, "harness_neovim")
    if ok_hn and hn.setup then
      hn.setup({
        auto_start_server = config.options.rpc.auto_start_server ~= false,
        set_terminal_env = config.options.rpc.set_terminal_env ~= false,
        bin_install_dir = config.options.rpc.bin_install_dir,
        default_float_border = (config.options.ui.float or {}).border or "rounded",
      })
    end
  end

  -- Start native IDE WebSocket Protocol server (Claude Code / VS Code lockfile + live selection + openDiff)
  if (config.options.ide or {}).enabled ~= false then
    local ok_ide, ide = pcall(require, "super_harness.ide")
    if ok_ide and ide.start then
      pcall(ide.start)
    end
  end

  _G.SuperHarnessBridge = {
    get_context = M.get_context_snapshot,
    open_file = M.open_file,
    notify = function(msg, level)
      log.notify(msg, level)
      return true
    end,
    reload_buffers = function()
      reloader.check_and_reload()
      return true
    end,
  }

  local group = vim.api.nvim_create_augroup("SuperHarnessSyncShield", { clear = true })

  local function capture_visual_selection(buf, from_marks)
    if not log.is_code_buffer(buf) then
      return
    end
    local s, e
    if from_marks then
      s, e = vim.fn.line("'<"), vim.fn.line("'>")
    else
      s, e = vim.fn.line("v"), vim.fn.line(".")
    end
    if s and e and s > 0 and e > 0 then
      state.set_pending_selection({
        bufnr = buf,
        start_line = math.min(s, e),
        end_line = math.max(s, e),
      })
    end
  end

  vim.api.nvim_create_autocmd("ModeChanged", {
    group = group,
    pattern = "[vV\22]:*",
    callback = function()
      capture_visual_selection(vim.api.nvim_get_current_buf(), true)
    end,
  })

  vim.api.nvim_create_autocmd("WinLeave", {
    group = group,
    callback = function()
      local mode = vim.fn.mode()
      if mode == "v" or mode == "V" or mode == "\22" then
        capture_visual_selection(vim.api.nvim_get_current_buf(), false)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "InsertEnter", "TextChanged" }, {
    group = group,
    callback = function()
      if log.is_code_buffer(vim.api.nvim_get_current_buf()) then
        state.clear_pending_selection()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    group = group,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      local buf = vim.api.nvim_win_get_buf(win)
      if log.is_code_buffer(buf) then
        state.last_code_win = win
        M.capture_ref_file(buf, { preserve_disabled = true })
      elseif vim.b[buf].super_harness_buf and vim.b[buf].super_harness_id then
        local sess_id = vim.b[buf].super_harness_id
        vim.schedule(function()
          local ok_w, win_ui = pcall(require, "super_harness.ui.window")
          local s = state.get(sess_id)
          if ok_w and s and win_ui.update_chrome then
            pcall(win_ui.update_chrome, s)
          end
        end)
        if config.options.context.auto_send_selection_on_focus ~= false then
          local timeout = config.options.context.auto_send_selection_timeout_ms or 5000
          local sel = state.consume_pending_selection(timeout)
          if sel then
            vim.schedule(function()
              local ok_sh, sh = pcall(require, "super_harness")
              if ok_sh and sh.send_context then
                sh.send_context("selection", {
                  id = sess_id,
                  bufnr = sel.bufnr,
                  start_line = sel.start_line,
                  end_line = sel.end_line,
                  focus = false,
                  submit = false,
                })
              end
            end)
          end
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "FocusGained", "TermLeave" }, {
    group = group,
    callback = function()
      reloader.check_and_reload({ force = true })
    end,
  })

  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function()
      reloader.check_and_reload({ throttled = true })
    end,
  })

  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function(ev)
      if log.is_code_buffer(ev.buf) then
        local ok_in, inline = pcall(require, "super_harness.review.inline")
        if ok_in and inline.refresh_buffer_async then
          pcall(inline.refresh_buffer_async, ev.buf)
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "SuperHarnessIdle",
    callback = function(ev)
      reloader.check_and_reload({ force = true })
      local ok_cs, cs = pcall(require, "super_harness.ui.changes_sidebar")
      if ok_cs and cs.sync_update_async then
        cs.sync_update_async()
      elseif ok_cs and cs.sync_update then
        cs.sync_update()
      end
      local ok_in, inline = pcall(require, "super_harness.review.inline")
      if ok_in and inline.refresh_all_async then
        pcall(inline.refresh_all_async)
      elseif ok_in and inline.refresh_all then
        pcall(inline.refresh_all)
      end
      -- Dispatch next queued prompt (if any) after a brief TUI settle delay
      local sess_id = ev and ev.data and ev.data.id or nil
      if sess_id then
        vim.defer_fn(function()
          local ok_be, be = pcall(require, "super_harness.backends")
          if ok_be and be.flush_queue then
            be.flush_queue(sess_id)
          end
        end, 350)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = group,
    callback = function(ev)
      local b = ev.buf
      if log.is_code_buffer(b) then
        if config.options.sync.fs_watch then
          watcher.watch_buffer(b, function(d)
            on_fs_change(d)
          end)
        end
        local ok_in, inline = pcall(require, "super_harness.review.inline")
        if ok_in and inline.refresh_buffer_async then
          pcall(inline.refresh_buffer_async, b)
        elseif ok_in and inline.refresh_buffer then
          pcall(inline.refresh_buffer, b)
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("DirChanged", {
    group = group,
    callback = function()
      git.invalidate_cache()
    end,
  })

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev)
      if log.is_code_buffer(vim.api.nvim_get_current_buf()) then
        local ok_cs, cs = pcall(require, "super_harness.ui.changes_sidebar")
        if ok_cs and cs.sync_update_async then
          cs.sync_update_async()
        elseif ok_cs and cs.sync_update then
          cs.sync_update()
        end
        local ok_in, inline = pcall(require, "super_harness.review.inline")
        if ok_in and inline.refresh_buffer_async then
          pcall(inline.refresh_buffer_async, ev.buf)
        elseif ok_in and inline.refresh_buffer then
          pcall(inline.refresh_buffer, ev.buf)
        end
      end
    end,
  })

  if config.options.rpc.enabled and config.options.rpc.write_live_context then
    vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost", "CursorHold" }, {
      group = group,
      callback = function()
        if log.is_code_buffer(vim.api.nvim_get_current_buf()) then
          M.write_live_context_async()
        end
      end,
    })
  end

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "SuperHarnessStarted",
    callback = function(ev)
      local ok_ss, ss = pcall(require, "super_harness.session_store")
      if ok_ss and ss.save then
        pcall(ss.save, ev and ev.data and ev.data.cwd or nil)
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      local ok_ss, ss = pcall(require, "super_harness.session_store")
      if ok_ss and ss.save then
        pcall(ss.save)
      end
      watcher.stop_all()
    end,
  })

  -- Capture any already-open code file immediately (critical when lazy-loaded or reloaded)
  local init_win = vim.api.nvim_get_current_win()
  local init_buf = vim.api.nvim_win_get_buf(init_win)
  if log.is_code_buffer(init_buf) then
    state.last_code_win = init_win
  end
  M.capture_ref_file(nil, { preserve_disabled = true })
end

return M
