local config = require("super_harness.config")

local M = {}

M._buf = nil
M._win = nil
M._line_actions = {}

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

--- Open an interactive floating Keymap Cheatsheet & Command Palette (press <CR> on any row to run it!)
function M.open()
  M.close()
  local km = config.options.keymaps or {}
  local sh = require("super_harness")

  local sections = {
    {
      title = "Sessions & Windows",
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
      items = {
        { key = km.arena or "<leader>aW", desc = "Git Worktree Arena (Race Agents Safely)", run = function() sh.arena() end },
        { key = km.verify or "<leader>aV", desc = "Run Tests & Auto-Send Failure to Agent", run = function() sh.verify() end },
        { key = ":SuperHarness verify-loop", desc = "Self-Healing TDD Verify Loop", run = function() sh.verify_loop() end },
        { key = km.broadcast or "<leader>ab", desc = "Broadcast Prompt to All Live Sessions", run = function() sh.broadcast() end },
      },
    },
  }

  local lines = {}
  M._line_actions = {}
  table.insert(lines, "  󰚩  SuperHarness Interactive Command Palette & Keymap Cheatsheet")
  table.insert(lines, "  " .. string.rep("═", 74))

  for _, sec in ipairs(sections) do
    table.insert(lines, "")
    table.insert(lines, "  ▸ " .. sec.title)
    for _, item in ipairs(sec.items) do
      table.insert(lines, string.format("    %-26s  %s", item.key, item.desc))
      M._line_actions[#lines] = item.run
    end
  end

  table.insert(lines, "")
  table.insert(lines, "  ▸ Inline @-Tokens (inside Prompt Composer & Inline Mini-Bar)")
  table.insert(lines, "    @file @sel @scope @diag @wdiag @diff @staged @bufs @qf @term @log @test @img @changes @tray")
  table.insert(lines, "")
  table.insert(lines, "  " .. string.rep("─", 74))
  table.insert(lines, "  <CR> Execute Selected Action | q / <Esc> Close")

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "super_harness_help"
  vim.b[buf].super_harness_buf = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  M._buf = buf

  local cols = vim.o.columns
  local rows = vim.o.lines - vim.o.cmdheight
  local width = math.min(96, math.max(78, math.floor(cols * 0.78)))
  local height = math.min(#lines + 1, math.max(18, math.floor(rows * 0.84)))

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

  local mopts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", M.close, mopts)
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

return M
