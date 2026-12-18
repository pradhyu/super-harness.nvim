local function assert_eq(a, b, msg)
  if a ~= b then
    error(string.format("FAIL [%s]: expected %s, got %s", msg or "assert_eq", vim.inspect(b), vim.inspect(a)))
  end
end

local function assert_true(v, msg)
  if not v then
    error("FAIL [" .. (msg or "assert_true") .. "]: expected truthy")
  end
end

local uv = vim.uv or vim.loop
local sh = require("super_harness")
local ws = require("super_harness.ide.ws")
local ide = require("super_harness.ide")
local hooks = require("super_harness.hooks")
local edit_diff = require("super_harness.ui.edit_diff")
local explorer = require("super_harness.ui.explorer")
local backends = require("super_harness.backends")
local state = require("super_harness.state")

local test_dir = vim.fn.tempname() .. "_ide_hooks_exp"
local lock_dir = test_dir .. "/ide_locks"
vim.fn.mkdir(lock_dir, "p")

sh.setup({
  default_keymaps = false,
  rpc = { enabled = false },
  sync = { fs_watch = false },
  ide = { enabled = false, lock_dir = lock_dir },
  notifications = { enabled = false, desktop = false },
})

-- =============================================================================
-- 1. Pure LuaJIT WebSocket RFC 6455 primitives
-- =============================================================================
-- Official RFC 6455 Section 1.3 test vector
assert_eq(
  ws.compute_accept("dGhlIHNhbXBsZSBub25jZQ=="),
  "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
  "RFC 6455 Sec-WebSocket-Accept test vector matches exactly"
)

-- Frame encode/decode: small (<126) and medium (>=126) masked client frames
local small_payload = '{"jsonrpc":"2.0","id":1,"method":"ping"}'
local small_frame = ws.encode_client_frame(small_payload, 0x1)
local f_small, rem_small = ws.decode_frame(small_frame)
assert_true(f_small ~= nil and f_small.fin == true and f_small.opcode == 0x1, "decoded small masked frame")
assert_eq(f_small.payload, small_payload, "small masked frame payload round-trip exact")
assert_eq(rem_small, "", "no trailing bytes left")

local med_payload = string.rep("abcdefghij", 30) -- 300 bytes (> 125)
local med_frame = ws.encode_client_frame(med_payload, 0x1)
local f_med, rem_med = ws.decode_frame(med_frame)
assert_true(f_med ~= nil and f_med.payload == med_payload and rem_med == "", "medium (16-bit length) masked frame round-trip exact")

-- =============================================================================
-- 2. Live Native IDE WebSocket Server (auth, lockfile, tools, openDiff, selection)
-- =============================================================================
local work_file = test_dir .. "/sample.lua"
vim.fn.writefile({ "local M = {}", "function M.hi()", "  return 'old'", "end", "return M" }, work_file)
vim.cmd("edit " .. vim.fn.fnameescape(work_file))

local ok_start, port = ide.start({ force = true, lock_dir = lock_dir, write_lock = true })
assert_true(ok_start and type(port) == "number" and port > 0, "IDE WebSocket server started on ephemeral port")

local lock_path = lock_dir .. "/" .. tostring(port) .. ".lock"
assert_eq(vim.fn.filereadable(lock_path), 1, "atomic IDE lock file created")
local lock_data = vim.json.decode(table.concat(vim.fn.readfile(lock_path), "\n"))
assert_eq(lock_data.pid, vim.fn.getpid(), "lock file records current Neovim PID")
assert_eq(lock_data.transport, "ws", "lock file transport is ws")
assert_true(type(lock_data.authToken) == "string" and #lock_data.authToken >= 32, "lock file has authToken")

local env_vars = ide.env_vars()
assert_eq(env_vars.CLAUDE_CODE_SSE_PORT, tostring(port), "env_vars exports CLAUDE_CODE_SSE_PORT")
assert_eq(env_vars.ENABLE_IDE_INTEGRATION, "true", "env_vars exports ENABLE_IDE_INTEGRATION")

-- Helper: raw TCP WebSocket test client
local function connect_ws_client(target_port, auth_header)
  local client = { sock = uv.new_tcp(), raw_buf = "", http_done = false, http_status = nil, msgs = {}, closed = false }
  local connected = false
  client.sock:connect("127.0.0.1", target_port, function(err)
    assert(not err, "TCP connect failed: " .. tostring(err))
    connected = true
    local req_lines = {
      "GET / HTTP/1.1",
      "Host: 127.0.0.1:" .. tostring(target_port),
      "Upgrade: websocket",
      "Connection: Upgrade",
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
      "Sec-WebSocket-Version: 13",
    }
    if auth_header then
      table.insert(req_lines, "x-claude-code-ide-authorization: " .. auth_header)
    end
    table.insert(req_lines, "")
    table.insert(req_lines, "")
    client.sock:write(table.concat(req_lines, "\r\n"))

    client.sock:read_start(function(rerr, chunk)
      if rerr or not chunk then
        client.closed = true
        return
      end
      client.raw_buf = client.raw_buf .. chunk
      if not client.http_done then
        local idx = client.raw_buf:find("\r\n\r\n", 1, true)
        if idx then
          local head = client.raw_buf:sub(1, idx - 1)
          client.raw_buf = client.raw_buf:sub(idx + 4)
          client.http_status = head:match("^HTTP/1%.1%s+(%d+)")
          client.http_head = head
          client.http_done = true
        end
      end
      if client.http_done then
        while true do
          local fr, rem = ws.decode_frame(client.raw_buf)
          if not fr then
            break
          end
          client.raw_buf = rem
          if fr.opcode == 0x1 then
            table.insert(client.msgs, fr.payload)
          end
        end
      end
    end)
  end)
  vim.wait(1000, function() return connected and (client.http_done or client.closed) end, 10)
  return client
end

-- 2a. Invalid auth token is rejected with 401
local bad_client = connect_ws_client(port, "wrong-token")
assert_eq(bad_client.http_status, "401", "WebSocket server rejects invalid auth token with 401")
pcall(function() bad_client.sock:close() end)

-- 2b. Valid auth token completes 101 handshake
local good_client = connect_ws_client(port, lock_data.authToken)
assert_eq(good_client.http_status, "101", "WebSocket server upgrades valid client with 101")
assert_true(good_client.http_head:find("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", 1, true) ~= nil, "handshake returns valid Sec-WebSocket-Accept")
vim.wait(300, function() return ide.client_count() == 1 end, 10)
assert_eq(ide.client_count(), 1, "IDE server reports 1 connected client")

local function send_rpc(tbl)
  good_client.sock:write(ws.encode_client_frame(vim.json.encode(tbl), 0x1))
end

local function wait_for_rpc_id(target_id)
  local found = nil
  vim.wait(1000, function()
    for _, raw in ipairs(good_client.msgs) do
      local ok, dec = pcall(vim.json.decode, raw)
      if ok and type(dec) == "table" and dec.id == target_id then
        found = dec
        return true
      end
    end
    return false
  end, 10)
  return found
end

-- 2c. initialize + tools/list + getOpenEditors + getCurrentSelection
send_rpc({ jsonrpc = "2.0", id = 1, method = "initialize", params = { protocolVersion = "2024-11-05" } })
local init_resp = wait_for_rpc_id(1)
assert_true(init_resp ~= nil and init_resp.result.serverInfo.name == "super-harness.nvim", "initialize returned serverInfo")

send_rpc({ jsonrpc = "2.0", id = 2, method = "tools/list", params = {} })
local tools_resp = wait_for_rpc_id(2)
assert_true(tools_resp ~= nil and #tools_resp.result.tools >= 8, "tools/list returned IDE tool definitions")

send_rpc({ jsonrpc = "2.0", id = 3, method = "tools/call", params = { name = "getOpenEditors", arguments = {} } })
local eds_resp = wait_for_rpc_id(3)
assert_true(eds_resp ~= nil and eds_resp.result.content[1].text:find("sample.lua", 1, true) ~= nil, "getOpenEditors lists sample.lua")

-- 2d. openDiff over WebSocket -> user edits right pane & accepts -> receives FILE_SAVED + edited contents
send_rpc({
  jsonrpc = "2.0",
  id = 4,
  method = "tools/call",
  params = {
    name = "openDiff",
    arguments = {
      old_file_path = work_file,
      new_file_contents = "local M = {}\nfunction M.hi()\n  return 'new'\nend\nreturn M",
      tab_name = "sample.lua",
    },
  },
})
vim.wait(1000, function() return edit_diff.is_open() end, 10)
assert_true(edit_diff.is_open(), "WebSocket openDiff opened native edit diff in Neovim")
local ws_act = edit_diff.get_active()
vim.api.nvim_buf_set_lines(ws_act.right_buf, 0, -1, false, { "local M = {}", "function M.hi()", "  return 'user-tweaked'", "end", "return M" })
assert_true(sh.accept_diff(), "user accepted WebSocket openDiff")
local diff_acc_resp = wait_for_rpc_id(4)
assert_true(diff_acc_resp ~= nil, "WebSocket client received openDiff accept response")
assert_eq(diff_acc_resp.result.content[1].text, "FILE_SAVED", "openDiff accept returns FILE_SAVED")
assert_true(diff_acc_resp.result.content[2].text:find("user-tweaked", 1, true) ~= nil, "openDiff accept returns user-edited contents")

-- 2e. openDiff over WebSocket -> user denies -> receives DIFF_REJECTED
send_rpc({
  jsonrpc = "2.0",
  id = 5,
  method = "tools/call",
  params = {
    name = "openDiff",
    arguments = {
      old_file_path = work_file,
      new_file_contents = "bad code",
      tab_name = "sample.lua",
    },
  },
})
vim.wait(1000, function() return edit_diff.is_open() end, 10)
assert_true(sh.deny_diff(), "user denied WebSocket openDiff")
local diff_den_resp = wait_for_rpc_id(5)
assert_true(diff_den_resp ~= nil and diff_den_resp.result.content[1].text == "DIFF_REJECTED", "openDiff deny returns DIFF_REJECTED")

-- 2f. Outbound at_mentioned & selection_changed notifications
local msg_count_before = #good_client.msgs
local sent_n = ide.send_at_mention(work_file, 2, 4)
assert_eq(sent_n, 1, "send_at_mention sent to 1 client")
vim.wait(500, function() return #good_client.msgs > msg_count_before end, 10)
local got_mention = false
for i = msg_count_before + 1, #good_client.msgs do
  local ok, dec = pcall(vim.json.decode, good_client.msgs[i])
  if ok and dec.method == "at_mentioned" and dec.params.filePath == work_file and dec.params.lineStart == 1 and dec.params.lineEnd == 3 then
    got_mention = true
  end
end
assert_true(got_mention, "WebSocket client received structured at_mentioned notification")

pcall(function() good_client.sock:close() end)
ide.stop()
assert_eq(vim.fn.filereadable(lock_path), 0, "ide.stop() cleaned up lock file")

-- =============================================================================
-- 3. In-Buffer Virtual Diff Preview (layout = "inline") + live S/I layout toggle
-- =============================================================================
vim.cmd("edit " .. vim.fn.fnameescape(work_file))
local prev_wb = vim.wo[0].winbar
local inline_resolved = nil
local in_act = edit_diff.open({
  mode = "mcp",
  layout = "inline",
  file_path = work_file,
  filename = "sample.lua",
  orig_lines = { "local M = {}", "function M.hi()", "  return 'old'", "end", "return M" },
  proposed_lines = { "local M = {}", "function M.hi()", "  return 'inline-preview'", "end", "return M" },
  on_resolve = function(res)
    inline_resolved = res
  end,
})
assert_true(in_act ~= nil and edit_diff.is_open() and in_act.layout == "inline", "opened in-buffer virtual diff preview")
local extmarks = vim.api.nvim_buf_get_extmarks(in_act.inline_buf, edit_diff._inline_ns, 0, -1, { details = true })
assert_true(#extmarks >= 2, "inline virtual diff rendered deletion highlight and addition virt_lines extmarks")
assert_true(vim.wo[in_act.inline_win].winbar:find("PROPOSED [sample.lua]", 1, true) ~= nil, "inline preview winbar shows PROPOSED [sample.lua]")

-- Toggle inline -> side-by-side tab without resolving
local switched = edit_diff.switch_layout("tab")
assert_true(switched ~= nil and switched.layout == "tab" and inline_resolved == nil, "switched inline -> tab without prematurely resolving")
assert_true(vim.wo[switched.left_win].diff and vim.wo[switched.right_win].diff, "switched tab panes are in diff mode")

-- Toggle tab -> inline back and accept
local back_inline = edit_diff.switch_layout("inline")
assert_true(back_inline ~= nil and back_inline.layout == "inline" and inline_resolved == nil, "switched tab -> inline without losing pending edit")
assert_true(sh.accept_diff(), "accepted inline virtual diff")
assert_true(not edit_diff.is_open(), "inline diff closed after accept")
assert_true(inline_resolved ~= nil and inline_resolved.accepted == true, "inline accept invoked on_resolve with accepted=true")
assert_eq(vim.wo[0].winbar, prev_wb, "inline diff restored original window winbar")
local leftover_marks = vim.api.nvim_buf_get_extmarks(back_inline.inline_buf, edit_diff._inline_ns, 0, -1, {})
assert_eq(#leftover_marks, 0, "inline diff cleared all virtual diff extmarks on close")

-- =============================================================================
-- 4. Lifecycle Hook Bridge (PreToolUse / PostToolUse / Notification / Stop + install)
-- =============================================================================
local mock_sess = {
  id = "claude#hooktest",
  adapter = { name = "claude", label = "Claude", icon = "󱜙" },
  backend = "nvim_term",
  cwd = test_dir,
  state = "idle",
  last_activity = os.time(),
}
state.add(mock_sess)
state.set_active(mock_sess.id)

local r1 = hooks.on_event({ hook_event_name = "PreToolUse", tool_name = "Edit", super_harness_id = mock_sess.id })
assert_eq(r1.handled, "PreToolUse", "PreToolUse handled")
assert_eq(mock_sess.state, "executing", "PreToolUse sets session state to executing")

local r2 = hooks.on_event({ hook_event_name = "Notification", message = "Approve Edit?", super_harness_id = mock_sess.id })
assert_eq(r2.handled, "Notification", "Notification handled")
assert_eq(mock_sess.state, "awaiting_input", "Notification sets session state to awaiting_input")

local r3 = hooks.on_event({ hook_event_name = "Stop", super_harness_id = mock_sess.id })
assert_eq(r3.handled, "Stop", "Stop handled")
assert_eq(mock_sess.state, "idle", "Stop transitions session back to idle")

local json_res = vim.json.decode(hooks.on_event_json('{"hook_event_name":"PostToolUse","tool_name":"Write"}'))
assert_eq(json_res.ok, true, "on_event_json parses and handles PostToolUse")

-- Install Claude hooks merges cleanly into .claude/settings.local.json without clobbering existing keys
local settings_dir = test_dir .. "/.claude"
vim.fn.mkdir(settings_dir, "p")
vim.fn.writefile({ '{"customKey":"keepMe"}' }, settings_dir .. "/settings.local.json")
local ok_inst, installed_path = hooks.install_claude_hooks("project", test_dir)
assert_true(ok_inst, "install_claude_hooks succeeded")
local merged_settings = vim.json.decode(table.concat(vim.fn.readfile(installed_path), "\n"))
assert_eq(merged_settings.customKey, "keepMe", "install_claude_hooks preserves existing settings keys")
assert_true(merged_settings.hooks.PreToolUse ~= nil and merged_settings.hooks.Stop ~= nil, "install_claude_hooks registers PreToolUse & Stop hooks")
state.remove(mock_sess.id)

-- =============================================================================
-- 5. File-Explorer Context Integration (netrw & mocked neo-tree/oil/snacks)
-- =============================================================================
local exp_buf = vim.api.nvim_create_buf(false, true)
vim.bo[exp_buf].filetype = "netrw"
vim.api.nvim_buf_set_var(exp_buf, "netrw_curdir", test_dir)
vim.api.nvim_buf_set_lines(exp_buf, 0, -1, false, { "sample.lua" })
vim.api.nvim_win_set_buf(0, exp_buf)
vim.api.nvim_win_set_cursor(0, { 1, 0 })

assert_true(explorer.is_explorer_buf(exp_buf), "detected netrw explorer buffer")
local exp_paths = explorer.get_selected_paths(exp_buf)
assert_eq(#exp_paths, 1, "extracted 1 path from netrw")
assert_eq(exp_paths[1], work_file, "extracted sample.lua absolute path from netrw")

sh.context.tray_clear()
assert_true(sh.tray_add_current({ bufnr = exp_buf }), "tray_add_current staged explorer item into Context Tray")
assert_eq(#sh.context.tray_list(), 1, "Context Tray contains 1 staged explorer item")

local orig_send = backends.send
local sent_exp = nil
backends.send = function(text, opts)
  sent_exp = { text = text, opts = opts }
  return true, nil
end
local ok_exp_send = sh.send_context("file", { bufnr = exp_buf, focus = false })
backends.send = orig_send
assert_true(ok_exp_send and sent_exp ~= nil, "send_context('file') sends highlighted explorer file")
assert_eq(#sent_exp.opts.context_items, 1, "sent 1 explorer context item")
assert_eq(sent_exp.opts.context_items[1].abs_path, work_file, "explorer context item points to sample.lua")

pcall(vim.api.nvim_buf_delete, exp_buf, { force = true })
vim.fn.delete(test_dir, "rf")
print("🎉 ALL IDE WEBSOCKET, HOOKS, INLINE DIFF & EXPLORER TESTS PASSED!")
