local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local adapters = require("super_harness.adapters")
local context = require("super_harness.context")
local git = require("super_harness.context.git")
local backends = require("super_harness.backends")
local picker = require("super_harness.ui.picker")
local sync = require("super_harness.sync")
local window = require("super_harness.ui.window")

local uv = vim.uv or vim.loop

local M = {}

M._buf = nil
M._win = nil
M._draft = nil
M._files_cache = { root = nil, ts = 0, files = {} }
M._files_inflight = {} -- root -> boolean
local FILES_CACHE_TTL_MS = 60000

local BUILTIN_TOKENS = {
  { tok = "@file", desc = "Active file reference" },
  { tok = "@this", desc = "Active file path reference" },
  { tok = "@sel", desc = "Visual selection with line range" },
  { tok = "@scope", desc = "Treesitter enclosing function/class" },
  { tok = "@diag", desc = "Active buffer LSP diagnostics" },
  { tok = "@wdiag", desc = "Workspace LSP diagnostics" },
  { tok = "@diff", desc = "Unstaged git diff" },
  { tok = "@staged", desc = "Staged git diff" },
  { tok = "@bufs", desc = "All open listed buffers" },
  { tok = "@qf", desc = "Quickfix list" },
  { tok = "@term", desc = "Recent non-harness terminal output" },
  { tok = "@log", desc = "Recent git commits (git log -n 10)" },
  { tok = "@test", desc = "Last verification / test run output" },
  { tok = "@img", desc = "Paste screenshot image from clipboard" },
  { tok = "@changes", desc = "Files changed in current prompt" },
  { tok = "@tray", desc = "Staged Context Tray items" },
}

local function now_ms()
  if uv and uv.now then
    return uv.now()
  end
  return os.time() * 1000
end

--- Simple subsequence fuzzy match (case-insensitive) returning a score (nil if no match)
---@param haystack string
---@param needle string
---@return integer|nil score
local function fuzzy_score(haystack, needle)
  if not needle or needle == "" then
    return 100
  end
  local h = haystack:lower()
  local n = needle:lower()
  if h == n then
    return 1000
  end
  if vim.startswith(h, n) then
    return 800 - #h
  end
  local idx = h:find(n, 1, true)
  if idx then
    return 600 - idx - math.floor(#h / 4)
  end
  -- Subsequence match
  local pos = 1
  local gaps = 0
  for i = 1, #n do
    local ch = n:sub(i, i)
    local found = h:find(ch, pos, true)
    if not found then
      return nil
    end
    gaps = gaps + (found - pos)
    pos = found + 1
  end
  return math.max(1, 300 - gaps - math.floor(#h / 4))
end

--- Asynchronously prefetch project files using `git ls-files` so Insert-mode `@` completion never blocks
---@param root? string
---@param max_files? integer
---@param cb? fun(files: string[])
function M.prefetch_project_files_async(root, max_files, cb)
  local dir = root or git.project_root()
  if not dir or dir == "" then
    if cb then
      cb({})
    end
    return
  end
  local ts = now_ms()
  if M._files_cache.root == dir and (ts - M._files_cache.ts) < FILES_CACHE_TTL_MS then
    if cb then
      cb(M._files_cache.files)
    end
    return
  end
  if M._files_inflight[dir] then
    return
  end
  local limit = max_files or 500
  local git_root = git.git_root(dir)
  if git_root then
    M._files_inflight[dir] = true
    log.system_async(
      { "git", "-C", git_root, "ls-files", "--cached", "--others", "--exclude-standard" },
      { timeout = 2500 },
      function(out, code)
        M._files_inflight[dir] = nil
        if code == 0 and out and out ~= "" then
          local files = {}
          for line in out:gmatch("[^\r\n]+") do
            if line ~= "" then
              table.insert(files, line)
              if #files >= limit then
                break
              end
            end
          end
          M._files_cache = { root = dir, ts = now_ms(), files = files }
          if cb then
            cb(files)
          end
        end
      end
    )
  end
end

--- Collect project files (cached for 60s; uses git ls-files with uv.fs_scandir fallback)
---@param root? string
---@param max_files? integer
---@param opts? { non_blocking?: boolean }
---@return string[]
function M.collect_project_files(root, max_files, opts)
  local dir = root or git.project_root()
  if not dir or dir == "" then
    return {}
  end
  local ts = now_ms()
  if M._files_cache.root == dir and (ts - M._files_cache.ts) < FILES_CACHE_TTL_MS then
    return M._files_cache.files
  end
  -- Non-blocking path for Insert-mode completion: return cached files immediately and refresh asynchronously
  if opts and opts.non_blocking then
    M.prefetch_project_files_async(dir, max_files)
    if M._files_cache.root == dir then
      return M._files_cache.files
    end
    return {}
  end

  local limit = max_files or 500
  local files = {}

  local git_root = git.git_root(dir)
  if git_root then
    local out, code = log.system({ "git", "-C", git_root, "ls-files", "--cached", "--others", "--exclude-standard" }, { timeout = 2500 })
    if code == 0 and out and out ~= "" then
      for line in out:gmatch("[^\r\n]+") do
        if line ~= "" then
          table.insert(files, line)
          if #files >= limit then
            break
          end
        end
      end
    end
  end

  if #files == 0 and uv and uv.fs_scandir then
    local ignore = { [".git"] = true, ["node_modules"] = true, ["target"] = true, ["dist"] = true, ["build"] = true }
    local queue = { { path = dir, rel = "", depth = 0 } }
    local head = 1
    while head <= #queue and #files < limit do
      local cur = queue[head]
      head = head + 1
      local fd = uv.fs_scandir(cur.path)
      if fd then
        while #files < limit do
          local name, ftype = uv.fs_scandir_next(fd)
          if not name then
            break
          end
          if not ignore[name] and name:sub(1, 1) ~= "." then
            local rel = cur.rel ~= "" and (cur.rel .. "/" .. name) or name
            local full = cur.path .. "/" .. name
            if not ftype then
              local st = uv.fs_stat(full)
              ftype = st and st.type or nil
            end
            if ftype == "directory" and cur.depth < 4 then
              table.insert(queue, { path = full, rel = rel, depth = cur.depth + 1 })
            elseif ftype == "file" then
              table.insert(files, rel)
            end
          end
        end
      end
    end
  end

  M._files_cache = { root = dir, ts = ts, files = files }
  return files
end

--- Build Vim complete-items for `@...` (tokens, open buffers, project files) or `/...` (slash commands)
---@param prefix string
---@param opts? { adapter?: table, cwd?: string, max_items?: integer }
---@return table[]
function M.get_completions(prefix, opts)
  opts = opts or {}
  local max_items = opts.max_items or 30
  local items = {}

  if not prefix or prefix == "" then
    return items
  end

  if prefix:sub(1, 1) == "/" then
    local adapter = opts.adapter or (state.get_active() and state.get_active().adapter) or adapters.resolve_default()
    local needle = prefix:sub(2)
    for _, cmd in ipairs((adapter and adapter.slash_commands) or {}) do
      local sc = fuzzy_score(cmd:sub(2), needle)
      if sc then
        table.insert(items, {
          word = cmd .. " ",
          abbr = cmd,
          menu = "[slash]",
          kind = "C",
          _score = sc + 200,
        })
      end
    end
  elseif prefix:sub(1, 1) == "@" then
    local needle = prefix:sub(2)
    local seen = {}

    -- 1. Built-in context tokens
    for _, t in ipairs(BUILTIN_TOKENS) do
      local sc = fuzzy_score(t.tok:sub(2), needle)
      if sc then
        table.insert(items, {
          word = t.tok .. " ",
          abbr = t.tok,
          menu = "[token] " .. t.desc,
          kind = "K",
          _score = sc + 400,
        })
        seen[t.tok] = true
      end
    end

    -- 2. Open listed code buffers (prioritized above general project files)
    local root = opts.cwd or git.project_root()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buflisted and log.is_code_buffer(b) then
        local name = vim.api.nvim_buf_get_name(b)
        if name ~= "" then
          local rel = git.rel_path(name, root)
          local key = "@" .. rel
          if not seen[key] then
            local sc = fuzzy_score(rel, needle)
            if sc then
              table.insert(items, {
                word = key .. " ",
                abbr = key,
                menu = "[buffer]",
                kind = "B",
                _score = sc + 200,
              })
              seen[key] = true
            end
          end
        end
      end
    end

    -- 3. Project files
    for _, rel in ipairs(M.collect_project_files(root, nil, { non_blocking = opts.non_blocking })) do
      local key = "@" .. rel
      if not seen[key] then
        local sc = fuzzy_score(rel, needle)
        if sc then
          table.insert(items, {
            word = key .. " ",
            abbr = key,
            menu = "[file]",
            kind = "F",
            _score = sc,
          })
          seen[key] = true
        end
      end
    end
  end

  table.sort(items, function(a, b)
    if a._score ~= b._score then
      return a._score > b._score
    end
    return a.abbr < b.abbr
  end)

  local out = {}
  for i = 1, math.min(#items, max_items) do
    local it = items[i]
    table.insert(out, {
      word = it.word,
      abbr = it.abbr,
      menu = it.menu,
      kind = it.kind,
    })
  end
  return out
end

--- Expand inline @-tokens inside a composed prompt
---@param raw string
---@param opts? { adapter?: table, bufnr?: integer, start_line?: integer, end_line?: integer }
---@return string expanded, table[] attached
function M.expand_tokens(raw, opts)
  opts = opts or {}
  local adapter = opts.adapter or adapters.resolve_default()
  local bufnr = opts.bufnr
  local extra = {}

  local include_filepath = config.options.context.include_filepath ~= false

  local token_map = {
    file = function()
      local item = context.collect_file(bufnr)
      if item then
        if item.ref_only and item.rel_path then
          return adapters.format_file_ref(adapter, item.rel_path)
        end
        table.insert(extra, item)
        return include_filepath and (item.rel_path or "") or ""
      end
      return ""
    end,
    this = function()
      local item = context.collect_file(bufnr)
      return (item and item.rel_path) and adapters.format_file_ref(adapter, item.rel_path) or ""
    end,
    sel = function()
      local item = context.collect_selection(bufnr, opts.start_line, opts.end_line)
      if item then
        local ref_only_sel = config.options.context.ref_only_for_selection ~= false
        if ref_only_sel and include_filepath and item.has_file ~= false and item.rel_path and item.rel_path ~= "" then
          local ref = adapters.format_file_ref(adapter, item.rel_path, item.start_line, item.end_line)
          local n = item.line_count or math.max(1, (item.end_line or 1) - (item.start_line or 1) + 1)
          local unit = n == 1 and "line" or "lines"
          return string.format("[Copied %d %s from %s]", n, unit, ref)
        end
        table.insert(extra, item)
        return include_filepath and adapters.format_file_ref(adapter, item.rel_path or "", item.start_line, item.end_line) or ""
      end
      return ""
    end,
    scope = function()
      local item = context.collect_scope(bufnr)
      if item then
        table.insert(extra, item)
        return include_filepath and adapters.format_file_ref(adapter, item.rel_path or "", item.start_line, item.end_line) or ""
      end
      return ""
    end,
    diag = function()
      local item = context.collect_diagnostics(bufnr)
      if item then
        table.insert(extra, item)
        return "(buffer diagnostics attached)"
      end
      return "(no diagnostics)"
    end,
    wdiag = function()
      local item = context.collect_diagnostics(bufnr, { workspace = true })
      if item then
        table.insert(extra, item)
        return "(workspace diagnostics attached)"
      end
      return "(no workspace diagnostics)"
    end,
    diff = function()
      local item = context.collect_git_diff({ staged = false })
      if item then
        table.insert(extra, item)
        return "(unstaged git diff attached)"
      end
      return "(no unstaged diff)"
    end,
    staged = function()
      local item = context.collect_git_diff({ staged = true })
      if item then
        table.insert(extra, item)
        return "(staged git diff attached)"
      end
      return "(no staged diff)"
    end,
    bufs = function()
      local item = context.collect_buffers()
      if item then
        table.insert(extra, item)
        return "(open buffers attached)"
      end
      return ""
    end,
    qf = function()
      local item = context.collect_quickfix()
      if item then
        table.insert(extra, item)
        return "(quickfix list attached)"
      end
      return "(empty quickfix)"
    end,
    term = function()
      local item = context.collect_terminal_output()
      if item then
        table.insert(extra, item)
        return "(recent terminal output attached)"
      end
      return "(no terminal output)"
    end,
    log = function()
      local item = context.collect_git_log()
      if item then
        table.insert(extra, item)
        return "(recent git log attached)"
      end
      return "(no git log)"
    end,
    test = function()
      local item = context.collect_last_test()
      if item then
        table.insert(extra, item)
        return "(last test output attached)"
      end
      return "(no test run recorded)"
    end,
    img = function()
      local item = context.collect_clipboard_image()
      if item and item.rel_path then
        return "@" .. item.rel_path
      end
      return "(no clipboard image)"
    end,
    changes = function()
      local item = context.collect_prompt_changes()
      if item then
        table.insert(extra, item)
        return "(prompt file changes attached)"
      end
      return "(no prompt file changes)"
    end,
    tray = function()
      for _, titem in ipairs(context.tray_list()) do
        table.insert(extra, titem)
      end
      return "(context tray attached)"
    end,
  }

  local expanded = (raw or ""):gsub("@([%w_]+)", function(tok)
    return token_map[tok] and token_map[tok]() or ("@" .. tok)
  end)

  if #extra > 0 then
    expanded = adapters.format_payload(adapter, expanded, extra)
  end
  return vim.trim(expanded), extra
end

--- Prepend the active `[filename]` source file reference (formatted via adapter, e.g. `@path/to/file`)
--- unless disabled, already present in the prompt, or the prompt is a `/slash` command.
---@param expanded string
---@param raw string
---@param opts? { adapter?: table, ref?: table|nil, attach_ref?: boolean }
---@return string
function M.apply_ref_file(expanded, raw, opts)
  opts = opts or {}
  if opts.attach_ref == false then
    return expanded
  end
  if config.options.context.keep_source_file_ref == false or config.options.context.auto_attach_ref_in_composer == false then
    return expanded
  end
  local trimmed_raw = vim.trim(raw or "")
  local trimmed_exp = vim.trim(expanded or "")
  if trimmed_exp == "" or trimmed_raw:sub(1, 1) == "/" then
    return expanded
  end
  local ref = opts.ref
  if ref == nil then
    ref = state.get_ref_file()
  end
  if not ref or ref.enabled == false or not ref.rel_path or ref.rel_path == "" then
    return expanded
  end
  local adapter = opts.adapter or adapters.resolve_default()
  local formatted = adapters.format_file_ref(adapter, ref.rel_path)
  if trimmed_exp:find(formatted, 1, true) or trimmed_exp:find(ref.rel_path, 1, true) then
    return expanded
  end
  return adapters.format_payload(adapter, trimmed_exp, {
    {
      kind = "file",
      rel_path = ref.rel_path,
      ref_only = true,
    },
  })
end

function M.get_draft()
  return M._draft
end

function M.set_draft(text)
  if type(text) == "string" and vim.trim(text) ~= "" then
    M._draft = text
  else
    M._draft = nil
  end
end

function M.clear_draft()
  M._draft = nil
end

function M.clear()
  M._draft = nil
  if M._buf and vim.api.nvim_buf_is_valid(M._buf) then
    vim.api.nvim_buf_set_lines(M._buf, 0, -1, false, { "" })
    if M._win and vim.api.nvim_win_is_valid(M._win) then
      pcall(vim.api.nvim_win_set_cursor, M._win, { 1, 0 })
    end
  end
end

---@param opts? { keep_draft?: boolean }
function M.close(opts)
  opts = opts or {}
  local pc = (config.options.ui and config.options.ui.prompt_composer) or {}
  if opts.keep_draft and pc.save_draft ~= false and M._buf and vim.api.nvim_buf_is_valid(M._buf) then
    local raw = table.concat(vim.api.nvim_buf_get_lines(M._buf, 0, -1, false), "\n")
    if vim.trim(raw) ~= "" then
      M._draft = raw
    else
      M._draft = nil
    end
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

--- Open Neovim Prompt Composer (full Vim keybindings, motions, :commands, live @/ completion, draft restore, queueing)
---@param opts? { initial_text?: string, bufnr?: integer, start_line?: integer, end_line?: integer, include_tray?: boolean, broadcast?: boolean, layout?: string }
function M.open(opts)
  opts = opts or {}
  M.close({ keep_draft = false })

  -- Auto-attach a recent visual selection from a code buffer if none was explicitly provided
  if not opts.start_line and not opts.end_line and not opts.initial_text then
    if config.options.context.auto_send_selection_on_focus ~= false then
      local timeout = config.options.context.auto_send_selection_timeout_ms or 5000
      local pending = state.consume_pending_selection(timeout)
      if pending then
        opts.bufnr = pending.bufnr
        opts.start_line = pending.start_line
        opts.end_line = pending.end_line
      end
    end
  end

  local cur_buf = vim.api.nvim_get_current_buf()
  if opts.bufnr and vim.api.nvim_buf_is_valid(opts.bufnr) and log.is_code_buffer(opts.bufnr) then
    sync.capture_ref_file(opts.bufnr, { preserve_disabled = true })
  elseif log.is_code_buffer(cur_buf) then
    sync.capture_ref_file(cur_buf, { preserve_disabled = true })
  elseif not state.get_ref_file({ include_disabled = true }) then
    sync.capture_ref_file(nil, { preserve_disabled = true })
  end

  local source_buf = opts.bufnr or cur_buf
  if not log.is_code_buffer(source_buf) then
    local tracked = state.get_ref_file({ include_disabled = true })
    if tracked and tracked.bufnr and vim.api.nvim_buf_is_valid(tracked.bufnr) then
      source_buf = tracked.bufnr
    end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.b[buf].super_harness_buf = true
  M._buf = buf

  local active = state.get_active()
  local adapter = active and active.adapter or adapters.resolve_default()
  local pc = config.options.ui.prompt_composer or {}

  local restored_draft = false
  local init_lines = { "" }
  if opts.initial_text and opts.initial_text ~= "" then
    init_lines = vim.split(opts.initial_text, "\n", { plain = true })
  elseif opts.start_line and opts.end_line then
    local sel_item = context.collect_selection(source_buf, opts.start_line, opts.end_line)
    if
      sel_item
      and config.options.context.ref_only_for_selection ~= false
      and config.options.context.include_filepath ~= false
      and sel_item.has_file ~= false
    then
      local ref = adapters.format_file_ref(adapter, sel_item.rel_path, sel_item.start_line, sel_item.end_line)
      local n = sel_item.line_count or math.max(1, sel_item.end_line - sel_item.start_line + 1)
      local unit = n == 1 and "line" or "lines"
      init_lines = { string.format("[Copied %d %s from %s] ", n, unit, ref), "" }
    else
      init_lines = { "@sel", "" }
    end
  elseif opts.include_tray and #context.tray_list() > 0 then
    init_lines = { "@tray", "" }
  elseif pc.save_draft ~= false and M._draft and vim.trim(M._draft) ~= "" then
    init_lines = vim.split(M._draft, "\n", { plain = true })
    restored_draft = true
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, init_lines)

  local layout = opts.layout or pc.layout or "float"
  local cur_win_cfg = vim.api.nvim_win_get_config(0)
  if layout == "bottom" and cur_win_cfg and cur_win_cfg.relative ~= "" then
    layout = "float"
  end

  local target_name = active and active.id or adapter.name
  local tray_n = #context.tray_list()
  local tray_hint = tray_n > 0 and string.format(" | Tray: %d (%s tok)", tray_n, log.format_tokens(context.tray_tokens())) or ""
  local queued_n = #backends.list_queue(active and active.id or nil)
  local queue_hint = queued_n > 0 and string.format(" | Queue: %d", queued_n) or ""
  local clear_key = pc.clear_key or "<C-x>"
  local queue_key = pc.queue_key or "<C-e>"
  local history_key = pc.history_key
  if history_key == nil then
    history_key = "<C-r>"
  end
  local toggle_ref_key = (config.options.keymaps or {}).toggle_ref
  if toggle_ref_key == nil then
    toggle_ref_key = "<M-t>"
  end
  local toggle_ref_label = type(toggle_ref_key) == "table" and (toggle_ref_key[1] or "") or tostring(toggle_ref_key or "")
  local hist_hint = (history_key and history_key ~= "") and string.format(" | %s History", history_key) or ""
  local ref_hint = (toggle_ref_label ~= "" and config.options.context.keep_source_file_ref ~= false)
      and string.format(" | %s Ref", toggle_ref_label)
    or ""

  local function composer_title()
    local badge = (opts.attach_ref ~= false and config.options.context.auto_attach_ref_in_composer ~= false)
        and window.get_ref_badge_text()
      or nil
    local ref_tag = badge and ("  " .. badge) or ""
    return string.format(" 󰚩 Prompt Composer (Vim) → %s%s%s%s ", target_name, ref_tag, tray_hint, queue_hint)
  end

  local win
  if layout == "bottom" then
    local h = math.max(4, pc.height or 8)
    vim.cmd("belowright " .. h .. "split")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  else
    local cols = vim.o.columns
    local lines = vim.o.lines - vim.o.cmdheight
    local width = math.max(58, math.floor(cols * 0.65))
    local height = math.max(10, math.floor(lines * 0.40))
    win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((lines - height) / 2),
      col = math.floor((cols - width) / 2),
      style = "minimal",
      border = (config.options.ui.float or {}).border or "rounded",
      title = composer_title(),
      title_pos = "center",
      footer = string.format(" <C-s>/CR Send | %s Queue | %s/:Clear%s%s | <C-p> Tmpl | @file /cmd ", queue_key, clear_key, hist_hint, ref_hint),
      footer_pos = "center",
    })
  end
  M._win = win
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  -- Warm project file cache asynchronously on open so Insert-mode `@` completion is instant & non-blocking
  M.prefetch_project_files_async(active and active.cwd or nil)

  local last_winbar = nil
  local winbar_timer = nil
  local function update_float_title()
    if layout == "bottom" or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, win)
    if ok_cfg and cfg and cfg.relative and cfg.relative ~= "" then
      pcall(vim.api.nvim_win_set_config, win, {
        relative = cfg.relative,
        width = cfg.width,
        height = cfg.height,
        row = cfg.row,
        col = cfg.col,
        border = cfg.border,
        title = composer_title(),
        title_pos = "center",
        footer = cfg.footer,
        footer_pos = cfg.footer_pos,
      })
    end
  end
  local function update_winbar()
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    local toks = log.estimate_tokens(text) + (opts.include_tray and context.tray_tokens() or 0)
    local draft_tag = restored_draft and "  |  [Draft restored]" or ""
    local ref_prefix = ""
    if opts.attach_ref ~= false and config.options.context.keep_source_file_ref ~= false then
      local badge, ref = window.get_ref_badge_text({ include_disabled = true })
      if badge and ref then
        local safe_badge = badge:gsub("%%", "%%%%")
        if ref.enabled ~= false and config.options.context.auto_attach_ref_in_composer ~= false then
          ref_prefix = string.format("%%#SuperHarnessRefBadge# %s %%#Comment# ", safe_badge)
        else
          ref_prefix = string.format("%%#SuperHarnessRefBadgeOff# %s %%#Comment# ", safe_badge)
        end
      end
    end
    local bar = string.format(
      "%s%%#Comment# ~%s tokens  |  Target: %s%s  |  :Send :Queue :Clear :Ref :History :Close",
      ref_prefix,
      log.format_tokens(toks),
      target_name,
      draft_tag
    )
    if bar ~= last_winbar then
      last_winbar = bar
      vim.wo[win].winbar = bar
    end
  end
  update_winbar()
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function()
      restored_draft = false
      if uv and uv.new_timer then
        if not winbar_timer then
          winbar_timer = uv.new_timer()
        end
        if winbar_timer then
          winbar_timer:stop()
          winbar_timer:start(100, 0, vim.schedule_wrap(update_winbar))
          return
        end
      end
      update_winbar()
    end,
  })

  -- Live @file/@token and /slash autocomplete popup in Insert mode (debounced & non-blocking)
  local comp_timer = nil
  if pc.autocomplete ~= false then
    local function run_completion()
      if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) or vim.fn.mode() ~= "i" then
        return
      end
      local row, col = unpack(vim.api.nvim_win_get_cursor(win))
      local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
      local before = line:sub(1, col)

      local prefix, start_idx = nil, nil
      local s_at = before:find("@[%w_%.%-%/]*$")
      if s_at then
        prefix = before:sub(s_at)
        start_idx = s_at
      elseif before:match("^/[%w_%-]*$") then
        prefix = before
        start_idx = 1
      end

      if prefix and start_idx then
        local comp_items = M.get_completions(prefix, {
          adapter = adapter,
          cwd = active and active.cwd or nil,
          non_blocking = true,
        })
        if #comp_items > 0 then
          local saved_copt = vim.o.completeopt
          if not saved_copt:find("noselect", 1, true) then
            pcall(function()
              vim.bo[buf].completeopt = "menuone,noselect,noinsert"
            end)
          end
          pcall(vim.fn.complete, start_idx, comp_items)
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

    vim.keymap.set("i", "<Tab>", function()
      return vim.fn.pumvisible() == 1 and "<C-n>" or "<Tab>"
    end, { buffer = buf, expr = true, silent = true })
    vim.keymap.set("i", "<S-Tab>", function()
      return vim.fn.pumvisible() == 1 and "<C-p>" or "<S-Tab>"
    end, { buffer = buf, expr = true, silent = true })
  end

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      if winbar_timer then
        pcall(function()
          winbar_timer:stop()
          winbar_timer:close()
        end)
        winbar_timer = nil
      end
      if comp_timer then
        pcall(function()
          comp_timer:stop()
          comp_timer:close()
        end)
        comp_timer = nil
      end
    end,
  })

  local function submit(is_broadcast, is_queue)
    local raw = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    M._draft = nil
    M.close({ keep_draft = false })
    if vim.trim(raw) == "" then
      return
    end
    local act = state.get_active()
    local target_adapter = act and act.adapter or adapters.resolve_default()
    local expanded = M.expand_tokens(raw, {
      adapter = target_adapter,
      bufnr = source_buf,
      start_line = opts.start_line,
      end_line = opts.end_line,
    })
    expanded = M.apply_ref_file(expanded, raw, {
      adapter = target_adapter,
      attach_ref = opts.attach_ref,
    })

    if is_queue then
      local ok, pos_or_err = backends.enqueue(expanded, { focus = false })
      if ok then
        log.info(string.format("Prompt queued (#%d) — will dispatch when agent is idle.", pos_or_err))
      else
        log.error("Failed to queue prompt: " .. tostring(pos_or_err))
      end
      return
    end

    if is_broadcast then
      local n = backends.broadcast(expanded, nil, {})
      log.info(string.format("Broadcast prompt to %d active session(s)", n))
    else
      local ok, err = backends.send(expanded, { focus = true })
      if ok and opts.include_tray and config.options.context.clear_tray_on_send then
        context.tray_clear()
      elseif not ok and err then
        log.error("Failed to send prompt: " .. err)
      end
    end
  end

  local map_opts = { buffer = buf, silent = true }
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    vim.cmd("stopinsert")
    submit(opts.broadcast == true, false)
  end, map_opts)
  if pc.submit_in_normal_cr ~= false then
    vim.keymap.set("n", "<CR>", function()
      submit(opts.broadcast == true, false)
    end, map_opts)
  end
  vim.keymap.set({ "n", "i" }, "<C-b>", function()
    vim.cmd("stopinsert")
    submit(true, false)
  end, map_opts)
  if queue_key and queue_key ~= "" then
    vim.keymap.set({ "n", "i" }, queue_key, function()
      vim.cmd("stopinsert")
      submit(false, true)
    end, map_opts)
  end
  if clear_key and clear_key ~= "" then
    vim.keymap.set({ "n", "i" }, clear_key, function()
      M.clear()
      update_winbar()
    end, map_opts)
  end
  local function open_history()
    local was_insert = vim.fn.mode():sub(1, 1) == "i"
    pcall(vim.cmd, "stopinsert")
    local opened = picker.pick_history({
      sort = "recent",
      title = "SuperHarness: Previous Prompts (Edit in Composer)",
      on_select = function(rec)
        if not rec or not rec.prompt then
          return
        end
        if vim.api.nvim_buf_is_valid(buf) then
          local new_lines = vim.split(rec.prompt, "\n", { plain = true })
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, new_lines)
          if vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_set_current_win, win)
            local last_row = math.max(1, #new_lines)
            local last_line = new_lines[last_row] or ""
            local last_col = math.max(0, #last_line - 1)
            pcall(vim.api.nvim_win_set_cursor, win, { last_row, last_col })
          end
          update_winbar()
          if was_insert then
            vim.cmd("startinsert!")
          end
        end
      end,
    })
    if not opened and was_insert then
      vim.cmd("startinsert")
    end
  end

  if history_key and history_key ~= "" then
    vim.keymap.set({ "n", "i" }, history_key, open_history, map_opts)
  end
  vim.keymap.set({ "n", "i" }, "<C-p>", function()
    vim.cmd("stopinsert")
    picker.pick_prompt({
      bufnr = source_buf,
      start_line = opts.start_line,
      end_line = opts.end_line,
      on_render = function(rendered)
        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(rendered, "\n", { plain = true }))
          update_winbar()
        end
      end,
    })
  end, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-t>", function()
    vim.cmd("stopinsert")
    picker.select({
      title = "Insert Context @-Token",
      items = BUILTIN_TOKENS,
      format_item = function(item)
        return string.format("%-10s  %s", item.tok, item.desc)
      end,
      on_select = function(item)
        if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win) then
          local row, col = unpack(vim.api.nvim_win_get_cursor(win))
          local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
          vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { line:sub(1, col) .. item.tok .. " " .. line:sub(col + 1) })
          vim.api.nvim_win_set_cursor(win, { row, col + #item.tok + 1 })
          update_winbar()
          vim.cmd("startinsert")
        end
      end,
    })
  end, map_opts)

  local function toggle_composer_ref()
    local ref = sync.toggle_ref_file()
    update_float_title()
    update_winbar()
    if ref then
      log.info(ref.enabled and string.format("Attached reference: [%s]", ref.filename) or string.format("Detached reference: [%s]", ref.filename))
    else
      log.info("No originating file reference available.")
    end
  end

  if type(toggle_ref_key) == "string" and toggle_ref_key ~= "" then
    vim.keymap.set({ "n", "i" }, toggle_ref_key, toggle_composer_ref, map_opts)
  elseif type(toggle_ref_key) == "table" then
    for _, key in ipairs(toggle_ref_key) do
      if type(key) == "string" and key ~= "" then
        vim.keymap.set({ "n", "i" }, key, toggle_composer_ref, map_opts)
      end
    end
  end

  local function close_keeping_draft()
    M.close({ keep_draft = true })
  end
  vim.keymap.set("n", "q", close_keeping_draft, map_opts)
  vim.keymap.set("n", "<Esc>", close_keeping_draft, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-q>", function()
    pcall(vim.cmd, "stopinsert")
    close_keeping_draft()
  end, map_opts)

  -- Buffer-local Neovim Ex commands for power-user prompt control
  vim.api.nvim_buf_create_user_command(buf, "Send", function()
    submit(opts.broadcast == true, false)
  end, { desc = "Send prompt to active SuperHarness agent" })
  vim.api.nvim_buf_create_user_command(buf, "Queue", function()
    submit(false, true)
  end, { desc = "Queue follow-up prompt to auto-dispatch when agent is idle" })
  vim.api.nvim_buf_create_user_command(buf, "Broadcast", function()
    submit(true, false)
  end, { desc = "Broadcast prompt to all active SuperHarness sessions" })
  vim.api.nvim_buf_create_user_command(buf, "Clear", function()
    M.clear()
    update_winbar()
  end, { desc = "Clear all prompt text and saved draft" })
  vim.api.nvim_buf_create_user_command(buf, "History", function()
    open_history()
  end, { desc = "Search previous prompts and load into Prompt Composer" })
  vim.api.nvim_buf_create_user_command(buf, "Ref", function()
    toggle_composer_ref()
  end, { desc = "Toggle originating [filename] file reference attachment" })
  vim.api.nvim_buf_create_user_command(buf, "NoRef", function()
    local ref = state.get_ref_file({ include_disabled = true })
    if ref and ref.enabled ~= false then
      sync.toggle_ref_file()
    end
    update_float_title()
    update_winbar()
  end, { desc = "Detach originating [filename] file reference from this prompt" })
  vim.api.nvim_buf_create_user_command(buf, "Close", function()
    close_keeping_draft()
  end, { desc = "Close Prompt Composer (preserving draft)" })

  pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(buf), 0 })
  vim.cmd("startinsert")
end

return M
