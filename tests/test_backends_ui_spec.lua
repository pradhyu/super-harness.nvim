local sh = require("super_harness")
local backends = require("super_harness.backends")
local state = require("super_harness.state")
local window = require("super_harness.ui.window")
local input = require("super_harness.ui.input")
local hud = require("super_harness.ui.hud")
local diffsplit = require("super_harness.review.diffsplit")
local health = require("super_harness.health")
local adapters = require("super_harness.adapters")

local function assert_true(c, m) if not c then error("FAIL: " .. (m or "")) end end
local function assert_eq(a, b, m) if a ~= b then error(string.format("FAIL: expected %s got %s (%s)", tostring(b), tostring(a), m or "")) end end

local hist_file = vim.fn.tempname() .. "_ui_hist.json"
sh.setup({
  project_config = false,
  ui = { auto_insert = false },
  sync = { fs_watch = false },
  notifications = { enabled = false },
  prompts = { history_file = hist_file },
  adapters = {
    mock_cli = {
      label = "Mock Cat Agent",
      cmd = { "cat" },
      submit_delay_ms = 0,
    },
  },
})

-- Spawn, hide, show, zoom, send, broadcast, kill
local s1, err1 = backends.spawn("mock_cli", { layout = "float", name = "builder" })
assert_true(s1 ~= nil, "spawned mock_cli: " .. tostring(err1))
assert_eq(s1.id, "builder", "named session ID preserved")
assert_true(window.is_visible(s1), "window visible")
assert_true(sh.statusline():find("builder", 1, true) ~= nil, "statusline shows session")

backends.hide(s1.id)
assert_true(not window.is_visible(s1), "hidden")
backends.show(s1.id, "float")
assert_true(window.is_visible(s1), "shown")

-- Visual-mode `q` hides floating harness view and returns to Normal mode without killing session
for _, vkey in ipairs({ "v", "V", "\22" }) do
  vim.api.nvim_set_current_win(s1.winid)
  vim.api.nvim_feedkeys(vkey .. "q", "mx", false)
  assert_true(not window.is_visible(s1), "visual-mode q hid floating harness (" .. vim.inspect(vkey) .. ")")
  assert_eq(vim.api.nvim_get_mode().mode, "n", "returned to normal mode after hiding float from visual mode")
  assert_true(s1.state ~= "exited", "session kept alive in background after float visual-mode q")
  backends.show(s1.id, "float")
  assert_true(window.is_visible(s1), "re-shown float")
end

-- Visual-mode `q` hides side drawer harness view and returns to Normal mode without killing session
backends.hide(s1.id)
backends.show(s1.id, "drawer")
assert_true(window.is_visible(s1), "shown in side drawer")
for _, vkey in ipairs({ "v", "V", "\22" }) do
  vim.api.nvim_set_current_win(s1.winid)
  vim.api.nvim_feedkeys(vkey .. "q", "mx", false)
  assert_true(not window.is_visible(s1), "visual-mode q hid side drawer harness (" .. vim.inspect(vkey) .. ")")
  assert_eq(vim.api.nvim_get_mode().mode, "n", "returned to normal mode after hiding drawer from visual mode")
  assert_true(s1.state ~= "exited", "session kept alive in background after drawer visual-mode q")
  backends.show(s1.id, "drawer")
  assert_true(window.is_visible(s1), "re-shown drawer")
end

-- Visual-mode `q` closes/hides Prompt Changes Sidebar
local changes_sidebar = require("super_harness.ui.changes_sidebar")
changes_sidebar.open({ focus = true })
assert_true(changes_sidebar.is_open(), "changes sidebar opened")
vim.api.nvim_feedkeys("vq", "mx", false)
assert_true(not changes_sidebar.is_open(), "visual-mode q hid changes sidebar")
assert_eq(vim.api.nvim_get_mode().mode, "n", "returned to normal mode after hiding changes sidebar")

backends.hide(s1.id)
backends.show(s1.id, "float")

-- Layout movement & float <-> sidebar switching (prevents getting trapped in float after <leader>aA)
-- 1. Toggle from float back to sidebar via prefer_docked (<leader>aa behavior)
sh.toggle(nil, { prefer_docked = true })
assert_true(window.is_visible(s1), "prefer_docked switched visible float back to sidebar instead of trapping")
assert_eq(s1.layout, "drawer", "layout moved back to drawer (side)")
assert_eq(vim.api.nvim_win_get_config(s1.winid).relative, "", "window is now a docked split, not a float")

-- 2. Toggle float (<leader>aA), hide it, then toggle sidebar (<leader>aa) -> opens in sidebar!
sh.toggle(nil, { layout = "float" })
assert_eq(s1.layout, "float", "switched to float via toggle_float")
assert_eq(vim.api.nvim_win_get_config(s1.winid).relative, "editor", "window is now floating")
sh.toggle(nil, { layout = "float" })
assert_true(not window.is_visible(s1), "toggle_float hid floating window")
sh.toggle(nil, { prefer_docked = true })
assert_true(window.is_visible(s1), "prefer_docked re-opened hidden session")
assert_eq(s1.layout, "drawer", "re-opened in sidebar instead of staying stuck in float")

-- 3. Explicit toggle_layout (<leader>am / <M-m>) & set_layout / :SuperHarness layout
sh.toggle_layout()
assert_eq(s1.layout, "float", "toggle_layout flipped drawer -> float")
sh.toggle_layout()
assert_eq(s1.layout, "drawer", "toggle_layout flipped float -> drawer")

sh.set_layout("left")
assert_eq(s1.layout, "drawer", "set_layout('left') uses drawer")
assert_eq(s1.drawer_position, "left", "drawer_position set to left")
sh.set_layout("right")
assert_eq(s1.drawer_position, "right", "drawer_position set to right")
sh.set_layout("bottom")
assert_eq(s1.layout, "bottom", "set_layout('bottom') moved to bottom split")
sh.toggle_layout()
assert_eq(s1.layout, "float", "toggle_layout flipped bottom -> float")
sh.toggle_layout()
assert_eq(s1.layout, "bottom", "toggle_layout restored last docked layout (bottom)")

vim.cmd("SuperHarness layout side")
assert_eq(s1.layout, "drawer", ":SuperHarness layout side moved to sidebar")
vim.cmd("SuperHarness move float")
assert_eq(s1.layout, "float", ":SuperHarness move float moved to float")
vim.cmd("SuperHarness layout toggle")
assert_eq(s1.layout, "drawer", ":SuperHarness layout toggle moved back to sidebar")

-- <M-m> layout toggle keymap bound inside harness terminal buffer
local has_alt_m = false
for _, m in ipairs(vim.api.nvim_buf_get_keymap(s1.bufnr, "t")) do
  if m.lhs and m.lhs:lower() == "<m-m>" then
    has_alt_m = true
    break
  end
end
assert_true(has_alt_m, "<M-m> layout toggle keymap bound in harness terminal buffer")

backends.hide(s1.id)
backends.show(s1.id, "float")
backends.zoom(s1.id)
assert_true(s1.zoomed, "zoomed")
backends.zoom(s1.id)
assert_true(not s1.zoomed, "unzoomed")

local ok_send = backends.send("ping", { id = s1.id, focus = false })
assert_true(ok_send, "send succeeded")

local s2 = backends.spawn("mock_cli", { layout = "background", name = "reviewer" })
assert_true(s2 ~= nil and s2.winid == nil, "background worker spawned without window")
assert_eq(backends.broadcast("arena test"), 2, "broadcast hit both sessions")
backends.kill_all()
assert_eq(#state.list(), 0, "all sessions killed")

-- Terminal gf/click ref parser
local tmp = vim.fn.tempname() .. ".lua"
vim.fn.writefile({ "return 1" }, tmp)
local sample = "Check `" .. tmp .. ":12:4` and @" .. tmp .. ":L5-L8"
local p1, l1, c1 = window.parse_file_ref_at(sample, 10, "/tmp")
assert_eq(p1, tmp, "parsed path:line:col")
assert_eq(l1, 12, "parsed line 12")
assert_eq(c1, 4, "parsed col 4")

local p2, l2 = window.parse_file_ref_token("**" .. tmp .. ":37-44**", "/tmp")
assert_eq(p2, tmp, "parsed markdown bold path:start-end")
assert_eq(l2, 37, "parsed start line 37 from range")

local p3, l3 = window.parse_file_ref_token("[setup](file://" .. tmp .. "#L10-L20)", "/tmp")
assert_eq(p3, tmp, "parsed markdown file://#L10-L20 link")
assert_eq(l3, 10, "parsed line 10 from #L10-L20")

local p4, l4 = window.parse_file_ref_in_line("  • Window #1000 — " .. tmp .. ":5 (buf #39):", "/tmp")
assert_eq(p4, tmp, "line scan found embedded file:line ref")
assert_eq(l4, 5, "line scan parsed line 5")

-- Background notifications & attention detection
local nvim_term = require("super_harness.backends.nvim_term")
local agy_adapter = adapters.get("antigravity")
assert_eq(agy_adapter.status_detector("Bypass Sandbox Mode: Always Allow / Deny"), "awaiting_input", "detects approval prompt")
assert_eq(agy_adapter.status_detector("Proceed with changes? [y/N]"), "awaiting_input", "detects explicit [y/N] prompt")
assert_eq(
  agy_adapter.status_detector("I fixed the approval popup and permission check:\n1. First item\n2. Second item\nConfirm if this looks good."),
  nil,
  "does not false-positive on normal prose mentioning approve/permission/confirm or numbered lists"
)
assert_eq(
  agy_adapter.status_detector("1. Option A\n2. Option B\n3. Other\n↑/↓ to navigate · Enter to select · Esc to cancel"),
  "awaiting_input",
  "detects interactive ask_question selector prompt"
)
assert_eq(
  agy_adapter.status_detector("Question 1/2\nSelect all that apply\nSpace to toggle · Enter to submit"),
  "awaiting_input",
  "detects multi-select ask_question prompt"
)

local bg_sess = { id = "antigravity#bg", winid = nil, bufnr = nil, adapter = agy_adapter }
assert_true(nvim_term.is_in_background(bg_sess), "hidden session is in background")
assert_true(
  not nvim_term._notify_session(bg_sess, "attention", "SuperHarness", "Needs approval", vim.log.levels.WARN),
  "respects notifications.enabled = false"
)
sh.config.options.notifications.enabled = true
assert_true(
  nvim_term._notify_session(bg_sess, "attention", "SuperHarness", "Needs approval", vim.log.levels.WARN),
  "fires attention notification when hidden"
)
assert_true(
  not nvim_term._notify_session(bg_sess, "attention", "SuperHarness", "Needs approval", vim.log.levels.WARN),
  "respects per-kind cooldown to prevent spam"
)
assert_true(
  nvim_term._notify_session(bg_sess, "complete", "SuperHarness", "Done", vim.log.levels.INFO),
  "fires complete notification independently of attention cooldown"
)

-- Auto-open modal float on attention (terminal style) while preserving original session layout
local modal_sess = backends.spawn("mock_cli", { layout = "drawer", name = "modal_test" })
assert_true(modal_sess ~= nil, "spawned modal_test")
backends.hide(modal_sess.id)
assert_true(not window.is_visible(modal_sess), "modal_test hidden before attention")
sh.config.options.notifications.auto_open_on_attention = true
sh.config.options.notifications.attention_style = "terminal"
sh.config.options.notifications.attention_layout = "float"
assert_true(
  nvim_term._notify_session(modal_sess, "attention", "SuperHarness", "Approve?", vim.log.levels.WARN),
  "fires attention notification for real session"
)
assert_true(window.is_visible(modal_sess), "auto-opened modal window on attention (terminal style)")
assert_eq(modal_sess.layout, "drawer", "preserved original session layout after temporary modal")
local win_cfg = vim.api.nvim_win_get_config(modal_sess.winid)
assert_eq(win_cfg.relative, "editor", "attention modal opened as floating window")
backends.kill(modal_sess.id)

-- Default Neovim-style native approval popup (not inside raw harness terminal)
local approval = require("super_harness.ui.approval")
sh.config.options.notifications.attention_style = "neovim"

local parsed_single = approval.parse_prompt(table.concat({
  "Approval test harness: would you like to approve this test action?",
  "  ❯ 1. (Recommended) Approve test action",
  "    2. Deny test action",
  "    3. Other",
  "  ↑/↓ navigate · Enter to select · Esc to cancel",
}, "\n"))
assert_eq(parsed_single.kind, "select", "parsed single-select prompt")
assert_eq(#parsed_single.options, 3, "parsed 3 single-select options")
assert_eq(parsed_single.initial_idx, 1, "detected initial cursor on option 1")
assert_true(parsed_single.options[3].is_other == true, "detected Other option")
local single_steps = approval.build_keystrokes(parsed_single, { type = "select", idx = 2 })
assert_eq(#single_steps, 2, "single-select option 2 sends Down + Enter")
assert_eq(single_steps[1].seq, "\27[B", "first keystroke is Down arrow")
assert_eq(single_steps[2].seq, "\r", "second keystroke is Enter")

local parsed_multi = approval.parse_prompt(table.concat({
  "Question 1/2",
  "Multi-select test (1/2): which checks should be included?",
  "Select all that apply",
  "  ❯ [ ] 1. Option A",
  "    [ ] 2. Option B",
  "    [ ] 3. Option C",
  "  Space to toggle · Enter to submit · Esc to cancel",
}, "\n"))
assert_eq(parsed_multi.kind, "multi_select", "parsed multi-select prompt")
assert_eq(parsed_multi.progress, "1/2", "parsed Question 1/2 progress badge")
assert_eq(#parsed_multi.options, 3, "parsed 3 multi-select options")
local multi_steps = approval.build_keystrokes(parsed_multi, { type = "multi_select", checked = { [1] = true, [3] = true } })
assert_eq(multi_steps[1].seq, " ", "toggles option 1 with Space")
assert_eq(multi_steps[2].seq, "\27[B", "moves down to option 2")
assert_eq(multi_steps[3].seq, "\27[B", "moves down to option 3")
assert_eq(multi_steps[4].seq, " ", "toggles option 3 with Space")
assert_eq(multi_steps[5].seq, "\r", "submits multi-select with Enter")

-- Prose numbered list must NOT be treated as an interactive popup
local parsed_prose = approval.parse_prompt(table.concat({
  "I checked the approval popup and found 3 bugs:",
  "1. False-positive prompt detection",
  "2. Focus stealing while typing",
  "3. Fallback sends y blindly",
}, "\n"))
assert_true(not parsed_prose.is_interactive, "prose numbered list is not interactive")

-- Unnumbered cursor menu with numbered scrollback above it must parse ONLY the real menu options
local parsed_unnumbered = approval.parse_prompt(table.concat({
  "Previous response:",
  "1. Old list item one",
  "2. Old list item two",
  "",
  "Run `git push` outside sandbox?",
  "  ❯ Allow once",
  "    Always allow `git push`",
  "    Deny",
  "  ↑/↓ navigate · Enter to select · Esc to cancel",
}, "\n"))
assert_true(parsed_unnumbered.is_interactive, "unnumbered cursor menu is interactive")
assert_eq(parsed_unnumbered.kind, "select", "unnumbered cursor menu is select")
assert_eq(#parsed_unnumbered.options, 3, "parsed exact 3 unnumbered options without scrollback list")
assert_eq(parsed_unnumbered.options[1].label, "Allow once", "option 1 is Allow once")
assert_eq(parsed_unnumbered.options[2].label, "Always allow `git push`", "option 2 is Always allow")
assert_eq(parsed_unnumbered.options[3].label, "Deny", "option 3 is Deny")
assert_eq(parsed_unnumbered.initial_idx, 1, "cursor starts on Allow once")

-- Auto-open refuses to open on non-interactive prose
assert_eq(approval.open(nil, { text = "1. Not a prompt\n2. Just prose", auto = true }), nil, "auto-open skips non-interactive prose")

-- Thinking / running agy screen with `Esc to cancel`, token arrows `↑/↓`, and normal `❯` input box must NOT trigger awaiting_input or scrape status bar as options
local agy_thinking_screen = table.concat({
  "Thinking... (Esc to cancel)",
  "Editing lua/super_harness/ui/input.lua",
  "────────────────────────────────────────",
  "❯ ",
  "gemini-4  ↑1.2k ↓500 tokens  ctrl+c cancel  42%",
}, "\n")
assert_eq(agy_adapter.status_detector(agy_thinking_screen), "executing", "thinking/running screen with Esc to cancel is NOT awaiting_input")
local parsed_thinking = approval.parse_prompt(agy_thinking_screen)
assert_true(not parsed_thinking.is_interactive, "thinking screen with ❯ and status bar is NOT interactive")

-- Idle agy screen with normal `❯` prompt and footer lines below must NOT be scraped as options
local agy_idle_screen = table.concat({
  "Done! All tests pass.",
  "",
  "❯ ",
  "gemini-4 · ~/repo · ↑/↓ history",
  "Enter to send · Esc to cancel",
}, "\n")
assert_eq(agy_adapter.status_detector(agy_idle_screen), nil, "idle agy input bar is NOT awaiting_input")
local parsed_idle = approval.parse_prompt(agy_idle_screen)
assert_true(not parsed_idle.is_interactive, "idle agy input bar is NOT interactive")

-- Real interactive agy menu with status bar lines BELOW the nav hint must parse ONLY the real menu options
local agy_menu_with_footer = table.concat({
  "Run `git push` outside sandbox?",
  "  ❯ Allow once",
  "    Always allow `git push`",
  "    Deny",
  "  ↑/↓ navigate · Enter to select · Esc to cancel",
  "────────────────────────────────────────",
  "gemini-4  ↑1.2k ↓500 tokens  42%",
}, "\n")
local parsed_menu_footer = approval.parse_prompt(agy_menu_with_footer)
assert_true(parsed_menu_footer.is_interactive, "real menu with footer below nav hint is interactive")
assert_eq(#parsed_menu_footer.options, 3, "only real options above nav hint are parsed (footer ignored)")
assert_eq(parsed_menu_footer.options[3].label, "Deny", "last option is Deny, not status bar")

-- Rendered-screen TUI attention detection opens Neovim-style approval popup & auto-closes when cleared
local tui_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(tui_buf, 0, -1, false, {
  "Test popup question for super-harness.nvim:",
  "  ❯ 1. (Recommended) Popup appeared in Neovim style",
  "    2. Other",
  "  ↑/↓ navigate · Enter to select · Esc to cancel",
  "",
  "",
})
local tui_sess = {
  id = "antigravity#tui",
  bufnr = tui_buf,
  winid = nil,
  layout = "drawer",
  state = "thinking",
  adapter = agy_adapter,
}
assert_eq(nvim_term._check_rendered_screen(tui_sess), "awaiting_input", "detects ask_question from rendered buffer tail")
assert_eq(tui_sess.state, "awaiting_input", "transitions session state to awaiting_input")
assert_true(approval.is_open(), "auto-opened Neovim-style approval popup from rendered ask_question")
assert_true(not window.is_visible(tui_sess), "did not open raw harness terminal when attention_style == neovim")
approval.move(1)
assert_eq(approval._cursor, 2, "j/k move updates Neovim popup cursor")
-- Confirming records prompt signature so identical screen does NOT re-open in a loop
approval.confirm_current(1)
assert_true(not approval.is_open(), "closed popup after confirming")
assert_eq(nvim_term._check_rendered_screen(tui_sess), "awaiting_input", "prompt still on screen before agent updates")
assert_true(not approval.is_open(), "did not re-open popup on identical already-submitted prompt")
-- Once user answers and prompt disappears from screen, state recovers & signature resets
vim.api.nvim_buf_set_lines(tui_buf, 0, -1, false, { "Received your answer.", "Ready for next prompt." })
assert_eq(nvim_term._check_rendered_screen(tui_sess), nil, "clears awaiting_input when prompt leaves screen")
assert_eq(tui_sess.state, "thinking", "recovers state so future prompts can notify again")
assert_eq(tui_sess._last_prompt_sig, nil, "cleared prompt signature once prompt left screen")
assert_true(not approval.is_open(), "auto-closed Neovim approval popup when prompt left screen")

-- Do NOT auto-open approval popup while the session buffer is visible in the current tabpage
-- (even if unfocused in another split or when Neovim itself is unfocused)
vim.api.nvim_buf_set_lines(tui_buf, 0, -1, false, {
  "Visible buffer prompt test:",
  "  ❯ 1. Allow once",
  "    2. Deny",
  "  ↑/↓ navigate · Enter to select · Esc to cancel",
})
local other_win = vim.api.nvim_get_current_win()
vim.cmd("vsplit")
local visible_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(visible_win, tui_buf)
tui_sess.winid = visible_win
tui_sess.state = "thinking"
tui_sess._last_notify = {}
vim.api.nvim_set_current_win(other_win) -- visible, but unfocused
assert_true(window.is_buf_visible(tui_sess), "tui_buf is visible in current tabpage")
assert_eq(nvim_term._check_rendered_screen(tui_sess), "awaiting_input", "detects awaiting_input on visible buffer")
assert_true(not approval.is_open(), "does NOT auto-open popup when session buffer is visible in current tabpage")
-- Closing the split makes the buffer hidden -> auto-open works again
vim.api.nvim_win_close(visible_win, true)
tui_sess.winid = nil
tui_sess.state = "thinking"
tui_sess._last_notify = {}
assert_true(not window.is_buf_visible(tui_sess), "tui_buf is no longer visible")
assert_eq(nvim_term._check_rendered_screen(tui_sess), "awaiting_input", "detects awaiting_input on hidden buffer")
assert_true(approval.is_open(), "auto-opens popup once session buffer is not visible")
approval.close()
pcall(vim.api.nvim_buf_delete, tui_buf, { force = true })

sh.config.options.notifications.enabled = false

-- Composer @-token expansion, Vim prompt commands, pending selection auto-attach, HUD, Review Drawer, Health
vim.cmd("edit " .. vim.fn.fnameescape(tmp))
local code_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(code_buf, 0, -1, false, { "local a = 1", "local b = 2", "return a + b" })
local exp = input.expand_tokens("Fix @file and keep @mention", { adapter = adapters.get("claude"), bufnr = code_buf })
assert_true(exp:find("@mention", 1, true) ~= nil, "unknown @mention preserved")

-- Pending visual selection auto-attaches into Neovim Prompt Composer as compact reference
state.set_pending_selection({ bufnr = code_buf, start_line = 1, end_line = 3 })
input.open({ layout = "bottom" })
assert_true(input._win ~= nil and vim.api.nvim_win_is_valid(input._win), "Prompt Composer opened in bottom layout")
local composer_lines = vim.api.nvim_buf_get_lines(input._buf, 0, -1, false)
assert_true(composer_lines[1]:find("%[Copied 3 lines from @") ~= nil, "Prompt Composer auto-populated compact selection ref")
assert_eq(state.consume_pending_selection(5000), nil, "pending selection consumed once")
-- :Clear buffer-local Ex command clears prompt text quickly
vim.cmd("Clear")
local cleared_lines = vim.api.nvim_buf_get_lines(input._buf, 0, -1, false)
assert_eq(cleared_lines[1], "", ":Clear emptied Prompt Composer buffer")

-- <C-r> / :History recalls previous prompt into Prompt Composer for editing
assert_eq(sh.config.options.ui.prompt_composer.history_key, "<C-r>", "default composer history_key is <C-r>")
local has_cr_n, has_cr_i, has_esc_n = false, false, false
for _, m in ipairs(vim.api.nvim_buf_get_keymap(input._buf, "n")) do
  if m.lhs and m.lhs:lower() == "<c-r>" then has_cr_n = true end
  if m.lhs and m.lhs:lower() == "<esc>" then has_esc_n = true end
end
for _, m in ipairs(vim.api.nvim_buf_get_keymap(input._buf, "i")) do
  if m.lhs and m.lhs:lower() == "<c-r>" then has_cr_i = true end
end
assert_true(has_cr_n and has_cr_i, "<C-r> history keymap bound in both Normal and Insert modes in Prompt Composer")
assert_true(has_esc_n, "<Esc> close keymap bound in Normal mode in Prompt Composer")

local context_mod = require("super_harness.context")
local picker_mod = require("super_harness.ui.picker")
context_mod.record_history("Earlier prompt", "antigravity")
context_mod.record_history("Previous multi-line prompt\nwith second line to edit", "antigravity")
local orig_picker_select = picker_mod.select
local captured_pick = nil
picker_mod.select = function(popts)
  captured_pick = popts
  popts.on_select(popts.items[1])
end
vim.cmd("History")
picker_mod.select = orig_picker_select
assert_true(captured_pick ~= nil and #captured_pick.items >= 2, ":History opened picker with previous prompts")
assert_eq(captured_pick.items[1].prompt, "Previous multi-line prompt\nwith second line to edit", ":History orders most recent prompt first")
assert_true(type(captured_pick.preview_item) == "function", ":History provides preview_item for Telescope/Snacks previewer")
local recalled_lines = vim.api.nvim_buf_get_lines(input._buf, 0, -1, false)
assert_eq(recalled_lines[1], "Previous multi-line prompt", ":History loaded line 1 into Prompt Composer")
assert_eq(recalled_lines[2], "with second line to edit", ":History loaded line 2 into Prompt Composer")

vim.cmd("Close")
assert_eq(input._win, nil, ":Close closed Prompt Composer")

-- Toggle opt-in Neovim prompt mode
assert_eq(sh.toggle_prompt_mode(true), true, "enabled nvim_prompt mode")
input.close()
assert_eq(sh.toggle_prompt_mode(false), false, "disabled nvim_prompt mode")

hud.open("sessions")
assert_true(hud._win ~= nil and vim.api.nvim_win_is_valid(hud._win), "HUD opened")
hud._tab = "tray"; hud.render()
hud._tab = "review"; hud.render()
hud.close()

diffsplit.open()
assert_true(diffsplit._win ~= nil and vim.api.nvim_win_is_valid(diffsplit._win), "Review drawer opened")
diffsplit.close()

-- Collapsible Q&A Transcript tests
local transcript = require("super_harness.ui.transcript")
local tmp_jsonl = vim.fn.tempname() .. ".jsonl"
vim.fn.writefile({
  vim.json.encode({
    type = "USER_INPUT",
    content = "<USER_REQUEST>\nHow do I fold Q&A turns?\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>",
    created_at = "2026-11-19T06:00:00Z",
  }),
  vim.json.encode({
    type = "PLANNER_RESPONSE",
    content = "Press <CR> or za to collapse and expand turns.",
    created_at = "2026-11-19T06:00:02Z",
  }),
  vim.json.encode({
    type = "USER_INPUT",
    content = "<USER_REQUEST>\nHow do I filter by topic?\n</USER_REQUEST>",
    created_at = "2026-11-19T06:01:00Z",
  }),
  vim.json.encode({
    type = "PLANNER_RESPONSE",
    content = "Press f and type a keyword to focus on related turns.",
    created_at = "2026-11-19T06:01:03Z",
  }),
}, tmp_jsonl)

local parsed_turns = transcript.parse_antigravity_jsonl(tmp_jsonl)
assert_eq(#parsed_turns, 2, "parsed 2 turns from Antigravity transcript.jsonl")
assert_eq(parsed_turns[1].question, "How do I fold Q&A turns?", "extracted clean USER_REQUEST 1")
assert_true(parsed_turns[1].answer:find("za", 1, true) ~= nil, "extracted PLANNER_RESPONSE 1")

transcript.open({ transcript_path = tmp_jsonl })
assert_true(transcript.is_open(), "Collapsible Q&A transcript window opened")
assert_eq(#transcript._visible_turns, 2, "2 visible turns rendered")

-- Collapse single turn
transcript.set_collapsed(1, true)
assert_true(transcript._visible_turns[1].collapsed == true, "turn 1 collapsed")
assert_true(transcript._visible_turns[2].collapsed == false, "turn 2 remains expanded")
local lines_after_collapse = vim.api.nvim_buf_get_lines(transcript._buf, 0, -1, false)
local joined_collapsed = table.concat(lines_after_collapse, "\n")
assert_true(joined_collapsed:find("▸ %[Q1%]") ~= nil, "collapsed turn 1 renders ▸ icon")
assert_true(joined_collapsed:find("▾ %[Q2%]") ~= nil, "expanded turn 2 renders ▾ icon")

-- Focus mode + pin
transcript.toggle_pin(1)
assert_true(transcript._visible_turns[1].pinned == true, "turn 1 pinned")
transcript.focus_turn(2)
assert_true(transcript._visible_turns[2].collapsed == false, "focused turn 2 expanded")
assert_true(transcript._visible_turns[1].collapsed == false, "pinned turn 1 stays expanded during focus")

-- Collapse all & expand all
transcript.collapse_all()
assert_true(transcript._visible_turns[2].collapsed == true, "unpinned turn 2 collapsed on collapse_all")
transcript.expand_all()
assert_true(transcript._visible_turns[1].collapsed == false and transcript._visible_turns[2].collapsed == false, "all turns expanded")

-- Keyword filter
transcript.set_filter("keyword")
assert_eq(#transcript._visible_turns, 1, "filter narrows to 1 matching turn")
assert_eq(transcript._visible_turns[1].id, 2, "matching turn is Q2")
transcript.set_filter(nil)
assert_eq(#transcript._visible_turns, 2, "clearing filter restores all turns")

transcript.close()
assert_true(not transcript.is_open(), "transcript closed cleanly")
vim.fn.delete(tmp_jsonl)

assert_true(pcall(health.check), "health.check passes")
assert_eq(vim.fn.exists(":SuperHarness"), 2, ":SuperHarness command exists")
assert_eq(vim.fn.exists(":SuperHarnessReload"), 2, ":SuperHarnessReload command exists")

-- Configurable quick_edit terminal keymap + floating wait editor ($EDITOR bridge)
local orig_qe = sh.config.options.keymaps.quick_edit
assert_eq(orig_qe, "<M-x>", "default quick_edit keymap is <M-x>")
local qe_sess = backends.spawn("mock_cli", { layout = "float", name = "qe_test" })
assert_true(qe_sess ~= nil and vim.api.nvim_buf_is_valid(qe_sess.bufnr), "spawned qe_test")
local tmaps = vim.api.nvim_buf_get_keymap(qe_sess.bufnr, "t")
local has_qe_map = false
for _, m in ipairs(tmaps) do
  if m.lhs and m.lhs:lower() == "<m-x>" then
    has_qe_map = true
    break
  end
end
assert_true(has_qe_map, "quick_edit keymap <M-x> bound in harness terminal buffer")

local edit_tmp = vim.fn.tempname() .. ".md"
vim.fn.writefile({ "initial prompt text" }, edit_tmp)
local opened = sh.cli.api.open_file(edit_tmp, { wait = true })
assert_true(opened ~= nil and vim.api.nvim_buf_is_valid(opened.bufnr), "open_file wait opened buffer")
local opened_cfg = vim.api.nvim_win_get_config(opened.win_id)
assert_eq(opened_cfg.relative, "editor", "open_file wait from terminal opens in floating window")
assert_eq(vim.bo[opened.bufnr].bufhidden, "wipe", "wait buffer sets bufhidden=wipe so :wq unblocks wait")
vim.api.nvim_win_close(opened.win_id, true)
assert_true(not vim.api.nvim_buf_is_valid(opened.bufnr), "closing wait window wipes buffer and unblocks waiter")
vim.fn.delete(edit_tmp)
backends.kill(qe_sess.id)
sh.config.options.keymaps.quick_edit = orig_qe

-- Hot-reload test
local reloaded = sh.reload()
assert_true(reloaded._initialized == true, ":SuperHarnessReload re-initialized cleanly")

vim.fn.delete(tmp)
vim.fn.delete(hist_file)
print("🎉 ALL BACKENDS & UI TESTS PASSED!")
