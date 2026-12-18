local config = require("super_harness.config")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")
local ws = require("super_harness.ide.ws")

local uv = vim.uv or vim.loop

local M = {}

M._server = nil
M._port = nil
M._auth_token = nil
M._lock_path = nil
M._last_selection = nil
M._last_sel_key = nil
M._sel_timer = nil
M._augroup = nil

local function generate_token()
  local bytes = {}
  if uv and uv.random then
    local ok, raw = pcall(uv.random, 24)
    if ok and type(raw) == "string" and #raw == 24 then
      for i = 1, #raw do
        table.insert(bytes, string.format("%02x", raw:byte(i)))
      end
      return table.concat(bytes)
    end
  end
  math.randomseed(os.time() + (vim.fn.getpid() or 1) + math.floor(os.clock() * 100000))
  for _ = 1, 24 do
    table.insert(bytes, string.format("%02x", math.random(0, 255)))
  end
  return table.concat(bytes)
end

local function path_to_uri(abs_path)
  if not abs_path or abs_path == "" then
    return ""
  end
  if abs_path:sub(1, 7) == "file://" then
    return abs_path
  end
  return "file://" .. abs_path
end

local function uri_to_path(uri_or_path)
  local s = tostring(uri_or_path or "")
  if s:sub(1, 7) == "file://" then
    s = s:sub(8):gsub("%%(%x%x)", function(h)
      return string.char(tonumber(h, 16))
    end)
  end
  return s
end

local function get_workspace_root()
  local root = git.project_root()
  if root and root ~= "" then
    return root
  end
  return vim.fn.getcwd()
end

--- Collect current cursor / visual selection payload in Claude Code IDE protocol format (0-indexed lines & cols)
---@return table|nil
function M.collect_selection()
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  if not log.is_code_buffer(buf) then
    return M._last_selection
  end
  local path = vim.api.nvim_buf_get_name(buf)
  if not path or path == "" then
    return M._last_selection
  end
  local abs_path = vim.fn.fnamemodify(path, ":p")
  local mode = vim.fn.mode()
  local is_visual = (mode == "v" or mode == "V" or mode == "\22")

  local start_line, start_col, end_line, end_col, text, is_empty
  if is_visual then
    local p1 = vim.fn.getpos("v")
    local p2 = vim.fn.getpos(".")
    local l1, c1 = p1[2] - 1, math.max(0, p1[3] - 1)
    local l2, c2 = p2[2] - 1, math.max(0, p2[3] - 1)
    if l1 > l2 or (l1 == l2 and c1 > c2) then
      l1, c1, l2, c2 = l2, c2, l1, c1
    end
    start_line, end_line = math.max(0, l1), math.max(0, l2)
    local lines = vim.api.nvim_buf_get_lines(buf, start_line, end_line + 1, false)
    if mode == "V" then
      start_col = 0
      end_col = #(lines[#lines] or "")
      text = table.concat(lines, "\n")
    else
      start_col = c1
      end_col = c2 + 1
      if #lines == 1 then
        text = (lines[1] or ""):sub(c1 + 1, c2 + 1)
      elseif #lines > 1 then
        lines[1] = (lines[1] or ""):sub(c1 + 1)
        lines[#lines] = (lines[#lines] or ""):sub(1, c2 + 1)
        text = table.concat(lines, "\n")
      else
        text = ""
      end
    end
    is_empty = (text == "")
  else
    local cur = vim.api.nvim_win_get_cursor(win)
    start_line = math.max(0, cur[1] - 1)
    end_line = start_line
    start_col = math.max(0, cur[2])
    end_col = start_col
    text = ""
    is_empty = true
  end

  local payload = {
    text = text,
    filePath = abs_path,
    fileUrl = path_to_uri(abs_path),
    selection = {
      start = { line = start_line, character = start_col },
      ["end"] = { line = end_line, character = end_col },
      isEmpty = is_empty,
    },
  }
  M._last_selection = payload
  return payload
end

local function write_lock_file(port, auth_token)
  local ide_cfg = config.options.ide or {}
  local lock_dir = vim.fn.expand(ide_cfg.lock_dir or "~/.claude/ide")
  if vim.fn.isdirectory(lock_dir) == 0 then
    pcall(vim.fn.mkdir, lock_dir, "p")
  end
  local lock_path = lock_dir:gsub("/+$", "") .. "/" .. tostring(port) .. ".lock"
  local tmp_path = lock_path .. ".tmp." .. tostring(vim.fn.getpid())
  local root = get_workspace_root()
  local data = {
    pid = vim.fn.getpid(),
    workspaceFolders = { root },
    ideName = ide_cfg.ide_name or "Neovim (SuperHarness)",
    transport = "ws",
    runningInWindows = vim.fn.has("win32") == 1,
    authToken = auth_token,
  }
  local ok_enc, encoded = pcall(vim.json.encode, data)
  if not ok_enc then
    return nil
  end
  local f = io.open(tmp_path, "w")
  if not f then
    return nil
  end
  f:write(encoded)
  f:close()
  if uv and uv.fs_rename then
    local ok_mv = pcall(uv.fs_rename, tmp_path, lock_path)
    if ok_mv then
      return lock_path
    end
  end
  pcall(os.rename, tmp_path, lock_path)
  return vim.fn.filereadable(lock_path) == 1 and lock_path or nil
end

local function remove_lock_file()
  if M._lock_path and vim.fn.filereadable(M._lock_path) == 1 then
    pcall(os.remove, M._lock_path)
  end
  M._lock_path = nil
end

-- =============================================================================
-- MCP-over-WebSocket Tool Registry & Dispatcher
-- =============================================================================

local IDE_TOOLS = {
  {
    name = "openFile",
    description = "Open a file in Neovim and optionally select or jump to a line range.",
    inputSchema = {
      type = "object",
      properties = {
        filePath = { type = "string" },
        startLine = { type = "integer" },
        endLine = { type = "integer" },
        preview = { type = "boolean" },
        makeFrontmost = { type = "boolean" },
      },
      required = { "filePath" },
    },
  },
  {
    name = "openDiff",
    description = "Open a native Neovim diff comparing old_file_path against new_file_contents and wait for accept/reject.",
    inputSchema = {
      type = "object",
      properties = {
        old_file_path = { type = "string" },
        new_file_path = { type = "string" },
        new_file_contents = { type = "string" },
        tab_name = { type = "string" },
      },
      required = { "old_file_path", "new_file_contents" },
    },
  },
  {
    name = "close_tab",
    description = "Close the active diff view tab in Neovim.",
    inputSchema = { type = "object", properties = { tab_name = { type = "string" } } },
  },
  {
    name = "closeAllDiffTabs",
    description = "Close any active diff tabs in Neovim.",
    inputSchema = { type = "object", properties = {} },
  },
  {
    name = "getCurrentSelection",
    description = "Get the active file path, cursor position, and visual selection in Neovim.",
    inputSchema = { type = "object", properties = {} },
  },
  {
    name = "getLatestSelection",
    description = "Get the most recent file and selection tracked in Neovim.",
    inputSchema = { type = "object", properties = {} },
  },
  {
    name = "getOpenEditors",
    description = "List currently open code buffers in Neovim.",
    inputSchema = { type = "object", properties = {} },
  },
  {
    name = "getWorkspaceFolders",
    description = "Get the active workspace folder(s) in Neovim.",
    inputSchema = { type = "object", properties = {} },
  },
  {
    name = "getDiagnostics",
    description = "Get LSP diagnostics for a file URI or all open buffers in Neovim.",
    inputSchema = {
      type = "object",
      properties = {
        uri = { type = "string" },
      },
    },
  },
  {
    name = "checkDocumentDirty",
    description = "Check whether a file buffer has unsaved modifications in Neovim.",
    inputSchema = {
      type = "object",
      properties = {
        filePath = { type = "string" },
      },
      required = { "filePath" },
    },
  },
  {
    name = "saveDocument",
    description = "Save a modified file buffer in Neovim.",
    inputSchema = {
      type = "object",
      properties = {
        filePath = { type = "string" },
      },
      required = { "filePath" },
    },
  },
}

local function send_rpc_result(client_id, id, result)
  if not M._server or id == nil then
    return
  end
  local ok, encoded = pcall(vim.json.encode, {
    jsonrpc = "2.0",
    id = id,
    result = result,
  })
  if ok then
    M._server:send(client_id, encoded)
  end
end

local function send_rpc_error(client_id, id, code, message)
  if not M._server or id == nil then
    return
  end
  local ok, encoded = pcall(vim.json.encode, {
    jsonrpc = "2.0",
    id = id,
    error = { code = code, message = tostring(message or "error") },
  })
  if ok then
    M._server:send(client_id, encoded)
  end
end

local function json_text_result(obj)
  local ok, s = pcall(vim.json.encode, obj)
  return {
    content = {
      { type = "text", text = ok and s or tostring(obj) },
    },
  }
end

local function find_buf_by_path(file_path)
  local target = vim.fn.fnamemodify(uri_to_path(file_path), ":p")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" and vim.fn.fnamemodify(name, ":p") == target then
        return b
      end
    end
  end
  return nil
end

local function dispatch_tool_call(client_id, req_id, name, args)
  args = type(args) == "table" and args or {}
  log.trace("ide_ws", string.format("Tool call `%s` (client=%d)", tostring(name), client_id))

  if name == "openFile" then
    local fp = uri_to_path(args.filePath or args.file_path or "")
    if fp == "" then
      send_rpc_error(client_id, req_id, -32602, "Missing filePath")
      return
    end
    local sync = require("super_harness.sync")
    local lnum = tonumber(args.startLine or args.line)
    sync.open_file(fp, lnum, 1)
    send_rpc_result(client_id, req_id, json_text_result({ success = true, filePath = fp }))
    return
  end

  if name == "openDiff" then
    local fp = uri_to_path(args.old_file_path or args.new_file_path or args.filePath or "")
    local new_contents = tostring(args.new_file_contents or args.new_contents or "")
    local tab_name = args.tab_name
    local edit_diff = require("super_harness.ui.edit_diff")
    local responded = false
    local act = edit_diff.open_mcp(fp, new_contents, {
      tab_name = tab_name,
      on_resolve = function(res)
        if responded then
          return
        end
        responded = true
        if res and res.accepted then
          send_rpc_result(client_id, req_id, {
            content = {
              { type = "text", text = "FILE_SAVED" },
              { type = "text", text = res.contents or new_contents },
            },
          })
        else
          send_rpc_result(client_id, req_id, {
            content = {
              { type = "text", text = "DIFF_REJECTED" },
              { type = "text", text = tostring(tab_name or fp) },
            },
          })
        end
      end,
    })
    if not act then
      send_rpc_error(client_id, req_id, -32000, "Failed to open edit diff in Neovim")
    end
    return
  end

  if name == "close_tab" or name == "closeAllDiffTabs" then
    local edit_diff = require("super_harness.ui.edit_diff")
    local closed = edit_diff.close({ dismiss = true })
    send_rpc_result(client_id, req_id, json_text_result({ success = true, closed = closed }))
    return
  end

  if name == "getCurrentSelection" or name == "getLatestSelection" then
    local sel = (name == "getCurrentSelection" and M.collect_selection()) or M._last_selection or M.collect_selection()
    if not sel then
      send_rpc_result(client_id, req_id, json_text_result({ success = false, message = "No active editor selection" }))
    else
      send_rpc_result(client_id, req_id, json_text_result(vim.tbl_extend("force", { success = true }, sel)))
    end
    return
  end

  if name == "getOpenEditors" then
    local active_buf = vim.api.nvim_get_current_buf()
    local tabs = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buflisted and log.is_code_buffer(b) then
        local nm = vim.api.nvim_buf_get_name(b)
        if nm ~= "" then
          local abs = vim.fn.fnamemodify(nm, ":p")
          table.insert(tabs, {
            uri = path_to_uri(abs),
            isActive = (b == active_buf),
            label = vim.fn.fnamemodify(abs, ":t"),
            languageId = vim.bo[b].filetype or "",
            isDirty = vim.bo[b].modified == true,
          })
        end
      end
    end
    send_rpc_result(client_id, req_id, json_text_result({ tabs = tabs }))
    return
  end

  if name == "getWorkspaceFolders" then
    local root = get_workspace_root()
    send_rpc_result(client_id, req_id, json_text_result({
      success = true,
      rootPath = root,
      folders = {
        {
          name = vim.fn.fnamemodify(root, ":t"),
          uri = path_to_uri(root),
          path = root,
        },
      },
    }))
    return
  end

  if name == "getDiagnostics" then
    local target_buf = (args.uri and args.uri ~= "") and find_buf_by_path(args.uri) or nil
    local sev_map = {
      [vim.diagnostic.severity.ERROR] = "Error",
      [vim.diagnostic.severity.WARN] = "Warning",
      [vim.diagnostic.severity.INFO] = "Information",
      [vim.diagnostic.severity.HINT] = "Hint",
    }
    local raw_diags = target_buf and vim.diagnostic.get(target_buf) or vim.diagnostic.get(nil)
    local by_uri = {}
    for _, d in ipairs(raw_diags) do
      local b = d.bufnr
      local nm = (b and vim.api.nvim_buf_is_valid(b)) and vim.api.nvim_buf_get_name(b) or ""
      if nm ~= "" then
        local u = path_to_uri(vim.fn.fnamemodify(nm, ":p"))
        by_uri[u] = by_uri[u] or {}
        table.insert(by_uri[u], {
          message = d.message or "",
          severity = sev_map[d.severity] or "Warning",
          source = d.source or "",
          range = {
            start = { line = d.lnum, character = d.col },
            ["end"] = { line = d.end_lnum or d.lnum, character = d.end_col or d.col },
          },
        })
      end
    end
    local out = {}
    for u, list in pairs(by_uri) do
      table.insert(out, { uri = u, diagnostics = list })
    end
    send_rpc_result(client_id, req_id, json_text_result(out))
    return
  end

  if name == "checkDocumentDirty" then
    local b = find_buf_by_path(args.filePath or "")
    send_rpc_result(client_id, req_id, json_text_result({
      success = true,
      isDirty = (b ~= nil and vim.bo[b].modified == true),
      isUntitled = false,
    }))
    return
  end

  if name == "saveDocument" then
    local b = find_buf_by_path(args.filePath or "")
    if not b then
      send_rpc_result(client_id, req_id, json_text_result({ success = false, message = "Buffer not open" }))
      return
    end
    local ok_save = pcall(vim.api.nvim_buf_call, b, function()
      vim.cmd("silent! write")
    end)
    send_rpc_result(client_id, req_id, json_text_result({ success = ok_save }))
    return
  end

  send_rpc_error(client_id, req_id, -32601, "Unknown IDE tool: " .. tostring(name))
end

local function handle_rpc_message(client_id, raw_msg)
  local ok, req = pcall(vim.json.decode, raw_msg)
  if not ok or type(req) ~= "table" then
    return
  end
  local method = req.method
  local id = req.id
  local params = type(req.params) == "table" and req.params or {}

  if method == "initialize" then
    send_rpc_result(client_id, id, {
      protocolVersion = params.protocolVersion or "2024-11-05",
      capabilities = {
        tools = { listChanged = false },
      },
      serverInfo = {
        name = "super-harness.nvim",
        version = "1.0.0",
      },
    })
  elseif method == "notifications/initialized" then
    M.broadcast_selection(true)
  elseif method == "ping" then
    send_rpc_result(client_id, id, vim.empty_dict())
  elseif method == "tools/list" then
    send_rpc_result(client_id, id, { tools = IDE_TOOLS })
  elseif method == "tools/call" then
    dispatch_tool_call(client_id, id, params.name, params.arguments)
  elseif id ~= nil then
    send_rpc_error(client_id, id, -32601, "Method not found: " .. tostring(method))
  end
end

-- =============================================================================
-- Outbound Notifications (Neovim -> Connected IDE Clients)
-- =============================================================================

--- Broadcast live `selection_changed` notification to connected IDE WebSocket clients
---@param force? boolean
---@return integer sent_clients
function M.broadcast_selection(force)
  if not M._server or not M._server.running or M._server:client_count() == 0 then
    return 0
  end
  local sel = M.collect_selection()
  if not sel then
    return 0
  end
  local key = table.concat({
    sel.filePath or "",
    tostring(sel.selection.start.line),
    tostring(sel.selection.start.character),
    tostring(sel.selection["end"].line),
    tostring(sel.selection["end"].character),
    sel.text or "",
  }, "|")
  if not force and key == M._last_sel_key then
    return 0
  end
  M._last_sel_key = key
  local ok, encoded = pcall(vim.json.encode, {
    jsonrpc = "2.0",
    method = "selection_changed",
    params = sel,
  })
  if not ok then
    return 0
  end
  return M._server:broadcast(encoded)
end

--- Push an `at_mentioned` notification directly into connected IDE clients (no terminal paste needed)
---@param file_path string
---@param start_line? integer 1-based inclusive
---@param end_line? integer 1-based inclusive
---@return integer sent_clients
function M.send_at_mention(file_path, start_line, end_line)
  if not M._server or not M._server.running or M._server:client_count() == 0 then
    return 0
  end
  if not file_path or file_path == "" then
    return 0
  end
  local abs = vim.fn.fnamemodify(uri_to_path(file_path), ":p")
  local params = {
    filePath = abs,
  }
  if tonumber(start_line) then
    params.lineStart = tonumber(start_line) - 1
    params.lineEnd = tonumber(end_line or start_line) - 1
  end
  local ok, encoded = pcall(vim.json.encode, {
    jsonrpc = "2.0",
    method = "at_mentioned",
    params = params,
  })
  if not ok then
    return 0
  end
  local n = M._server:broadcast(encoded)
  log.trace("ide_ws", string.format("Sent at_mentioned `%s` to %d client(s)", abs, n))
  return n
end

local function schedule_selection_broadcast()
  if not M._server or not M._server.running or M._server:client_count() == 0 then
    return
  end
  if uv and uv.new_timer then
    if not M._sel_timer then
      M._sel_timer = uv.new_timer()
    end
    if M._sel_timer then
      M._sel_timer:stop()
      M._sel_timer:start(80, 0, vim.schedule_wrap(function()
        M.broadcast_selection(false)
      end))
      return
    end
  end
  M.broadcast_selection(false)
end

-- =============================================================================
-- Server Lifecycle & Status
-- =============================================================================

function M.is_running()
  return M._server ~= nil and M._server.running == true
end

function M.client_count()
  return (M._server and M._server.running) and M._server:client_count() or 0
end

function M.status()
  return {
    running = M.is_running(),
    port = M._port,
    clients = M.client_count(),
    lock_path = M._lock_path,
  }
end

--- Environment variables to inject into spawned CLI sessions so Claude Code auto-connects
---@return table<string, string>
function M.env_vars()
  if not M.is_running() or not M._port then
    return {}
  end
  return {
    CLAUDE_CODE_SSE_PORT = tostring(M._port),
    ENABLE_IDE_INTEGRATION = "true",
  }
end

--- Start the native IDE WebSocket server and write the atomic lock file
---@param opts? { port?: integer, lock_dir?: string, write_lock?: boolean }
---@return boolean ok, integer|string port_or_err
function M.start(opts)
  opts = opts or {}
  if M.is_running() then
    return true, M._port
  end
  local ide_cfg = config.options.ide or {}
  if ide_cfg.enabled == false and not opts.force then
    return false, "IDE WebSocket server disabled in config"
  end

  M._auth_token = generate_token()
  local srv = ws.new_server({
    host = "127.0.0.1",
    port = opts.port or ide_cfg.port or 0,
    auth_token = M._auth_token,
    on_connect = function(cid)
      log.trace("ide_ws", string.format("IDE client #%d connected on port %d", cid, M._port or 0))
      M.broadcast_selection(true)
    end,
    on_message = function(cid, msg)
      handle_rpc_message(cid, msg)
    end,
    on_disconnect = function(cid)
      log.trace("ide_ws", string.format("IDE client #%d disconnected", cid))
    end,
  })

  local ok, port_or_err = srv:start()
  if not ok then
    return false, port_or_err
  end
  M._server = srv
  M._port = port_or_err

  if opts.write_lock ~= false and ide_cfg.write_lock ~= false then
    if opts.lock_dir then
      config.options.ide = vim.tbl_extend("force", ide_cfg, { lock_dir = opts.lock_dir })
    end
    M._lock_path = write_lock_file(M._port, M._auth_token)
  end

  M._augroup = vim.api.nvim_create_augroup("SuperHarnessIDEProtocol", { clear = true })
  vim.api.nvim_create_autocmd({ "CursorMoved", "ModeChanged", "BufEnter", "WinEnter" }, {
    group = M._augroup,
    callback = schedule_selection_broadcast,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = M._augroup,
    callback = function()
      M.stop()
    end,
  })

  log.trace("ide_ws", string.format("Started IDE WebSocket server on 127.0.0.1:%d (lock=%s)", M._port, tostring(M._lock_path)))
  return true, M._port
end

--- Stop the IDE WebSocket server and clean up lock file & timers
function M.stop()
  if M._sel_timer then
    pcall(function()
      M._sel_timer:stop()
      M._sel_timer:close()
    end)
    M._sel_timer = nil
  end
  if M._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, M._augroup)
    M._augroup = nil
  end
  if M._server then
    pcall(function() M._server:stop() end)
    M._server = nil
  end
  M._port = nil
  M._auth_token = nil
  M._last_sel_key = nil
  remove_lock_file()
end

return M
