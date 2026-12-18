local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local adapters = require("super_harness.adapters")
local backends = require("super_harness.backends")
local context = require("super_harness.context")
local sync = require("super_harness.sync")
local review = require("super_harness.review")
local inline = require("super_harness.review.inline")
local diffsplit = require("super_harness.review.diffsplit")
local quickfix = require("super_harness.review.quickfix")
local picker = require("super_harness.ui.picker")
local input = require("super_harness.ui.input")
local inline_prompt = require("super_harness.ui.inline_prompt")
local cheatsheet = require("super_harness.ui.cheatsheet")
local hud = require("super_harness.ui.hud")
local transcript = require("super_harness.ui.transcript")
local approval = require("super_harness.ui.approval")
local edit_diff = require("super_harness.ui.edit_diff")
local explorer = require("super_harness.ui.explorer")
local changes_sidebar = require("super_harness.ui.changes_sidebar")
local statusline = require("super_harness.ui.statusline")
local worktree = require("super_harness.worktree")
local verify = require("super_harness.verify")
local session_store = require("super_harness.session_store")
local ide = require("super_harness.ide")
local hooks = require("super_harness.hooks")
local keymaps = require("super_harness.utils.keymaps")

local M = {}

M.config = config
M.state = state
M.adapters = adapters
M.backends = backends
M.context = context
M.sync = sync
M.review_engine = review
M.ide = ide
M.hooks = hooks
M.explorer = explorer
M.cli = require("harness_neovim")
M._initialized = false
M._last_opts = nil

function M.install_cli(target_dir)
  return M.cli.install_cli(target_dir or config.options.rpc.bin_install_dir)
end

--- Initialize super-harness.nvim
---@param opts? table
---@return table
function M.setup(opts)
  M._last_opts = opts
  local merged = config.setup(opts)
  sync.setup()
  keymaps.setup(M)
  M._initialized = true
  return merged
end

--- Hot-reload super-harness.nvim cleanly without restarting Neovim (:SuperHarnessReload)
---@param opts? { keep_sessions?: boolean }
function M.reload(opts)
  opts = opts or {}
  local keep_sessions = opts.keep_sessions == true
  local saved_opts = M._last_opts
  local saved_file_log = vim.deepcopy(log.file_log)

  local saved_state = nil
  if keep_sessions then
    saved_state = {
      sessions = state.sessions,
      order = state.order,
      active_id = state.active_id,
      last_code_win = state.last_code_win,
      ref_file = state.ref_file,
      counters = state._counters,
    }
  else
    pcall(backends.kill_all)
  end

  pcall(sync.teardown)
  pcall(hud.close)
  pcall(transcript.close)
  pcall(approval.close)
  pcall(edit_diff.close)
  pcall(changes_sidebar.close)
  pcall(input.close, { keep_draft = false })
  pcall(inline_prompt.clear_all)
  pcall(cheatsheet.close)
  pcall(worktree.close)
  pcall(verify.stop_loop)
  pcall(diffsplit.close)
  pcall(inline.clear_all)
  if not keep_sessions then
    state.reset()
  end

  for name, _ in pairs(package.loaded) do
    if
      name == "super_harness"
      or name:match("^super_harness%.")
      or name == "harness_neovim"
      or name:match("^harness_neovim%.")
      or name == "nvim_cli"
      or name:match("^nvim_cli%.")
    then
      package.loaded[name] = nil
    end
  end

  local fresh = require("super_harness")
  fresh.setup(saved_opts)
  if saved_file_log and saved_file_log.enabled then
    local fresh_log = require("super_harness.utils.log")
    fresh.config.options.logging = fresh.config.options.logging or {}
    fresh.config.options.logging.enabled = true
    fresh_log.configure_file_log(saved_file_log)
  end

  if saved_state then
    fresh.state.sessions = saved_state.sessions or {}
    fresh.state.order = saved_state.order or {}
    fresh.state.active_id = saved_state.active_id
    fresh.state.last_code_win = saved_state.last_code_win
    fresh.state.ref_file = saved_state.ref_file
    fresh.state._counters = saved_state.counters or {}
    local fresh_win = require("super_harness.ui.window")
    for _, s in pairs(fresh.state.sessions) do
      if s and s.bufnr and vim.api.nvim_buf_is_valid(s.bufnr) then
        pcall(fresh_win.attach_term_keymaps, s)
      end
      if s and s.cwd then
        pcall(fresh.sync.watch_project, s.cwd)
      end
    end
    pcall(fresh_win.refresh_all_chrome)
  end

  -- Re-register :SuperHarness commands so new subcommands/completions take effect immediately
  vim.g.loaded_super_harness = nil
  pcall(vim.cmd, "runtime plugin/super_harness.lua")

  local fresh_log = require("super_harness.utils.log")
  fresh_log.info(keep_sessions and "super-harness.nvim reloaded cleanly (active sessions preserved)." or "super-harness.nvim reloaded cleanly.")
  return fresh
end

function M.register_adapter(name, spec)
  return adapters.register(name, spec)
end

-- =============================================================================
-- Session & Window Controls
-- =============================================================================

function M.toggle(adapter_name, opts)
  return backends.toggle(adapter_name, opts)
end

function M.open(adapter_name, opts)
  return backends.spawn(adapter_name, opts)
end

function M.resume(adapter_name, opts)
  local o = vim.tbl_extend("force", opts or {}, { resume = true, continue = true })
  return backends.spawn(adapter_name, o)
end

function M.new_session()
  vim.ui.input({ prompt = "New session name (optional): " }, function(name)
    picker.pick_adapter({ name = (name and vim.trim(name) ~= "") and vim.trim(name) or nil })
  end)
end

function M.show(id, layout, opts)
  return backends.show(id, layout, opts)
end

function M.hide(id)
  return backends.hide(id)
end

function M.set_layout(target, id)
  return backends.set_layout(target, id)
end

function M.move(target, id)
  return backends.set_layout(target, id)
end

function M.toggle_layout(id)
  return backends.toggle_layout(id)
end

function M.pick_layout(id)
  return picker.pick_layout(id)
end

function M.zoom(id)
  return backends.zoom(id)
end

function M.kill(id)
  if id == "all" then
    backends.kill_all()
    return true
  end
  return backends.kill(id)
end

function M.pick_adapter(opts)
  picker.pick_adapter(opts)
end

function M.pick_session()
  picker.pick_session()
end

function M.pick_slash()
  picker.pick_slash()
end

function M.next_session()
  return backends.cycle(1)
end

function M.prev_session()
  return backends.cycle(-1)
end

function M.save_sessions(cwd)
  return session_store.save(cwd)
end

function M.restore_sessions(cwd)
  return session_store.restore(cwd)
end

function M.inline_edit(opts)
  return inline_prompt.open(opts)
end

function M.arena()
  return worktree.open_arena_ui()
end

function M.verify(opts)
  return verify.verify_and_fix(opts)
end

function M.verify_loop(opts)
  return verify.start_loop(opts)
end

function M.stop_verify_loop()
  verify.stop_loop()
  log.info("Stopped TDD verify loop.")
end

function M.help()
  return cheatsheet.open()
end

-- =============================================================================
-- Prompting, Context Injection & Tray
-- =============================================================================

function M.send(text, opts)
  return backends.send(text, opts)
end

function M.enqueue(text, opts)
  return backends.enqueue(text, opts)
end

function M.list_queue(id)
  return backends.list_queue(id)
end

function M.clear_queue(id)
  return backends.clear_queue(id)
end

function M.send_context(kind, opts)
  opts = opts or {}
  local item
  local submit = opts.submit
  if submit == nil then
    if opts.prompt and vim.trim(opts.prompt) ~= "" then
      submit = config.options.session.auto_submit ~= false
    else
      submit = config.options.context.auto_submit == true
    end
  end

  if kind == "tray" then
    local tray = context.tray_list()
    if #tray == 0 then
      log.info("Context Tray is empty.")
      return false, "Empty tray"
    end
    local ok, err = backends.send(opts.prompt or "", {
      id = opts.id,
      context_items = tray,
      focus = opts.focus ~= false,
      submit = submit,
    })
    if ok and config.options.context.clear_tray_on_send then
      context.tray_clear()
    end
    return ok, err
  elseif kind == "selection" then
    item = context.collect_selection(opts.bufnr, opts.start_line, opts.end_line)
  elseif kind == "diagnostics" then
    item = context.collect_diagnostics(opts.bufnr, { workspace = false })
  elseif kind == "workspace_diagnostics" then
    item = context.collect_diagnostics(opts.bufnr, { workspace = true })
  elseif kind == "diff" then
    item = context.collect_git_diff({ staged = false })
  elseif kind == "staged" then
    item = context.collect_git_diff({ staged = true })
  elseif kind == "scope" then
    item = context.collect_scope(opts.bufnr)
  elseif kind == "buffers" then
    item = context.collect_buffers()
  elseif kind == "quickfix" then
    item = context.collect_quickfix()
  elseif kind == "term" or kind == "terminal" then
    item = context.collect_terminal_output()
  elseif kind == "log" or kind == "git_log" then
    item = context.collect_git_log()
  elseif kind == "test" or kind == "last_test" then
    item = context.collect_last_test()
  elseif kind == "img" or kind == "image" then
    item = context.collect_clipboard_image()
  elseif kind == "changes" then
    item = context.collect_prompt_changes({ cwd = opts.cwd })
  else
    if explorer.is_explorer_buf(opts.bufnr) then
      local exp_items = explorer.collect_items(opts.bufnr, opts.cwd)
      if #exp_items > 0 then
        if ide.client_count() > 0 then
          for _, ei in ipairs(exp_items) do
            if ei.abs_path then
              ide.send_at_mention(ei.abs_path)
            end
          end
        end
        return backends.send(opts.prompt or "", {
          id = opts.id,
          context_items = exp_items,
          focus = opts.focus ~= false,
          submit = submit,
        })
      end
    end
    item = context.collect_file(opts.bufnr)
  end

  if not item then
    log.info("No " .. tostring(kind) .. " context available.")
    return false, "No context"
  end
  return backends.send(opts.prompt or "", {
    id = opts.id,
    context_items = { item },
    focus = opts.focus ~= false,
    submit = submit,
  })
end

function M.tray_add_current(opts)
  opts = opts or {}
  if not opts.start_line and not opts.end_line and explorer.is_explorer_buf(opts.bufnr) then
    local exp_items = explorer.collect_items(opts.bufnr)
    if #exp_items > 0 then
      local added = 0
      for _, ei in ipairs(exp_items) do
        if context.tray_add(ei) then
          added = added + 1
        end
      end
      if added > 0 then
        log.info(string.format("Staged %d explorer item(s) in Context Tray.", added))
        return true
      end
      return false
    end
  end
  local item = (opts.start_line and opts.end_line)
      and context.collect_selection(opts.bufnr, opts.start_line, opts.end_line)
    or context.collect_file(opts.bufnr)
  if item and context.tray_add(item) then
    log.info(string.format("Staged in Context Tray: %s (~%s tok)", item.label, log.format_tokens(item.tokens)))
    return true
  end
  return false
end

function M.compose(opts)
  input.open(opts)
end

function M.get_ref_file(opts)
  return state.get_ref_file(opts)
end

function M.set_ref_file(bufnr_or_path)
  if type(bufnr_or_path) == "string" and bufnr_or_path ~= "" then
    local git = require("super_harness.context.git")
    local path = vim.fn.fnamemodify(bufnr_or_path, ":p")
    local rel = git.rel_path(path)
    local ref = state.set_ref_file({
      path = path,
      rel_path = rel,
      filename = vim.fn.fnamemodify(path, ":t"),
      enabled = true,
    })
    local ok_w, win_ui = pcall(require, "super_harness.ui.window")
    if ok_w and win_ui.refresh_all_chrome then
      pcall(win_ui.refresh_all_chrome)
    end
    return ref
  end
  return sync.capture_ref_file(type(bufnr_or_path) == "number" and bufnr_or_path or nil, { enabled = true })
end

function M.toggle_ref_file()
  return sync.toggle_ref_file()
end

function M.clear_ref_file()
  sync.clear_ref_file()
end

function M.insert_ref_file(id)
  local ref = state.get_ref_file({ include_disabled = true }) or sync.capture_ref_file()
  if not ref or not ref.rel_path or ref.rel_path == "" then
    log.info("No originating file reference tracked.")
    return false, "No reference file"
  end
  local sess = id and state.get(id) or state.get_active()
  local adapter = (sess and sess.adapter) or adapters.resolve_default()
  local formatted = adapters.format_file_ref(adapter, ref.rel_path)
  return backends.send(formatted, { id = sess and sess.id or id, focus = false, submit = false })
end

function M.toggle_prompt_mode(enabled)
  if enabled == nil then
    config.options.ui.nvim_prompt = not config.options.ui.nvim_prompt
  else
    config.options.ui.nvim_prompt = enabled == true
  end
  local mode_label = config.options.ui.nvim_prompt and "Neovim Prompt (full Vim keybindings)" or "Direct Terminal"
  log.info("Prompt mode: " .. mode_label)
  if config.options.ui.nvim_prompt then
    input.open()
  end
  return config.options.ui.nvim_prompt
end

function M.pick_prompt(opts)
  picker.pick_prompt(opts)
end

function M.pick_history(opts)
  picker.pick_history(opts)
end

function M.broadcast(opts)
  opts = opts or {}
  if opts.text and opts.text ~= "" then
    return backends.broadcast(opts.text, opts.session_ids, opts)
  end
  input.open(vim.tbl_extend("force", opts, { broadcast = true }))
end

-- =============================================================================
-- Review, Diffsplit, Quickfix, Comments & HUD
-- =============================================================================

function M.review()
  diffsplit.open(function()
    M.dispatch_comments()
  end)
end

function M.rewind(turn_id)
  local ok, report, turn = review.rewind_turn(turn_id)
  if ok then
    log.info(string.format(
      "Rewound to before Prompt #%d (%d restored, %d deleted)",
      turn and turn.id or 0,
      #(report.restored or {}),
      #(report.deleted or {})
    ))
    local ok_cs, cs = pcall(require, "super_harness.ui.changes_sidebar")
    if ok_cs and cs.is_open and cs.is_open() then
      cs.render()
    end
  else
    log.warn((report.errors and report.errors[1]) or "No checkpoint available to rewind.")
  end
  return ok, report
end

function M.pick_checkpoint()
  return picker.pick_checkpoint()
end

function M.next_hunk(bufnr)
  return inline.next_hunk(bufnr)
end

function M.prev_hunk(bufnr)
  return inline.prev_hunk(bufnr)
end

function M.accept_hunk(bufnr, line)
  return inline.accept_hunk(bufnr, line)
end

function M.revert_hunk(bufnr, line)
  return inline.revert_hunk(bufnr, line)
end

function M.preview_hunk(bufnr, line)
  return inline.preview_hunk(bufnr, line)
end

function M.changes_sidebar(opts)
  return changes_sidebar.toggle(opts)
end

function M.toggle_changes_sidebar(enabled)
  local cfg = config.options.ui.changes_sidebar or {}
  config.options.ui.changes_sidebar = cfg
  if enabled == nil then
    cfg.enabled = not cfg.enabled
  else
    cfg.enabled = enabled == true
  end
  if cfg.enabled then
    review.refresh_prompt_changes()
    changes_sidebar.open({ focus = false })
    log.info("Prompt Changes Sidebar enabled.")
  else
    changes_sidebar.close()
    log.info("Prompt Changes Sidebar disabled.")
  end
  return cfg.enabled
end

function M.populate_quickfix(open_qf)
  return quickfix.populate(open_qf)
end

function M.next_changed_file()
  quickfix.next_file()
end

function M.prev_changed_file()
  quickfix.prev_file()
end

function M.add_comment(opts)
  opts = opts or {}
  local buf = opts.bufnr or vim.api.nvim_get_current_buf()
  local s = opts.start_line
  local e = opts.end_line
  if not s or not e then
    local row = vim.api.nvim_win_get_cursor(0)[1]
    s, e = row, row
  end

  if opts.comment then
    return review.add_comment(buf, s, e, opts.comment)
  end

  vim.ui.input({ prompt = string.format("Review comment (L%d-L%d): ", s, e) }, function(text)
    if text and vim.trim(text) ~= "" then
      local entry = review.add_comment(buf, s, e, text)
      if entry then
        log.info(string.format("Queued review comment #%d (%d total)", entry.id, #review.list_comments()))
      end
    end
  end)
end

function M.dispatch_comments()
  local active = state.get_active()
  local payload = review.format_comments_payload(active and active.adapter or nil)
  if payload == "" then
    log.info("No review comments queued.")
    return false
  end
  local ok = backends.send(payload, { focus = true })
  if ok then
    review.clear_comments()
  end
  return ok
end

function M.delete_comment(bufnr, line)
  local n = review.remove_comment_at(bufnr, line)
  if n > 0 then
    log.info(string.format("Removed %d review comment(s) at cursor.", n))
  else
    log.info("No review comment on this line.")
  end
  return n
end

function M.clear_comments()
  local n = #review.list_comments()
  review.clear_comments()
  log.info(string.format("Cleared %d queued review comment(s).", n))
  return n
end

function M.hud(tab)
  hud.open(tab)
end

function M.transcript(opts)
  return transcript.toggle(opts)
end

function M.qa(opts)
  return transcript.toggle(opts)
end

function M.approval(opts)
  return approval.open(nil, opts)
end

local function find_awaiting_session()
  local active = state.get_active()
  if active and active.state == "awaiting_input" then
    return active
  end
  for _, s in ipairs(state.list()) do
    if s.state == "awaiting_input" then
      return s
    end
  end
  return nil
end

local function dispatch_awaiting_session(decision)
  local sess = find_awaiting_session()
  if not sess then
    return false
  end
  local ok_term, nvim_term = pcall(require, "super_harness.backends.nvim_term")
  if not ok_term or not nvim_term._get_rendered_tail then
    return false
  end
  local tail = nvim_term._get_rendered_tail(sess, 64)
  local prompt = approval.parse_prompt(tail)
  if not prompt or not prompt.is_interactive then
    return false
  end
  local cls = edit_diff.classify_options(prompt)
  local idx = decision == "accept" and (cls.accept_idx or 1) or cls.deny_idx
  local fallback = decision == "accept" and "y\r" or "n\r"
  local action
  if idx and prompt.options and prompt.options[idx] then
    if prompt.kind == "confirm" then
      action = { type = "confirm", idx = idx, send = prompt.options[idx].send or fallback }
    else
      action = { type = "select", idx = idx }
    end
  else
    action = { type = "cancel" }
  end
  if prompt.sig then
    sess._last_prompt_sig = prompt.sig
  end
  sess.state = "thinking"
  if sess._last_notify then
    sess._last_notify["attention"] = nil
  end
  local steps = approval.build_keystrokes(prompt, action)
  approval._send_steps(sess, steps)
  log.info(string.format("%s pending prompt on %s", decision == "accept" and "Accepted" or "Denied", sess.id))
  return true
end

--- Quick-accept the active edit diff, open approval popup, awaiting agent prompt, or current file edits
---@return boolean
function M.accept_diff()
  if edit_diff.is_open() then
    return edit_diff.accept()
  end
  if approval.is_open() then
    return approval.accept_quick()
  end
  if dispatch_awaiting_session("accept") then
    return true
  end
  local buf = vim.api.nvim_get_current_buf()
  if log.is_code_buffer(buf) then
    local abs = vim.api.nvim_buf_get_name(buf)
    if abs ~= "" and #inline.get_hunks(buf) > 0 then
      local rel = require("super_harness.context.git").rel_path(abs)
      review.accept_file(rel, false)
      inline.refresh_buffer(buf)
      log.info("Accepted agent edits in " .. rel)
      return true
    end
  end
  log.info("No pending edit diff or approval to accept.")
  return false
end

--- Quick-deny the active edit diff, open approval popup, awaiting agent prompt, or revert current file edits
---@return boolean
function M.deny_diff()
  if edit_diff.is_open() then
    return edit_diff.deny()
  end
  if approval.is_open() then
    return approval.deny_quick()
  end
  if dispatch_awaiting_session("deny") then
    return true
  end
  local buf = vim.api.nvim_get_current_buf()
  if log.is_code_buffer(buf) then
    local abs = vim.api.nvim_buf_get_name(buf)
    if abs ~= "" and #inline.get_hunks(buf) > 0 then
      local rel = require("super_harness.context.git").rel_path(abs)
      local ok, err = review.revert_file(abs)
      if ok then
        inline.refresh_buffer(buf)
        log.info("Reverted agent edits in " .. rel)
        return true
      end
      log.warn(err or "Revert failed")
      return false
    end
  end
  log.info("No pending edit diff or approval to deny.")
  return false
end

--- Quick-accept and allow all future edits when offered by the active edit diff
---@return boolean
function M.accept_diff_always()
  if edit_diff.is_open() then
    return edit_diff.accept_always()
  end
  return M.accept_diff()
end

--- Manually open the native side-by-side edit diff for a pending edit approval (or current changed file)
---@param id? string
---@return boolean
function M.open_edit_diff(id)
  local sess = id and state.get(id) or find_awaiting_session() or state.get_active()
  if sess and sess.backend == "nvim_term" then
    local ok_term, nvim_term = pcall(require, "super_harness.backends.nvim_term")
    if ok_term and nvim_term._get_rendered_tail then
      local tail = nvim_term._get_rendered_tail(sess, 64)
      local prompt = approval.parse_prompt(tail)
      local info = edit_diff.parse_tui_edit(tail, sess.cwd, prompt)
      if info then
        return edit_diff.open_from_tui(sess, prompt, info) ~= nil
      end
    end
  end
  local buf = vim.api.nvim_get_current_buf()
  local abs = log.is_code_buffer(buf) and vim.api.nvim_buf_get_name(buf) or ""
  if abs ~= "" then
    for _, f in ipairs(review.get_changed_files()) do
      if f.abs_path == abs then
        diffsplit.open_file_diff(f)
        return true
      end
    end
  end
  log.info("No pending file edit diff detected.")
  return false
end

function M.statusline()
  return statusline.get()
end

--- Toggle or set repo-local Markdown debug logging (.log/super-harness.md)
---@param enabled? boolean
---@return boolean enabled, string path
function M.log_toggle(enabled)
  config.options.logging = config.options.logging or {}
  local next_val
  if enabled == nil then
    next_val = not (log.file_log.enabled == true)
  else
    next_val = enabled == true
  end
  config.options.logging.enabled = next_val
  log.configure_file_log(config.options.logging)
  local path = log.get_log_path()
  if next_val then
    log.info("Debug log enabled → " .. path)
  else
    log.info("Debug log disabled.")
  end
  return next_val, path
end

--- Return the active Markdown debug log path
---@return string
function M.log_path()
  return select(1, log.get_log_path())
end

--- Open the Markdown debug log in a Neovim buffer
---@return boolean
function M.log_open()
  local path = log.get_log_path()
  if vim.fn.filereadable(path) ~= 1 then
    log.clear_log()
  end
  sync.open_file(path)
  pcall(vim.cmd, "normal! G")
  return true
end

--- Clear / reset the Markdown debug log file
---@return string path, boolean ok
function M.log_clear()
  local path, ok = log.clear_log()
  if ok then
    log.info("Cleared debug log: " .. path)
  else
    log.warn("Failed to clear debug log: " .. path)
  end
  return path, ok
end

--- Native IDE WebSocket server controls
function M.ide_start(opts)
  local ok, res = ide.start(vim.tbl_extend("force", opts or {}, { force = true }))
  if ok then
    log.info(string.format("IDE WebSocket server listening on 127.0.0.1:%d", res))
  else
    log.warn("Failed to start IDE WebSocket server: " .. tostring(res))
  end
  return ok, res
end

function M.ide_stop()
  ide.stop()
  log.info("IDE WebSocket server stopped.")
end

function M.ide_status()
  return ide.status()
end

function M.ide_mention(opts)
  opts = opts or {}
  local file = opts.file
  if not file or file == "" then
    if explorer.is_explorer_buf(opts.bufnr) then
      local paths = explorer.get_selected_paths(opts.bufnr)
      if #paths > 0 then
        local total = 0
        for _, p in ipairs(paths) do
          total = total + ide.send_at_mention(p)
        end
        return total > 0, total
      end
    end
    local buf = opts.bufnr or vim.api.nvim_get_current_buf()
    if log.is_code_buffer(buf) then
      file = vim.api.nvim_buf_get_name(buf)
    else
      local ref = state.get_ref_file({ include_disabled = true })
      file = ref and ref.path or ""
    end
  end
  if not file or file == "" then
    return false, 0
  end
  local n = ide.send_at_mention(file, opts.start_line, opts.end_line)
  return n > 0, n
end

function M.hooks_install(scope, root)
  local ok, res = hooks.install_claude_hooks(scope or "project", root)
  if ok then
    log.info("Installed Claude Code lifecycle hooks → " .. res)
  else
    log.warn("Failed to install hooks: " .. tostring(res))
  end
  return ok, res
end

function M.hooks_status()
  return hooks.status()
end

function M.diff_switch_layout(target_layout)
  if edit_diff.is_open() then
    return edit_diff.switch_layout(target_layout) ~= nil
  end
  if target_layout == "inline" or target_layout == "tab" or target_layout == "split" then
    config.options.review = config.options.review or {}
    config.options.review.edit_diff = config.options.review.edit_diff or {}
    config.options.review.edit_diff.layout = target_layout
    log.info("Edit diff default layout → " .. target_layout)
    return true
  end
  return false
end

function M.send_explorer(mode)
  if mode == "tray" then
    return M.tray_add_current()
  end
  return M.send_context("file")
end

return M
