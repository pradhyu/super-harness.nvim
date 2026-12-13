local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local adapters = require("super_harness.adapters")
local context = require("super_harness.context")
local backends = require("super_harness.backends")
local input = require("super_harness.ui.input")

local uv = vim.uv or vim.loop

local M = {}

M._buf = nil
M._win = nil
M._ns_target = vim.api.nvim_create_namespace("super_harness_inline_target")
M._ns_busy = vim.api.nvim_create_namespace("super_harness_inline_busy")
M._active_jobs = {} -- sess_id -> { buf, start_line, end_line, timer, label }
M._augroup = nil
M._hl_ready = false

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local function setup_highlights()
  if M._hl_ready then
    return
  end
  M._hl_ready = true
  vim.api.nvim_set_hl(0, "SuperHarnessInlineTarget", { link = "CursorLine", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessInlineBusy", { link = "DiagnosticInfo", default = true })
end

local function clear_target_hl(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, M._ns_target, 0, -1)
  end
end

local function stop_busy_indicator(sess_id)
  local job = M._active_jobs[sess_id]
  if not job then
    return
  end
  if job.timer then
    pcall(function()
      job.timer:stop()
      job.timer:close()
    end)
  end
  if job.buf and vim.api.nvim_buf_is_valid(job.buf) then
    vim.api.nvim_buf_clear_namespace(job.buf, M._ns_busy, 0, -1)
  end
  M._active_jobs[sess_id] = nil
end

local function ensure_idle_hook()
  if M._augroup then
    return
  end
  M._augroup = vim.api.nvim_create_augroup("SuperHarnessInlinePrompt", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = M._augroup,
    pattern = { "SuperHarnessIdle", "SuperHarnessExited" },
    callback = function(ev)
      local sid = ev and ev.data and ev.data.id
      if sid and M._active_jobs[sid] then
        local job = M._active_jobs[sid]
        local buf = job.buf
        stop_busy_indicator(sid)
        local ok_in, inline = pcall(require, "super_harness.review.inline")
        if ok_in and buf and vim.api.nvim_buf_is_valid(buf) then
          pcall(inline.refresh_buffer, buf)
          local hunks = inline.get_hunks(buf)
          if #hunks > 0 then
            log.info(string.format(
              "Inline edit finished (%d hunk%s) — <leader>av preview | <leader>ay accept | <leader>aU revert",
              #hunks,
              #hunks == 1 and "" or "s"
            ))
          end
        end
      end
    end,
  })
end

local function start_busy_indicator(sess, buf, start_line, end_line, instruction)
  local sess_id = type(sess) == "table" and sess.id or sess
  -- Non-nvim_term backends (tmux/zellij) do not emit SuperHarnessIdle; skip spinning timer to avoid leaks
  if type(sess) == "table" and sess.backend and sess.backend ~= "nvim_term" then
    return
  end
  ensure_idle_hook()
  stop_busy_indicator(sess_id)
  setup_highlights()

  local label = log.truncate((instruction or ""):gsub("\r?\n", " "), 48)
  local frame = 1
  local extmark_id = nil
  local max_frames = 600 -- ~108s safety cap so timer can never leak indefinitely
  local function render_frame()
    if not buf or not vim.api.nvim_buf_is_valid(buf) or frame > max_frames then
      stop_busy_indicator(sess_id)
      return
    end
    local total = math.max(1, vim.api.nvim_buf_line_count(buf))
    local row0 = math.min(math.max(0, start_line - 1), total - 1)
    local icon = SPINNER[((frame - 1) % #SPINNER) + 1]
    frame = frame + 1
    local ok, id = pcall(vim.api.nvim_buf_set_extmark, buf, M._ns_busy, row0, 0, {
      id = extmark_id,
      virt_lines = {
        {
          {
            string.format("  %s Agent editing L%d-L%d: %s", icon, start_line, end_line, label),
            "SuperHarnessInlineBusy",
          },
        },
      },
      virt_lines_above = true,
      priority = 30,
    })
    if ok and id then
      extmark_id = id
    end
  end

  render_frame()
  local timer = uv and uv.new_timer and uv.new_timer()
  if timer then
    timer:start(180, 180, vim.schedule_wrap(render_frame))
  end

  M._active_jobs[sess_id] = {
    buf = buf,
    start_line = start_line,
    end_line = end_line,
    label = label,
    timer = timer,
  }
end

function M.close()
  if M._target_buf then
    clear_target_hl(M._target_buf)
    M._target_buf = nil
  end
  if M._win and vim.api.nvim_win_is_valid(M._win) then
    pcall(vim.api.nvim_win_close, M._win, true)
  end
  M._win = nil
  if M._buf and vim.api.nvim_buf_is_valid(M._buf) then
    pcall(vim.api.nvim_buf_delete, M._buf, { force = true })
  end
  M._buf = nil
end

function M.clear_all()
  M.close()
  for sid, _ in pairs(vim.deepcopy(M._active_jobs)) do
    stop_busy_indicator(sid)
  end
  if M._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, M._augroup)
    M._augroup = nil
  end
end

--- Build the surgical inline-edit prompt payload
---@param adapter table
---@param item table
---@param instruction string
---@return string
function M.build_prompt(adapter, item, instruction)
  local ref = adapters.format_file_ref(adapter, item.rel_path, item.start_line, item.end_line)
  local expanded = input.expand_tokens(instruction, {
    adapter = adapter,
    bufnr = item.bufnr,
    start_line = item.start_line,
    end_line = item.end_line,
  })
  return string.format(
    "Edit %s (lines %d-%d) directly in place:\n\n%s\n\nKeep changes minimal and scoped to this region unless strictly necessary.",
    ref,
    item.start_line,
    item.end_line,
    vim.trim(expanded)
  )
end

--- Open a sleek cursor-anchored Inline Ask & Edit floating mini-bar (Cmd+K style)
---@param opts? { bufnr?: integer, start_line?: integer, end_line?: integer, initial_text?: string }
---@return integer|nil winid
function M.open(opts)
  opts = opts or {}
  M.close()
  setup_highlights()

  local source_win = vim.api.nvim_get_current_win()
  local source_buf = opts.bufnr or vim.api.nvim_get_current_buf()
  if not log.is_code_buffer(source_buf) then
    log.info("Inline Ask & Edit requires an active code buffer.")
    return nil
  end

  -- Determine target range: explicit visual range -> Treesitter enclosing scope -> current line
  local item
  if opts.start_line and opts.end_line then
    item = context.collect_selection(source_buf, opts.start_line, opts.end_line)
  else
    item = context.collect_scope(source_buf)
    if not item then
      local row = vim.api.nvim_win_get_cursor(source_win)[1]
      item = context.collect_selection(source_buf, row, row)
    end
  end
  if not item then
    return nil
  end
  item.bufnr = source_buf

  -- Highlight target lines in the code buffer while composing
  M._target_buf = source_buf
  local total = vim.api.nvim_buf_line_count(source_buf)
  for l = item.start_line, math.min(total, item.end_line) do
    pcall(vim.api.nvim_buf_set_extmark, source_buf, M._ns_target, l - 1, 0, {
      line_hl_group = "SuperHarnessInlineTarget",
      priority = 15,
    })
  end

  local active = state.get_active()
  local adapter = active and active.adapter or adapters.resolve_default()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.b[buf].super_harness_buf = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { opts.initial_text or "" })
  M._buf = buf

  local width = math.min(76, math.max(46, math.floor(vim.o.columns * 0.55)))
  local title = string.format(
    " 󰚩 Inline Edit (%s:L%d-L%d) → %s ",
    log.truncate(item.rel_path or "buffer", 28),
    item.start_line,
    item.end_line,
    active and active.id or adapter.name
  )

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "cursor",
    row = -3,
    col = 0,
    width = width,
    height = 2,
    style = "minimal",
    border = (config.options.ui and config.options.ui.float and config.options.ui.float.border) or "rounded",
    title = title,
    title_pos = "center",
    footer = " <CR> Apply in-place | <S-CR> Newline | @file | <Esc> Cancel ",
    footer_pos = "center",
  })
  M._win = win
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  -- Prefetch project files asynchronously so Insert-mode `@` completion never blocks
  input.prefetch_project_files_async(active and active.cwd or nil)

  -- Auto-grow height up to 6 lines as user types multiline instructions (skip when unchanged)
  local last_height = 2
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function()
      if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      local n = math.min(6, math.max(2, vim.api.nvim_buf_line_count(buf)))
      if n ~= last_height then
        last_height = n
        pcall(vim.api.nvim_win_set_height, win, n)
      end
    end,
  })

  -- Live @ completion in mini-bar (debounced & non-blocking)
  local comp_timer = nil
  local function run_completion()
    if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) or vim.fn.mode() ~= "i" then
      return
    end
    local row, col = unpack(vim.api.nvim_win_get_cursor(win))
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    local before = line:sub(1, col)
    local s_at = before:find("@[%w_%.%-%/]*$")
    if s_at then
      local items = input.get_completions(before:sub(s_at), {
        adapter = adapter,
        cwd = active and active.cwd or nil,
        non_blocking = true,
      })
      if #items > 0 then
        pcall(function()
          vim.bo[buf].completeopt = "menuone,noselect,noinsert"
        end)
        pcall(vim.fn.complete, s_at, items)
      end
    end
  end

  vim.api.nvim_create_autocmd("TextChangedI", {
    buffer = buf,
    callback = function()
      if uv and uv.new_timer then
        if not comp_timer then
          comp_timer = uv.new_timer()
        end
        if comp_timer then
          comp_timer:stop()
          comp_timer:start(60, 0, vim.schedule_wrap(run_completion))
          return
        end
      end
      run_completion()
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      if comp_timer then
        pcall(function()
          comp_timer:stop()
          comp_timer:close()
        end)
        comp_timer = nil
      end
    end,
  })

  local function submit()
    local instruction = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    pcall(vim.cmd, "stopinsert")
    M.close()
    if vim.api.nvim_win_is_valid(source_win) then
      pcall(vim.api.nvim_set_current_win, source_win)
    end
    if instruction == "" then
      return
    end

    local act = state.get_active()
    local target_adapter = act and act.adapter or adapters.resolve_default()
    local payload = M.build_prompt(target_adapter, item, instruction)
    local ok, err = backends.send(payload, { focus = false })
    if ok then
      local live_sess = state.get_active()
      if live_sess then
        start_busy_indicator(live_sess, source_buf, item.start_line, item.end_line, instruction)
      end
    else
      log.error("Inline edit failed: " .. tostring(err))
    end
  end

  local map_opts = { buffer = buf, silent = true }
  vim.keymap.set({ "n", "i" }, "<CR>", function()
    if vim.fn.pumvisible() == 1 then
      local keys = vim.api.nvim_replace_termcodes("<C-y>", true, false, true)
      vim.api.nvim_feedkeys(keys, "n", false)
      return
    end
    submit()
  end, map_opts)
  vim.keymap.set("i", "<S-CR>", "<CR>", map_opts)
  vim.keymap.set({ "n", "i" }, "<C-s>", submit, map_opts)
  vim.keymap.set("n", "q", M.close, map_opts)
  vim.keymap.set("n", "<Esc>", M.close, map_opts)
  vim.keymap.set("i", "<C-q>", function()
    pcall(vim.cmd, "stopinsert")
    M.close()
  end, map_opts)

  vim.cmd("startinsert!")
  return win
end

return M
