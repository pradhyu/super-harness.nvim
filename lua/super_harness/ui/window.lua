local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local sync = require("super_harness.sync")

local M = {}

local guard_group = vim.api.nvim_create_augroup("SuperHarnessWinfixbufGuard", { clear = true })
M._hl_ready = false

local function ensure_highlights()
  if M._hl_ready then
    return
  end
  M._hl_ready = true
  vim.api.nvim_set_hl(0, "SuperHarnessRefBadge", { link = "DiagnosticInfo", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessRefBadgeOff", { link = "Comment", default = true })
end

local function escape_statusline(s)
  return tostring(s or ""):gsub("%%", "%%%%")
end

local function first_key(val, fallback)
  if type(val) == "table" then
    return val[1] or fallback
  end
  if type(val) == "string" and val ~= "" then
    return val
  end
  return fallback
end

--- Return formatted `[filename]` badge text and ref record if a source file reference is tracked
---@param opts? { include_disabled?: boolean }
---@return string|nil badge, table|nil ref
function M.get_ref_badge_text(opts)
  ensure_highlights()
  if config.options.context.keep_source_file_ref == false then
    return nil, nil
  end
  local ref = state.get_ref_file({ include_disabled = true })
  if not ref or not ref.filename or ref.filename == "" then
    return nil, nil
  end
  if ref.enabled ~= false then
    return string.format("[%s]", ref.filename), ref
  end
  if opts and opts.include_disabled then
    return string.format("[%s (off)]", ref.filename), ref
  end
  return nil, ref
end

--- Build harness window title including `[filename]` reference badge when active
---@param sess SuperHarnessSession
---@param prefix? string
---@return string
function M.build_title(sess, prefix)
  local base = string.format("%s%s %s (%s)", prefix or "", sess.adapter.icon or "󰚩", sess.adapter.label, sess.id)
  local badge = M.get_ref_badge_text()
  if badge then
    return base .. "  " .. badge
  end
  return base
end

--- Build floating harness window footer showing `[filename]` reference controls
---@param sess? SuperHarnessSession
---@return string|nil
function M.build_footer(sess)
  local _ = sess
  local badge, ref = M.get_ref_badge_text({ include_disabled = true })
  if not badge or not ref then
    return nil
  end
  local km = config.options.keymaps or {}
  local insert_key = first_key(km.insert_ref, "<M-r>")
  local toggle_key = first_key(km.toggle_ref, "<M-t>")
  local quick_edit = first_key(km.quick_edit, "<M-x>")
  if ref.enabled ~= false then
    return string.format(" %s  %s insert ref | %s toggle | %s compose | <C-q> hide ", badge, insert_key, toggle_key, quick_edit)
  end
  return string.format(" %s  %s enable ref | %s compose | <C-q> hide ", badge, toggle_key, quick_edit)
end

--- Build winbar string for docked or zoomed harness windows showing `[filename]` reference
---@param sess? SuperHarnessSession
---@return string
function M.build_winbar(sess)
  local _ = sess
  ensure_highlights()
  local badge, ref = M.get_ref_badge_text({ include_disabled = true })
  if not badge or not ref then
    return ""
  end
  local km = config.options.keymaps or {}
  local insert_key = first_key(km.insert_ref, "<M-r>")
  local toggle_key = first_key(km.toggle_ref, "<M-t>")
  if ref.enabled ~= false then
    local path_hint = (ref.rel_path and ref.rel_path ~= ref.filename) and (" " .. escape_statusline(ref.rel_path)) or ""
    return string.format(
      "%%#SuperHarnessRefBadge# %s %%#Comment#%s  │  %s insert ref  │  %s toggle",
      escape_statusline(badge),
      path_hint,
      escape_statusline(insert_key),
      escape_statusline(toggle_key)
    )
  end
  return string.format(
    "%%#SuperHarnessRefBadgeOff# %s  │  %s enable ref",
    escape_statusline(badge),
    escape_statusline(toggle_key)
  )
end

--- Update a visible session window's title/footer/winbar to reflect the current `[filename]` reference
---@param sess SuperHarnessSession
---@param opts? { title_prefix?: string }
---@return boolean
function M.update_chrome(sess, opts)
  if not sess or not M.is_visible(sess) then
    return false
  end
  local winid = sess.winid
  local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, winid)
  local is_float = ok_cfg and cfg and cfg.relative and cfg.relative ~= ""
  local has_border = is_float and cfg.border ~= nil and cfg.border ~= "none" and cfg.border ~= ""
  if is_float and not sess.zoomed and has_border then
    local update_cfg = {
      relative = cfg.relative,
      width = cfg.width,
      height = cfg.height,
      row = cfg.row,
      col = cfg.col,
      border = cfg.border,
      title = " " .. M.build_title(sess, opts and opts.title_prefix) .. " ",
      title_pos = "center",
    }
    local footer = M.build_footer(sess)
    if footer then
      update_cfg.footer = footer
      update_cfg.footer_pos = "center"
    else
      update_cfg.footer = ""
    end
    pcall(vim.api.nvim_win_set_config, winid, update_cfg)
    pcall(function()
      vim.wo[winid].winbar = ""
    end)
    local sig = string.format("float|%d|%s|%s", winid, update_cfg.title, update_cfg.footer or "")
    if sess._last_chrome_sig ~= sig then
      sess._last_chrome_sig = sig
      log.trace("chrome", string.format("Updated float win=%d title=%q footer=%q", winid, update_cfg.title, update_cfg.footer or ""))
    end
  else
    local wb = M.build_winbar(sess)
    local prev_wb = nil
    pcall(function()
      prev_wb = vim.wo[winid].winbar
      if prev_wb ~= wb then
        vim.wo[winid].winbar = wb
      end
    end)
    local sig = string.format("dock|%d|%s|%s", winid, tostring(sess.layout), wb)
    if sess._last_chrome_sig ~= sig or prev_wb ~= wb then
      sess._last_chrome_sig = sig
      log.trace("chrome", string.format("Updated win=%d (layout=%s) winbar=%q", winid, tostring(sess.layout), wb))
    end
  end
  return true
end

--- Refresh chrome across all currently visible harness windows
function M.refresh_all_chrome()
  for _, s in ipairs(state.list()) do
    if M.is_visible(s) then
      M.update_chrome(s)
    end
  end
end

--- Count normal (non-floating) windows in the given tabpage
---@param tab? integer
---@return integer
local function count_normal_wins(tab)
  local n = 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab or 0)) do
    if vim.api.nvim_win_is_valid(w) then
      local cfg = vim.api.nvim_win_get_config(w)
      if not cfg.relative or cfg.relative == "" then
        n = n + 1
      end
    end
  end
  return n
end

-- Never leave a sole full-screen harness window locked with winfixbuf=true (which blocks :e / pickers / enew)
vim.api.nvim_create_autocmd({ "WinClosed", "WinEnter", "TabEnter" }, {
  group = guard_group,
  callback = function()
    vim.schedule(function()
      local wins = vim.api.nvim_tabpage_list_wins(0)
      local normal = {}
      for _, w in ipairs(wins) do
        if vim.api.nvim_win_is_valid(w) then
          local cfg = vim.api.nvim_win_get_config(w)
          if not cfg.relative or cfg.relative == "" then
            table.insert(normal, w)
          end
        end
      end
      if #normal == 1 then
        local sole = normal[1]
        local buf = vim.api.nvim_win_get_buf(sole)
        if vim.b[buf].super_harness_buf then
          pcall(function()
            vim.wo[sole].winfixbuf = false
          end)
        end
      end
    end)
  end,
})

-- Keep harness window [filename] chrome intact after TermOpen / plugin winbar autocmds
vim.api.nvim_create_autocmd({ "TermOpen", "BufWinEnter" }, {
  group = guard_group,
  callback = function(ev)
    if not ev.buf or not vim.api.nvim_buf_is_valid(ev.buf) then
      return
    end
    local sess_id = vim.b[ev.buf].super_harness_id
    if not sess_id then
      return
    end
    vim.schedule(function()
      local sess = state.get(sess_id)
      if sess and M.is_visible(sess) then
        M.update_chrome(sess)
      end
    end)
  end,
})

--- Compute floating window geometry
---@param fullscreen? boolean
---@return table
function M.float_config(fullscreen)
  local cols = vim.o.columns
  local lines = vim.o.lines - vim.o.cmdheight
  if fullscreen then
    return {
      relative = "editor",
      width = math.max(20, cols),
      height = math.max(5, lines - 1),
      row = 0,
      col = 0,
      style = "minimal",
      border = "none",
    }
  end
  local fc = config.options.ui.float or {}
  local w = math.max(30, math.floor(cols * (fc.width or 0.85)))
  local h = math.max(10, math.floor(lines * (fc.height or 0.85)))
  return {
    relative = "editor",
    width = w,
    height = h,
    row = math.floor((lines - h) / 2),
    col = math.floor((cols - w) / 2),
    style = "minimal",
    border = fc.border or "rounded",
  }
end

--- Open a window for a harness buffer according to layout ("drawer"|"left"|"right"|"bottom"|"float"|"tab"|"background")
---@param bufnr integer
---@param layout string
---@param title? string
---@param win_opts? { drawer_position?: string }
---@return integer|nil winid
function M.open(bufnr, layout, title, win_opts)
  layout = layout or config.options.ui.layout or "drawer"
  if layout == "background" or layout == "detached" then
    return nil
  end

  local winid
  local float_has_border = false
  if layout == "float" or layout == "floating" then
    local cfg = M.float_config(false)
    float_has_border = cfg.border ~= nil and cfg.border ~= "none" and cfg.border ~= ""
    if float_has_border then
      if title and title ~= "" then
        cfg.title = " " .. title .. " "
        cfg.title_pos = "center"
      end
      local footer = (win_opts and win_opts.footer) or M.build_footer()
      if footer and footer ~= "" then
        cfg.footer = footer
        cfg.footer_pos = "center"
      end
    end
    winid = vim.api.nvim_open_win(bufnr, true, cfg)
    if config.options.ui.winblend and config.options.ui.winblend > 0 then
      vim.wo[winid].winblend = config.options.ui.winblend
    end
  elseif layout == "bottom" or layout == "horizontal" then
    local h = math.max(8, math.floor(vim.o.lines * ((config.options.ui.bottom or {}).height or 0.35)))
    vim.cmd("botright " .. h .. "split")
    winid = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(winid, bufnr)
  elseif layout == "tab" then
    vim.cmd("tabnew")
    winid = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(winid, bufnr)
  else
    -- "drawer" (or "vertical" | "side" | "sidebar" | "left" | "right")
    local dc = config.options.ui.drawer or {}
    local w = math.max(35, math.floor(vim.o.columns * (dc.width or 0.40)))
    local pos = (win_opts and win_opts.drawer_position)
      or (layout == "left" and "left")
      or (layout == "right" and "right")
      or dc.position
      or "right"
    local side = pos == "left" and "topleft" or "botright"
    vim.cmd(side .. " " .. w .. "vsplit")
    winid = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(winid, bufnr)
  end

  vim.wo[winid].number = false
  vim.wo[winid].relativenumber = false
  vim.wo[winid].signcolumn = "no"
  if (layout ~= "float" and layout ~= "floating") or not float_has_border then
    pcall(function()
      vim.wo[winid].winbar = (win_opts and win_opts.winbar) or M.build_winbar()
    end)
  end
  -- Only lock winfixbuf when another normal window exists; locking a sole full-screen window traps the user (E1513)
  if layout ~= "tab" and count_normal_wins(vim.api.nvim_win_get_tabpage(winid)) > 1 then
    pcall(function()
      vim.wo[winid].winfixbuf = true
    end)
  end
  return winid
end

--- Check if a session's window is currently visible
---@param sess SuperHarnessSession
---@return boolean
function M.is_visible(sess)
  if not sess or not sess.winid or not vim.api.nvim_win_is_valid(sess.winid) then
    return false
  end
  return vim.api.nvim_win_get_buf(sess.winid) == sess.bufnr
end

--- Check if a session's buffer is currently visible in any window of the active tabpage
---@param sess SuperHarnessSession
---@return boolean
function M.is_buf_visible(sess)
  if not sess or not sess.bufnr or not vim.api.nvim_buf_is_valid(sess.bufnr) then
    return false
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == sess.bufnr then
      return true
    end
  end
  return false
end

--- Hide a session window without killing its background PTY
---@param sess SuperHarnessSession
---@return boolean
function M.hide(sess)
  if not sess then
    return false
  end
  local target_win = sess.winid
  if
    (not target_win or not vim.api.nvim_win_is_valid(target_win) or vim.api.nvim_win_get_buf(target_win) ~= sess.bufnr)
    and sess.bufnr
    and vim.api.nvim_buf_is_valid(sess.bufnr)
  then
    local cur_win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_buf(cur_win) == sess.bufnr then
      target_win = cur_win
    else
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == sess.bufnr then
          target_win = w
          break
        end
      end
    end
  end
  if target_win and vim.api.nvim_win_is_valid(target_win) then
    pcall(function()
      vim.wo[target_win].winfixbuf = false
    end)
    local tab = vim.api.nvim_win_get_tabpage(target_win)
    local cfg = vim.api.nvim_win_get_config(target_win)
    local is_float = cfg.relative and cfg.relative ~= ""
    if is_float or count_normal_wins(tab) > 1 then
      pcall(vim.api.nvim_win_close, target_win, false)
    else
      -- Sole full-screen window: reuse an existing listed code buffer instead of creating empty [No Name] buffers
      local target_buf = nil
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if b ~= sess.bufnr and vim.api.nvim_buf_is_valid(b) and vim.bo[b].buflisted and log.is_code_buffer(b) then
          local name = vim.api.nvim_buf_get_name(b)
          if name ~= "" then
            target_buf = b
            break
          end
        end
      end
      if target_buf then
        pcall(vim.api.nvim_win_set_buf, target_win, target_buf)
      else
        pcall(vim.api.nvim_win_call, target_win, function()
          vim.cmd("enew")
        end)
      end
    end
  end
  sess.winid = nil
  sess.zoomed = false
  return true
end

--- Toggle fullscreen zoom on a session window
---@param sess SuperHarnessSession
---@return boolean
function M.zoom(sess)
  if not sess or not sess.winid or not vim.api.nvim_win_is_valid(sess.winid) then
    return false
  end

  if sess.layout == "float" then
    sess.zoomed = not sess.zoomed
    local cfg = M.float_config(sess.zoomed)
    if not sess.zoomed then
      cfg.title = " " .. M.build_title(sess) .. " "
      cfg.title_pos = "center"
      local footer = M.build_footer(sess)
      if footer then
        cfg.footer = footer
        cfg.footer_pos = "center"
      end
    end
    pcall(vim.api.nvim_win_set_config, sess.winid, cfg)
    pcall(function()
      vim.wo[sess.winid].winbar = sess.zoomed and M.build_winbar(sess) or ""
    end)
    return true
  end

  vim.api.nvim_set_current_win(sess.winid)
  if not sess.zoomed then
    sess.saved_layout_dims = {
      width = vim.api.nvim_win_get_width(sess.winid),
      height = vim.api.nvim_win_get_height(sess.winid),
    }
    pcall(vim.cmd, "wincmd _ | wincmd |")
    sess.zoomed = true
  else
    pcall(vim.cmd, "wincmd =")
    if sess.saved_layout_dims then
      pcall(vim.api.nvim_win_set_width, sess.winid, sess.saved_layout_dims.width)
      pcall(vim.api.nvim_win_set_height, sess.winid, sess.saved_layout_dims.height)
    end
    sess.zoomed = false
  end
  return true
end

--- Parse a single token (file[:line[:col]], file:start-end, file#L10-L20, file:// URI, markdown link)
---@param token string
---@param cwd string
---@return string|nil path, integer|nil lnum, integer|nil colnum
function M.parse_file_ref_token(token, cwd)
  if not token or token == "" then
    return nil
  end

  -- Extract URL from markdown link syntax [label](target)
  local md_target = token:match("%]%(([^%)]+)%)")
  if md_target and md_target ~= "" then
    token = md_target
  end

  token = token:gsub("^[`\"'(%[<@*]+", ""):gsub("[`\"')%]>.,;:*]+$", "")
  if token == "" then
    return nil
  end

  -- Strip file:// URI scheme and decode basic percent-encoding
  if token:sub(1, 7) == "file://" then
    token = token:sub(8):gsub("%%(%x%x)", function(hex)
      return string.char(tonumber(hex, 16))
    end)
  end

  local path, lnum, colnum
  -- #L10-L20 or #L10
  path, lnum = token:match("^(.+)#L(%d+)%-L?%d+$")
  if not path then
    path, lnum = token:match("^(.+)#L(%d+)$")
  end
  -- :L10-L20 or :L10
  if not path then
    path, lnum = token:match("^([^:]+):L(%d+)%-L?%d+$")
  end
  if not path then
    path, lnum = token:match("^([^:]+):L(%d+)$")
  end
  -- :10:5 or :10:5-20:1
  if not path then
    path, lnum, colnum = token:match("^([^:]+):(%d+):(%d+)%-%d+:%d+$")
  end
  if not path then
    path, lnum, colnum = token:match("^([^:]+):(%d+):(%d+)$")
  end
  -- :10-20
  if not path then
    path, lnum = token:match("^([^:]+):(%d+)%-%d+$")
  end
  -- :10
  if not path then
    path, lnum = token:match("^([^:]+):(%d+)$")
  end
  if not path then
    path = token
  end
  if not path or path == "" then
    return nil
  end

  local candidates = { path }
  if cwd and cwd ~= "" then
    table.insert(candidates, cwd .. "/" .. path)
  end
  local nvim_cwd = vim.fn.getcwd()
  if nvim_cwd and nvim_cwd ~= "" and nvim_cwd ~= cwd then
    table.insert(candidates, nvim_cwd .. "/" .. path)
  end

  for _, candidate in ipairs(candidates) do
    if vim.fn.filereadable(candidate) == 1 then
      return candidate, tonumber(lnum), tonumber(colnum)
    end
  end
  return nil
end

--- Parse file[:line[:col]] or @file:L<line> under cursor in harness terminal output
---@param line_text string
---@param col integer 0-indexed column
---@param cwd string
---@return string|nil path, integer|nil lnum, integer|nil colnum
function M.parse_file_ref_at(line_text, col, cwd)
  if not line_text or line_text == "" then
    return nil
  end
  local target = col + 1
  local pos = 1
  local token
  while pos <= #line_text do
    local s, e = line_text:find("%S+", pos)
    if not s then break end
    if target >= s and target <= e then
      token = line_text:sub(s, e)
      break
    end
    pos = e + 1
  end
  if not token then
    return nil
  end
  return M.parse_file_ref_token(token, cwd)
end

--- Scan an entire line for the first readable file reference
---@param line_text string
---@param cwd string
---@return string|nil path, integer|nil lnum, integer|nil colnum
function M.parse_file_ref_in_line(line_text, cwd)
  if not line_text or line_text == "" then
    return nil
  end
  for token in line_text:gmatch("%S+") do
    local path, lnum, colnum = M.parse_file_ref_token(token, cwd)
    if path then
      return path, lnum, colnum
    end
  end
  return nil
end

--- Open a file reference or OSC 8 hyperlink at the given 0-indexed buffer position
---@param sess SuperHarnessSession
---@param buf integer
---@param row0 integer
---@param col0 integer
---@param allow_line_fallback? boolean
---@return boolean
function M.open_ref_at(sess, buf, row0, col0, allow_line_fallback)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end

  -- Check OSC 8 hyperlink extmarks if present (Neovim 0.10+)
  local ok_inspect, pos_info = pcall(vim.inspect_pos, buf, row0, col0)
  if ok_inspect and type(pos_info) == "table" and type(pos_info.extmarks) == "table" then
    for _, em in ipairs(pos_info.extmarks) do
      local url = em.opts and em.opts.url
      if type(url) == "string" and url ~= "" then
        if url:sub(1, 7) == "file://" then
          local path, lnum, colnum = M.parse_file_ref_token(url, sess.cwd)
          if path then
            vim.cmd("stopinsert")
            sync.open_file(path, lnum, colnum)
            pcall(vim.cmd, "normal! zz")
            return true
          end
        elseif url:match("^https?://") and vim.ui and vim.ui.open then
          vim.ui.open(url)
          return true
        end
      end
    end
  end

  local lines = vim.api.nvim_buf_get_lines(buf, row0, row0 + 1, false)
  local line = lines[1] or ""
  local path, lnum, colnum = M.parse_file_ref_at(line, col0, sess.cwd)
  if not path and allow_line_fallback then
    path, lnum, colnum = M.parse_file_ref_in_line(line, sess.cwd)
  end

  if path then
    vim.cmd("stopinsert")
    sync.open_file(path, lnum, colnum)
    pcall(vim.cmd, "normal! zz")
    return true
  end
  return false
end

--- Attach modal-aware smart escape, navigation, hide, zoom, and clickable link/gf keymaps to a terminal buffer
---@param sess SuperHarnessSession
function M.attach_term_keymaps(sess)
  local buf = sess.bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local opts = { buffer = buf, silent = true }
  local smart_esc = (config.options.keymaps or {}).smart_escape or "<M-Esc>"

  -- Single <Esc> passes through to the agent TUI; double <Esc> or smart_escape exits to Normal mode
  vim.keymap.set("t", "<Esc><Esc>", "<C-\\><C-n>", vim.tbl_extend("force", opts, { desc = "SuperHarness: Exit terminal mode" }))
  if smart_esc and smart_esc ~= "" then
    vim.keymap.set("t", smart_esc, "<C-\\><C-n>", vim.tbl_extend("force", opts, { desc = "SuperHarness: Smart escape to Normal mode" }))
  end

  vim.keymap.set("t", "<C-h>", "<C-\\><C-n><C-w>h", opts)
  vim.keymap.set("t", "<C-j>", "<C-\\><C-n><C-w>j", opts)
  vim.keymap.set("t", "<C-k>", "<C-\\><C-n><C-w>k", opts)
  vim.keymap.set("t", "<C-l>", "<C-\\><C-n><C-w>l", opts)

  local function hide_harness()
    local mode = vim.api.nvim_get_mode().mode
    local m1 = mode:sub(1, 1)
    if m1 == "t" or m1 == "i" then
      pcall(vim.cmd, "stopinsert")
    elseif m1 == "v" or m1 == "V" or m1 == "\22" or m1 == "s" or m1 == "S" or m1 == "\19" then
      local esc = vim.api.nvim_replace_termcodes("<C-\\><C-n>", true, false, true)
      vim.api.nvim_feedkeys(esc, "nx", false)
    end
    M.hide(sess)
  end

  vim.keymap.set("t", "<C-q>", hide_harness, vim.tbl_extend("force", opts, { desc = "SuperHarness: Hide harness" }))

  vim.keymap.set({ "n", "v" }, "q", hide_harness, vim.tbl_extend("force", opts, { nowait = true, desc = "SuperHarness: Hide harness" }))

  vim.keymap.set({ "n", "t" }, "<M-z>", function()
    M.zoom(sess)
  end, vim.tbl_extend("force", opts, { desc = "SuperHarness: Toggle zoom" }))

  vim.keymap.set({ "n", "t" }, "<M-m>", function()
    local ok_b, backends_mod = pcall(require, "super_harness.backends")
    if ok_b and backends_mod.toggle_layout then
      backends_mod.toggle_layout(sess.id)
    end
  end, vim.tbl_extend("force", opts, { desc = "SuperHarness: Toggle layout (Float / Side)" }))

  -- Open Neovim Prompt Composer (full Vim keybindings, motions, :commands, quick clear) from harness terminal
  local function open_nvim_prompt()
    pcall(vim.cmd, "stopinsert")
    local ok_in, input_ui = pcall(require, "super_harness.ui.input")
    if ok_in and input_ui.open then
      input_ui.open()
    end
  end

  local quick_edit = (config.options.keymaps or {}).quick_edit
  if quick_edit == nil then
    quick_edit = "<M-x>"
  end
  if type(quick_edit) == "string" and quick_edit ~= "" then
    vim.keymap.set({ "n", "t" }, quick_edit, open_nvim_prompt, vim.tbl_extend("force", opts, { desc = "SuperHarness: Edit prompt in Neovim buffer" }))
  elseif type(quick_edit) == "table" then
    for _, key in ipairs(quick_edit) do
      if type(key) == "string" and key ~= "" then
        vim.keymap.set({ "n", "t" }, key, open_nvim_prompt, vim.tbl_extend("force", opts, { desc = "SuperHarness: Edit prompt in Neovim buffer" }))
      end
    end
  end
  vim.keymap.set("n", "c", open_nvim_prompt, vim.tbl_extend("force", opts, { desc = "SuperHarness: Edit prompt in Neovim buffer" }))
  vim.keymap.set("n", "X", function()
    if sess.job_id and sess.state ~= "exited" then
      pcall(vim.api.nvim_chan_send, sess.job_id, "\21")
    end
  end, vim.tbl_extend("force", opts, { desc = "SuperHarness: Clear current terminal prompt line (Ctrl-U)" }))

  -- Insert or toggle the tracked originating file reference ([filename] -> adapter @path/to/file)
  local function insert_ref_to_term()
    local ref = state.get_ref_file({ include_disabled = true }) or sync.capture_ref_file()
    if not ref or not ref.rel_path or ref.rel_path == "" then
      log.info("No originating file reference tracked.")
      return
    end
    local ok_ad, adapters_mod = pcall(require, "super_harness.adapters")
    local ok_b, backends_mod = pcall(require, "super_harness.backends")
    if ok_ad and ok_b and adapters_mod.format_file_ref and backends_mod.send then
      local formatted = adapters_mod.format_file_ref(sess.adapter, ref.rel_path)
      backends_mod.send(formatted, { id = sess.id, focus = false, submit = false })
    end
  end

  local function toggle_ref_file()
    local ref = sync.toggle_ref_file()
    if ref then
      log.info(ref.enabled and string.format("Reference file enabled: [%s]", ref.filename) or string.format("Reference file disabled: [%s]", ref.filename))
    else
      log.info("No originating file reference available.")
    end
  end

  local function bind_multi(key_spec, fn, desc)
    if type(key_spec) == "string" and key_spec ~= "" then
      vim.keymap.set({ "n", "t" }, key_spec, fn, vim.tbl_extend("force", opts, { desc = desc }))
    elseif type(key_spec) == "table" then
      for _, key in ipairs(key_spec) do
        if type(key) == "string" and key ~= "" then
          vim.keymap.set({ "n", "t" }, key, fn, vim.tbl_extend("force", opts, { desc = desc }))
        end
      end
    end
  end

  local insert_ref_key = (config.options.keymaps or {}).insert_ref
  if insert_ref_key == nil then
    insert_ref_key = "<M-r>"
  end
  bind_multi(insert_ref_key, insert_ref_to_term, "SuperHarness: Insert [filename] file reference")

  local toggle_ref_key = (config.options.keymaps or {}).toggle_ref
  if toggle_ref_key == nil then
    toggle_ref_key = "<M-t>"
  end
  bind_multi(toggle_ref_key, toggle_ref_file, "SuperHarness: Toggle [filename] file reference")

  local function open_under_cursor()
    local cur = vim.api.nvim_win_get_cursor(0)
    if not M.open_ref_at(sess, buf, cur[1] - 1, cur[2], true) then
      log.info("No readable file reference under cursor.")
    end
  end

  vim.keymap.set("n", "gf", open_under_cursor, vim.tbl_extend("force", opts, { desc = "SuperHarness: Open file:line in code window" }))
  vim.keymap.set("n", "gx", open_under_cursor, vim.tbl_extend("force", opts, { desc = "SuperHarness: Open link/file:line in code window" }))

  local function make_mouse_handler(fallback_key, allow_line_fallback)
    return function()
      local m = vim.fn.getmousepos()
      if m and m.winid and m.winid > 0 and vim.api.nvim_win_is_valid(m.winid) then
        local clicked_buf = vim.api.nvim_win_get_buf(m.winid)
        if clicked_buf == buf and m.line and m.line >= 1 then
          local row0 = m.line - 1
          local col0 = math.max(0, (m.column or 1) - 1)
          if M.open_ref_at(sess, buf, row0, col0, allow_line_fallback) then
            return
          end
        end
      end
      local keys = vim.api.nvim_replace_termcodes(fallback_key, true, false, true)
      vim.api.nvim_feedkeys(keys, "n", false)
    end
  end

  vim.keymap.set({ "n", "t" }, "<LeftMouse>", make_mouse_handler("<LeftMouse>", false), vim.tbl_extend("force", opts, { desc = "SuperHarness: Click file link to open" }))
  vim.keymap.set({ "n", "t" }, "<2-LeftMouse>", make_mouse_handler("<2-LeftMouse>", true), vim.tbl_extend("force", opts, { desc = "SuperHarness: Double-click line link to open" }))
  vim.keymap.set({ "n", "t" }, "<C-LeftMouse>", make_mouse_handler("<C-LeftMouse>", true), vim.tbl_extend("force", opts, { desc = "SuperHarness: Ctrl+click line link to open" }))
end

return M
