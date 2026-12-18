local config = require("super_harness.config")

local M = {}

M._buf = nil
M._win = nil
M._line_actions = {}
M._ns = vim.api.nvim_create_namespace("super_harness_help")
M._augroup = vim.api.nvim_create_augroup("SuperHarnessCheatsheet", { clear = true })

local function hl_fg(name, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  if ok and hl and hl.fg then
    return hl.fg
  end
  return fallback
end

local function hl_bg(name, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  if ok and hl and hl.bg then
    return hl.bg
  end
  return fallback
end

--- Define vivid, colorscheme-aware highlight groups for the Help & Command Palette.
--- Always re-applied on ColorScheme changes so help stays colorful and readable.
function M.setup_highlights()
  local pill_bg = hl_bg("CursorLine", nil)
  local normal_fg = hl_fg("NormalFloat", hl_fg("Normal", nil))

  local defs = {
    SuperHarnessHelpIcon = { fg = hl_fg("Keyword", 0xbe95ff), bold = true },
    SuperHarnessHelpTitle = { fg = hl_fg("Title", 0x8cb6ff), bold = true },
    SuperHarnessHelpRule = { fg = hl_fg("FloatBorder", hl_fg("Comment", 0x6e6f70)) },
    SuperHarnessHelpSecSessions = { fg = hl_fg("DiagnosticInfo", 0x78a9ff), bold = true },
    SuperHarnessHelpSecPrompt = { fg = hl_fg("DiagnosticOk", 0x25be6a), bold = true },
    SuperHarnessHelpSecReview = { fg = hl_fg("DiagnosticWarn", 0xe5c07b), bold = true },
    SuperHarnessHelpSecSwarm = { fg = hl_fg("DiagnosticError", 0xee5396), bold = true },
    SuperHarnessHelpSecTokens = { fg = hl_fg("DiagnosticHint", 0x3ddbd9), bold = true },
    SuperHarnessHelpKey = { fg = hl_fg("Identifier", 0x33b1ff), bold = true },
    SuperHarnessHelpSpecialKey = { fg = hl_fg("Constant", 0x5ae0df), bold = true },
    SuperHarnessHelpCmd = { fg = hl_fg("Keyword", 0xbe95ff), bold = true },
    SuperHarnessHelpSep = { fg = hl_fg("Comment", 0x6e6f70) },
    SuperHarnessHelpDesc = { fg = normal_fg },
    SuperHarnessHelpNote = { fg = hl_fg("Comment", 0x8890a0), italic = true },
    SuperHarnessHelpToken = { fg = hl_fg("DiagnosticHint", 0x3ddbd9), bg = pill_bg, bold = true },
    SuperHarnessHelpFooterKey = { fg = hl_fg("DiagnosticOk", 0x25be6a), bold = true },
    SuperHarnessHelpFooterText = { fg = hl_fg("Comment", 0x8890a0) },
  }

  for group, spec in pairs(defs) do
    pcall(vim.api.nvim_set_hl, 0, group, spec)
  end
end

vim.api.nvim_create_autocmd("ColorScheme", {
  group = M._augroup,
  callback = function()
    M.setup_highlights()
  end,
})

local function add_hl(buf, row0, col_start, col_end, hl_group)
  if col_end <= col_start then
    return
  end
  pcall(vim.api.nvim_buf_set_extmark, buf, M._ns, row0, col_start, {
    end_row = row0,
    end_col = col_end,
    hl_group = hl_group,
  })
end

--- Highlight a keybinding / command segment with distinct colors for commands, <special> keys, and / separators
local function highlight_key_col(buf, row0, line, start_col, key_str)
  local key_end = start_col + #key_str
  if key_str:sub(1, 1) == ":" then
    add_hl(buf, row0, start_col, key_end, "SuperHarnessHelpCmd")
    return
  end

  add_hl(buf, row0, start_col, key_end, "SuperHarnessHelpKey")

  -- Accent angle-bracket tokens like <leader>, <M-m>, <CR>, <Esc>
  local pos = 1
  while true do
    local s, e = key_str:find("<[^>]+>", pos)
    if not s then
      break
    end
    add_hl(buf, row0, start_col + s - 1, start_col + e, "SuperHarnessHelpSpecialKey")
    pos = e + 1
  end

  -- Mute "/" separators between alternative bindings
  pos = 1
  while true do
    local s, e = key_str:find(" / ", pos, true)
    if not s then
      break
    end
    add_hl(buf, row0, start_col + s - 1, start_col + e, "SuperHarnessHelpSep")
    pos = e + 1
  end
  local _ = line
end

--- Highlight description text, italicizing/muting parenthetical hints like (Cmd+K style)
local function highlight_desc_col(buf, row0, start_col, desc_str)
  local desc_end = start_col + #desc_str
  add_hl(buf, row0, start_col, desc_end, "SuperHarnessHelpDesc")

  local pos = 1
  while true do
    local s, e = desc_str:find("%b()", pos)
    if not s then
      break
    end
    add_hl(buf, row0, start_col + s - 1, start_col + e, "SuperHarnessHelpNote")
    pos = e + 1
  end
end

function M.close()
  if M._win and vim.api.nvim_win_is_valid(M._win) then
    pcall(vim.api.nvim_win_close, M._win, true)
  end
  M._win = nil
  if M._buf and vim.api.nvim_buf_is_valid(M._buf) then
    pcall(vim.api.nvim_buf_delete, M._buf, { force = true })
  end
  M._buf = nil
  M._line_actions = {}
end

--- Open an interactive, color-coded floating Keymap Cheatsheet & Command Palette (press <CR> on any row to run it!)
function M.open()
  M.close()
  M.setup_highlights()

  local km = config.options.keymaps or {}
  local sh = require("super_harness")

  local sections = {
    {
      title = "Sessions & Windows",
      icon = "󰖲",
      hl = "SuperHarnessHelpSecSessions",
      items = {
        { key = km.toggle or "<leader>aa", desc = "Toggle Active Agent (Side/Default)", run = function() sh.toggle(nil, { prefer_docked = true }) end },
        { key = km.toggle_float or "<leader>aA", desc = "Toggle Floating Agent", run = function() sh.toggle(nil, { layout = "float" }) end },
        { key = (km.toggle_layout or "<leader>am") .. " / <M-m>", desc = "Toggle Layout (Float ↔ Side Drawer)", run = function() sh.toggle_layout() end },
        { key = km.pick_layout or "<leader>aM", desc = "Move Harness Position (Right/Left/Float/Bottom/Tab)", run = function() sh.pick_layout() end },
        { key = km.new_session or "<leader>an", desc = "New Named Agent Session", run = function() sh.new_session() end },
        { key = km.select_session or "<leader>aS", desc = "Switch Session Picker", run = function() sh.pick_session() end },
        { key = "]a / [a", desc = "Quick-Cycle Next / Prev Session", run = function() sh.next_session() end },
        { key = km.hud or "<leader>ah", desc = "Control Center HUD", run = function() sh.hud() end },
        { key = km.qa_transcript or "<leader>aq", desc = "Collapsible Q&A Transcript", run = function() sh.transcript() end },
        { key = km.zoom or "<leader>az", desc = "Toggle Fullscreen Zoom", run = function() sh.zoom() end },
        { key = ":SuperHarness restore", desc = "Restore Saved Workspace Sessions", run = function() sh.restore_sessions() end },
      },
    },
    {
      title = "Prompting, Inline Edit & Context",
      icon = "󰏫",
      hl = "SuperHarnessHelpSecPrompt",
      items = {
        { key = km.inline_edit or "<leader>ak", desc = "Inline Ask & Edit Mini-Bar (Cmd+K style)", run = function() sh.inline_edit() end },
        { key = km.compose or "<leader>ap", desc = "Prompt Composer (Vim + @/ autocomplete + drafts)", run = function() sh.compose() end },
        { key = km.send_selection or "<leader>as", desc = "Send Selection / Treesitter Scope", run = function() sh.send_context("scope") end },
        { key = km.send_file or "<leader>af", desc = "Send Current File", run = function() sh.send_context("file") end },
        { key = (km.insert_ref or "<M-r>") .. " / " .. (km.toggle_ref or "<M-t>"), desc = "Insert / Toggle Originating [filename] Ref (in Harness)", run = function() sh.toggle_ref_file() end },
        { key = km.send_diagnostics or "<leader>ad", desc = "Send LSP Diagnostics", run = function() sh.send_context("diagnostics") end },
        { key = km.send_diff or "<leader>aD", desc = "Send Unstaged Git Diff", run = function() sh.send_context("diff") end },
        { key = km.prompt_library or "<leader>al", desc = "Prompt Template Library", run = function() sh.pick_prompt() end },
        { key = km.prompt_history or "<leader>aH", desc = "Prompt History (Frecency)", run = function() sh.pick_history() end },
        { key = km.slash_commands or "<leader>a/", desc = "Agent Slash Commands", run = function() sh.pick_slash() end },
      },
    },
    {
      title = "Review, Hunks, Checkpoints & Verification",
      icon = "󰦓",
      hl = "SuperHarnessHelpSecReview",
      items = {
        { key = km.review_changes or "<leader>ar", desc = "Review & Diff Inspector", run = function() sh.review() end },
        { key = km.changes_sidebar or "<leader>ag", desc = "Toggle Prompt Changes Sidebar", run = function() sh.changes_sidebar() end },
        { key = km.rewind or "<leader>au", desc = "Time-Travel Rewind Checkpoint", run = function() sh.pick_checkpoint() end },
        { key = (km.next_hunk or "<leader>a]") .. " / " .. (km.prev_hunk or "<leader>a["), desc = "Next / Prev Agent Hunk", run = function() sh.next_hunk() end },
        { key = km.preview_hunk or "<leader>av", desc = "Preview Hunk Diff Float", run = function() sh.preview_hunk() end },
        { key = km.accept_hunk or "<leader>ay", desc = "Accept Single Hunk Under Cursor", run = function() sh.accept_hunk() end },
        { key = km.revert_hunk or "<leader>aU", desc = "Revert Single Hunk Under Cursor", run = function() sh.revert_hunk() end },
        { key = (km.accept_diff or "<leader>aY") .. " / " .. (km.deny_diff or "<leader>aN"), desc = "Quick Accept / Deny Pending Edit Diff or Approval", run = function() sh.accept_diff() end },
        { key = km.add_comment or "<leader>ac", desc = "Add Inline PR Review Comment", run = function() sh.add_comment() end },
        { key = km.dispatch_comments or "<leader>aC", desc = "Dispatch Queued Review Comments", run = function() sh.dispatch_comments() end },
      },
    },
    {
      title = "Swarms, Arena Worktrees & Auto-Verify TDD",
      icon = "󱐋",
      hl = "SuperHarnessHelpSecSwarm",
      items = {
        { key = km.arena or "<leader>aW", desc = "Git Worktree Arena (Race Agents Safely)", run = function() sh.arena() end },
        { key = km.verify or "<leader>aV", desc = "Run Tests & Auto-Send Failure to Agent", run = function() sh.verify() end },
        { key = ":SuperHarness verify-loop", desc = "Self-Healing TDD Verify Loop", run = function() sh.verify_loop() end },
        { key = km.broadcast or "<leader>ab", desc = "Broadcast Prompt to All Live Sessions", run = function() sh.broadcast() end },
      },
    },
  }

  local lines = {}
  local hl_ops = {}
  local first_action_row = nil
  M._line_actions = {}

  local header_icon = "󰚩"
  local header_line = "  " .. header_icon .. "  SuperHarness Interactive Command Palette & Keymap Cheatsheet"
  table.insert(lines, header_line)
  table.insert(hl_ops, { kind = "header", row0 = #lines - 1, icon_end = 2 + #header_icon, line_len = #header_line })

  local top_rule = "  " .. string.rep("═", 76)
  table.insert(lines, top_rule)
  table.insert(hl_ops, { kind = "rule", row0 = #lines - 1, line_len = #top_rule })

  local key_col_width = 26
  local bullet = "•"
  local prefix = "    " .. bullet .. " "

  for _, sec in ipairs(sections) do
    table.insert(lines, "")
    local sec_line = string.format("  ▸ %s  %s", sec.icon, sec.title)
    table.insert(lines, sec_line)
    table.insert(hl_ops, { kind = "section", row0 = #lines - 1, hl = sec.hl, line_len = #sec_line })

    for _, item in ipairs(sec.items) do
      local padded_key = item.key .. string.rep(" ", math.max(0, key_col_width - #item.key))
      local row_line = prefix .. padded_key .. "  " .. item.desc
      table.insert(lines, row_line)
      local row1 = #lines
      if not first_action_row then
        first_action_row = row1
      end
      M._line_actions[row1] = item.run
      table.insert(hl_ops, {
        kind = "item",
        row0 = row1 - 1,
        line = row_line,
        sec_hl = sec.hl,
        bullet_start = 4,
        bullet_end = 4 + #bullet,
        key_start = #prefix,
        key = item.key,
        desc_start = #prefix + #padded_key + 2,
        desc = item.desc,
      })
    end
  end

  table.insert(lines, "")
  local tok_title = "  ▸ 󰌘  Inline @-Tokens (inside Prompt Composer & Inline Mini-Bar)"
  table.insert(lines, tok_title)
  table.insert(hl_ops, { kind = "token_header", row0 = #lines - 1, line = tok_title })

  local tok_rows = {
    "    @file  @sel  @scope  @diag  @wdiag  @diff  @staged  @bufs",
    "    @qf  @term  @log  @test  @img  @changes  @tray",
  }
  for _, trow in ipairs(tok_rows) do
    table.insert(lines, trow)
    table.insert(hl_ops, { kind = "tokens", row0 = #lines - 1, line = trow })
  end

  table.insert(lines, "")
  local bot_rule = "  " .. string.rep("─", 76)
  table.insert(lines, bot_rule)
  table.insert(hl_ops, { kind = "rule", row0 = #lines - 1, line_len = #bot_rule })

  local footer_line = "  <CR> Execute Selected Action  │  j/k Navigate  │  q / ? / <Esc> Close"
  table.insert(lines, footer_line)
  table.insert(hl_ops, { kind = "footer", row0 = #lines - 1, line = footer_line })

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "super_harness_help"
  vim.b[buf].super_harness_buf = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  -- Apply rich extmark highlights across every line
  for _, op in ipairs(hl_ops) do
    if op.kind == "header" then
      add_hl(buf, op.row0, 2, op.icon_end, "SuperHarnessHelpIcon")
      add_hl(buf, op.row0, op.icon_end, op.line_len, "SuperHarnessHelpTitle")
    elseif op.kind == "rule" then
      add_hl(buf, op.row0, 2, op.line_len, "SuperHarnessHelpRule")
    elseif op.kind == "section" then
      add_hl(buf, op.row0, 2, op.line_len, op.hl)
    elseif op.kind == "item" then
      add_hl(buf, op.row0, op.bullet_start, op.bullet_end, op.sec_hl)
      highlight_key_col(buf, op.row0, op.line, op.key_start, op.key)
      highlight_desc_col(buf, op.row0, op.desc_start, op.desc)
    elseif op.kind == "token_header" then
      local p_start = op.line:find("(", 1, true)
      if p_start then
        add_hl(buf, op.row0, 2, p_start - 1, "SuperHarnessHelpSecTokens")
        add_hl(buf, op.row0, p_start - 1, #op.line, "SuperHarnessHelpNote")
      else
        add_hl(buf, op.row0, 2, #op.line, "SuperHarnessHelpSecTokens")
      end
    elseif op.kind == "tokens" then
      local pos = 1
      while true do
        local s, e = op.line:find("@[%w_%-]+", pos)
        if not s then
          break
        end
        add_hl(buf, op.row0, s - 1, e, "SuperHarnessHelpToken")
        pos = e + 1
      end
    elseif op.kind == "footer" then
      add_hl(buf, op.row0, 2, #op.line, "SuperHarnessHelpFooterText")
      for _, key_pat in ipairs({ "<CR>", "j/k", " q ", " ? ", "<Esc>" }) do
        local s, e = op.line:find(key_pat, 1, true)
        if s then
          local trim = (key_pat == " q " or key_pat == " ? ")
          local cs = trim and s or (s - 1)
          local ce = trim and (e - 1) or e
          add_hl(buf, op.row0, cs, ce, "SuperHarnessHelpFooterKey")
        end
      end
      local pos = 1
      while true do
        local s, e = op.line:find("│", pos, true)
        if not s then
          break
        end
        add_hl(buf, op.row0, s - 1, e, "SuperHarnessHelpRule")
        pos = e + 1
      end
    end
  end

  vim.bo[buf].modifiable = false
  M._buf = buf

  local cols = vim.o.columns
  local rows = vim.o.lines - vim.o.cmdheight
  local width = math.min(98, math.max(82, math.floor(cols * 0.80)))
  local height = math.min(#lines + 1, math.max(18, math.floor(rows * 0.86)))

  M._win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((rows - height) / 2),
    col = math.floor((cols - width) / 2),
    style = "minimal",
    border = (config.options.ui and config.options.ui.float and config.options.ui.float.border) or "rounded",
    title = " 󰚩 SuperHarness Help & Palette ",
    title_pos = "center",
  })
  vim.wo[M._win].cursorline = true

  if first_action_row then
    pcall(vim.api.nvim_win_set_cursor, M._win, { first_action_row, 0 })
  end

  local mopts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", M.close, mopts)
  vim.keymap.set("n", "?", M.close, mopts)
  vim.keymap.set("n", "<Esc>", M.close, mopts)
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(M._win)[1]
    local fn = M._line_actions[row]
    if fn then
      M.close()
      pcall(fn)
    end
  end, mopts)

  return M._win
end

function M.toggle()
  if M._win and vim.api.nvim_win_is_valid(M._win) then
    M.close()
    return nil
  end
  return M.open()
end

return M
