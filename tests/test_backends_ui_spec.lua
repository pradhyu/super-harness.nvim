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

-- Originating source file [filename] reference badge, terminal keymaps, and Prompt Composer auto-attach
local ref_dir = vim.fn.tempname() .. "_ref_test"
vim.fn.mkdir(ref_dir, "p")
local ref_file_a = ref_dir .. "/alpha_module.lua"
local ref_file_b = ref_dir .. "/beta_module.lua"
vim.fn.writefile({ "local M = {}", "return M" }, ref_file_a)
vim.fn.writefile({ "local B = {}", "return B" }, ref_file_b)

sh.clear_ref_file()
vim.cmd("edit " .. vim.fn.fnameescape(ref_file_a))
local ref_sess = backends.spawn("mock_cli", { layout = "float", name = "ref_test" })
assert_true(ref_sess ~= nil and window.is_visible(ref_sess), "spawned ref_test from alpha_module.lua")

local tracked_ref = sh.get_ref_file()
assert_true(tracked_ref ~= nil, "captured originating file reference")
assert_eq(tracked_ref.filename, "alpha_module.lua", "tracked ref filename is alpha_module.lua")
assert_true(tracked_ref.enabled == true, "tracked ref starts enabled")

-- Floating window title & footer display [alpha_module.lua]
local function title_to_str(t)
  if type(t) == "string" then
    return t
  end
  if type(t) == "table" then
    local parts = {}
    for _, chunk in ipairs(t) do
      table.insert(parts, type(chunk) == "table" and tostring(chunk[1] or "") or tostring(chunk or ""))
    end
    return table.concat(parts, "")
  end
  return ""
end

local ref_win_cfg = vim.api.nvim_win_get_config(ref_sess.winid)
assert_true(title_to_str(ref_win_cfg.title):find("[alpha_module.lua]", 1, true) ~= nil, "float title displays [alpha_module.lua] badge")
assert_true(title_to_str(ref_win_cfg.footer):find("[alpha_module.lua]", 1, true) ~= nil, "float footer displays [alpha_module.lua] badge")

-- Zoomed float falls back to winbar badge; unzoom restores float title/footer
backends.zoom(ref_sess.id)
assert_true(vim.wo[ref_sess.winid].winbar:find("[alpha_module.lua]", 1, true) ~= nil, "zoomed float displays [alpha_module.lua] in winbar")
backends.zoom(ref_sess.id)
assert_eq(vim.wo[ref_sess.winid].winbar, "", "unzoomed float clears winbar")

-- Docked drawer layout displays [alpha_module.lua] in winbar
sh.set_layout("drawer", ref_sess.id)
assert_true(vim.wo[ref_sess.winid].winbar:find("[alpha_module.lua]", 1, true) ~= nil, "drawer winbar displays [alpha_module.lua] badge")

-- Terminal keymaps <M-r> (insert_ref) and <M-t> (toggle_ref) bound in terminal & normal modes
local has_ins_t, has_tog_t, has_ins_n, has_tog_n = false, false, false, false
for _, m in ipairs(vim.api.nvim_buf_get_keymap(ref_sess.bufnr, "t")) do
  if m.lhs and m.lhs:lower() == "<m-r>" then has_ins_t = true end
  if m.lhs and m.lhs:lower() == "<m-t>" then has_tog_t = true end
end
for _, m in ipairs(vim.api.nvim_buf_get_keymap(ref_sess.bufnr, "n")) do
  if m.lhs and m.lhs:lower() == "<m-r>" then has_ins_n = true end
  if m.lhs and m.lhs:lower() == "<m-t>" then has_tog_n = true end
end
assert_true(has_ins_t and has_ins_n, "<M-r> insert_ref keymap bound in terminal & normal modes")
assert_true(has_tog_t and has_tog_n, "<M-t> toggle_ref keymap bound in terminal & normal modes")

-- insert_ref_file sends adapter-formatted @rel_path without submitting
local orig_be_send = backends.send
local captured_ref_sends = {}
backends.send = function(text, opts)
  table.insert(captured_ref_sends, { text = text, opts = opts })
  return true, nil
end
local ok_ins = sh.insert_ref_file(ref_sess.id)
assert_true(ok_ins, "insert_ref_file succeeded")
assert_eq(#captured_ref_sends, 1, "insert_ref_file called backends.send once")
assert_eq(captured_ref_sends[1].text, "@" .. tracked_ref.rel_path, "insert_ref_file formatted ref using adapter @path style")
assert_eq(captured_ref_sends[1].opts.submit, false, "insert_ref_file does not auto-submit")

-- Toggle ref off updates winbar to (off) and disables active ref
sh.toggle_ref_file()
assert_eq(sh.get_ref_file(), nil, "get_ref_file returns nil when disabled")
assert_true(vim.wo[ref_sess.winid].winbar:find("[alpha_module.lua (off)]", 1, true) ~= nil, "drawer winbar shows (off) when toggled off")

-- Switching to a different code file updates and re-enables the reference badge automatically
vim.cmd("wincmd h")
vim.cmd("edit " .. vim.fn.fnameescape(ref_file_b))
local tracked_b = sh.get_ref_file()
assert_true(tracked_b ~= nil and tracked_b.filename == "beta_module.lua" and tracked_b.enabled == true, "switching to beta_module.lua updated and re-enabled ref")
assert_true(vim.wo[ref_sess.winid].winbar:find("[beta_module.lua]", 1, true) ~= nil, "visible harness winbar refreshed to [beta_module.lua]")

-- Prompt Composer shows [beta_module.lua] badge and auto-attaches @rel_path on submit
input.clear_draft()
input.open()
assert_true(input._win ~= nil and vim.api.nvim_win_is_valid(input._win), "Prompt Composer opened with active ref")
local pc_cfg = vim.api.nvim_win_get_config(input._win)
assert_true(title_to_str(pc_cfg.title):find("[beta_module.lua]", 1, true) ~= nil, "Prompt Composer float title shows [beta_module.lua]")
assert_true(vim.wo[input._win].winbar:find("[beta_module.lua]", 1, true) ~= nil, "Prompt Composer winbar shows [beta_module.lua]")

vim.api.nvim_buf_set_lines(input._buf, 0, -1, false, { "Explain what this module does" })
captured_ref_sends = {}
vim.cmd("Send")
assert_eq(#captured_ref_sends, 1, "Prompt Composer :Send dispatched once")
assert_eq(
  captured_ref_sends[1].text,
  "@" .. tracked_b.rel_path .. "\n\nExplain what this module does",
  "Prompt Composer auto-prepended adapter @rel_path reference"
)

-- Prompt Composer respects adapter-specific ref formatting (e.g. aider /add) and avoids duplicates & slash commands
local aider_ref = input.apply_ref_file("Fix bugs", "Fix bugs", { adapter = adapters.get("aider"), ref = tracked_b })
assert_eq(aider_ref, "/add " .. tracked_b.rel_path .. "\n\nFix bugs", "apply_ref_file formats using aider /add style")
local slash_no_ref = input.apply_ref_file("/compact", "/compact", { adapter = adapters.get("claude"), ref = tracked_b })
assert_eq(slash_no_ref, "/compact", "apply_ref_file does not prepend ref to /slash commands")
local dedup_ref = input.apply_ref_file("Check @" .. tracked_b.rel_path, "Check @file", { adapter = adapters.get("claude"), ref = tracked_b })
assert_eq(dedup_ref, "Check @" .. tracked_b.rel_path, "apply_ref_file does not duplicate already-referenced path")

-- :NoRef in Prompt Composer detaches ref before sending
input.open()
vim.cmd("NoRef")
assert_true(vim.wo[input._win].winbar:find("[beta_module.lua (off)]", 1, true) ~= nil, ":NoRef updates Prompt Composer winbar to (off)")
vim.api.nvim_buf_set_lines(input._buf, 0, -1, false, { "General question without file ref" })
captured_ref_sends = {}
vim.cmd("Send")
assert_eq(captured_ref_sends[1].text, "General question without file ref", ":NoRef sends prompt without prepending file ref")

-- :SuperHarness ref clear clears badge completely
vim.cmd("SuperHarness ref clear")
assert_eq(sh.get_ref_file({ include_disabled = true }), nil, ":SuperHarness ref clear cleared ref")
assert_eq(vim.wo[ref_sess.winid].winbar, "", "clearing ref cleared harness winbar")

backends.send = orig_be_send
backends.kill(ref_sess.id)
vim.fn.delete(ref_dir, "rf")

-- Native file edit diff approval (auto-open in non-auto mode, quick accept/deny/always shortcuts, MCP open_diff)
local edit_diff = require("super_harness.ui.edit_diff")
local ed_dir = vim.fn.tempname() .. "_ed_test"
vim.fn.mkdir(ed_dir, "p")
local calc_file = ed_dir .. "/calc.lua"
vim.fn.writefile({
  "local M = {}",
  "function M.add(a, b)",
  "  return a + b",
  "end",
  "return M",
}, calc_file)

-- 1. Parse numbered TUI edit diff (Claude Code / Antigravity style)
local numbered_edit_screen = table.concat({
  "⏺ Update(" .. calc_file .. ")",
  "  1   local M = {}",
  "  2   function M.add(a, b)",
  "  3 -   return a + b",
  "  3 +   return (a or 0) + (b or 0)",
  "  4   end",
  "",
  "Do you want to make this edit to calc.lua?",
  "  ❯ 1. Yes",
  "    2. Yes, allow all edits during this session",
  "    3. No",
  "  ↑/↓ navigate · Enter to select · Esc to cancel",
}, "\n")
local parsed_ed_prompt = approval.parse_prompt(numbered_edit_screen)
assert_true(parsed_ed_prompt.is_interactive, "numbered edit prompt is interactive")
local parsed_ed_info = edit_diff.parse_tui_edit(numbered_edit_screen, ed_dir, parsed_ed_prompt)
assert_true(parsed_ed_info ~= nil, "parse_tui_edit detected numbered edit diff")
assert_eq(parsed_ed_info.filename, "calc.lua", "edit_diff detected calc.lua")
assert_eq(parsed_ed_info.proposed_lines[3], "  return (a or 0) + (b or 0)", "edit_diff reconstructed proposed line 3 accurately")
assert_eq(parsed_ed_info.accept_idx, 1, "classified accept_idx = 1")
assert_eq(parsed_ed_info.always_idx, 2, "classified always_idx = 2")
assert_eq(parsed_ed_info.deny_idx, 3, "classified deny_idx = 3")

-- 2. Parse unified diff (@@ -a,b +c,d @@)
local unified_edit_screen = table.concat({
  "Edit(" .. calc_file .. ")",
  "--- a/" .. calc_file,
  "+++ b/" .. calc_file,
  "@@ -1,5 +1,5 @@",
  " local M = {}",
  " function M.add(a, b)",
  "-  return a + b",
  "+  return a + b + 1",
  " end",
  "Allow edit to calc.lua? (y/n)",
}, "\n")
local parsed_uni_prompt = approval.parse_prompt(unified_edit_screen)
local parsed_uni_info = edit_diff.parse_tui_edit(unified_edit_screen, ed_dir, parsed_uni_prompt)
assert_true(parsed_uni_info ~= nil, "parse_tui_edit detected unified diff")
assert_eq(parsed_uni_info.proposed_lines[3], "  return a + b + 1", "unified diff reconstructed line 3")

-- 3. Non-file-edit prompt (bash command) must NOT open file edit diff
local bash_prompt = approval.parse_prompt(table.concat({
  "Run `git push` outside sandbox?",
  "  ❯ Allow once",
  "    Always allow `git push`",
  "    Deny",
  "  ↑/↓ navigate · Enter to select · Esc to cancel",
}, "\n"))
assert_eq(edit_diff.parse_tui_edit("Run `git push` outside sandbox?\n  ❯ Allow once\n    Deny\n  Enter to select", ed_dir, bash_prompt), nil, "bash command approval does not trigger file edit diff")

-- 4. Quick accept / always / deny dispatch exact PTY actions & close diff tab cleanly
local dispatched_actions = {}
local mock_ed_sess = {
  id = "claude#ed1",
  adapter = adapters.get("claude"),
  backend = "nvim_term",
  bufnr = vim.api.nvim_create_buf(false, true),
  winid = nil,
  job_id = nil,
  cwd = ed_dir,
  state = "awaiting_input",
}

local act_acc = edit_diff.open_from_tui(mock_ed_sess, parsed_ed_prompt, parsed_ed_info, {
  on_submit = function(action, steps)
    table.insert(dispatched_actions, { action = action, steps = steps })
  end,
})
assert_true(act_acc ~= nil and edit_diff.is_open(), "open_from_tui opened side-by-side edit diff")
assert_true(vim.wo[act_acc.left_win].diff and vim.wo[act_acc.right_win].diff, "both panes are in native diff mode")
assert_true(vim.wo[act_acc.right_win].winbar:find("PROPOSED [calc.lua]", 1, true) ~= nil, "right winbar displays PROPOSED [calc.lua]")
assert_eq(vim.bo[act_acc.right_buf].modifiable, false, "TUI approval diff right pane is read-only")
assert_true(sh.accept_diff(), "global sh.accept_diff() accepted open edit diff")
assert_true(not edit_diff.is_open(), "accept_diff closed edit diff cleanly")
assert_eq(dispatched_actions[1].action.idx, 1, "accept_diff dispatched accept_idx (1)")

-- Always allow (option 2)
mock_ed_sess.state = "awaiting_input"
mock_ed_sess._last_prompt_sig = nil
edit_diff.open_from_tui(mock_ed_sess, parsed_ed_prompt, parsed_ed_info, {
  on_submit = function(action, steps)
    table.insert(dispatched_actions, { action = action, steps = steps })
  end,
})
assert_true(sh.accept_diff_always(), "accept_diff_always succeeded")
assert_eq(dispatched_actions[2].action.idx, 2, "accept_diff_always dispatched always_idx (2)")

-- Deny (option 3)
mock_ed_sess.state = "awaiting_input"
mock_ed_sess._last_prompt_sig = nil
edit_diff.open_from_tui(mock_ed_sess, parsed_ed_prompt, parsed_ed_info, {
  on_submit = function(action, steps)
    table.insert(dispatched_actions, { action = action, steps = steps })
  end,
})
assert_true(sh.deny_diff(), "global sh.deny_diff() denied open edit diff")
assert_true(not edit_diff.is_open(), "deny_diff closed edit diff cleanly")
assert_eq(dispatched_actions[3].action.idx, 3, "deny_diff dispatched deny_idx (3)")

-- 5. Auto-open native edit diff directly from rendered PTY screen (_check_rendered_screen)
vim.api.nvim_buf_set_lines(mock_ed_sess.bufnr, 0, -1, false, vim.split(numbered_edit_screen, "\n", { plain = true }))
mock_ed_sess.state = "thinking"
mock_ed_sess._last_prompt_sig = nil
nvim_term._check_rendered_screen(mock_ed_sess)
assert_eq(mock_ed_sess.state, "awaiting_input", "PTY detected awaiting_input on edit prompt")
assert_true(edit_diff.is_open(), "PTY auto-opened native side-by-side edit diff for file edit approval")
-- Clearing the prompt in PTY auto-closes the native edit diff
vim.api.nvim_buf_set_lines(mock_ed_sess.bufnr, 0, -1, false, { "Edit applied successfully.", "Done." })
nvim_term._check_rendered_screen(mock_ed_sess)
assert_true(not edit_diff.is_open(), "clearing edit prompt in PTY auto-closed edit diff")
pcall(vim.api.nvim_buf_delete, mock_ed_sess.bufnr, { force = true })

-- 6. MCP open_diff / poll_diff / user-edited accept / deny via harness_neovim.api
local mcp_open = sh.cli.api.open_diff(calc_file, "local M = {}\nreturn 42", { tab_name = "calc.lua" })
assert_true(mcp_open.success == true and mcp_open.diff_id ~= nil, "MCP open_diff opened interactive diff")
assert_true(edit_diff.is_open(), "MCP diff is visible")
local mcp_act = edit_diff.get_active()
assert_eq(vim.bo[mcp_act.right_buf].modifiable, true, "MCP diff right pane is editable")
local pending_poll = sh.cli.api.poll_diff(mcp_open.diff_id)
assert_eq(pending_poll.resolved, false, "poll_diff reports unresolved while waiting")
vim.api.nvim_buf_set_lines(mcp_act.right_buf, 0, -1, false, { "local M = {}", "return 99" })
vim.cmd("SuperHarness diff-accept")
local accepted_poll = sh.cli.api.poll_diff(mcp_open.diff_id)
assert_eq(accepted_poll.resolved, true, "poll_diff resolved after :SuperHarness diff-accept")
assert_eq(accepted_poll.accepted, true, "poll_diff accepted = true")
assert_eq(accepted_poll.contents, "local M = {}\nreturn 99", "MCP accept returned user-edited contents")

local mcp_open2 = sh.cli.api.open_diff(calc_file, "bad edit")
vim.cmd("SuperHarness diff-deny")
local denied_poll = sh.cli.api.poll_diff(mcp_open2.diff_id)
assert_eq(denied_poll.resolved, true, "poll_diff resolved after :SuperHarness diff-deny")
assert_eq(denied_poll.accepted, false, "poll_diff accepted = false on deny")
assert_eq(denied_poll.decision, "deny", "poll_diff decision = deny")

-- 7. Compact approval popup fallback works with global sh.accept_diff()
local ap_quick_called = nil
approval.open(nil, {
  text = numbered_edit_screen,
  on_submit = function(action)
    ap_quick_called = action
  end,
})
assert_true(approval.is_open() and approval._edit_info ~= nil, "compact approval popup detected edit_info for [d] Diff")
assert_true(sh.accept_diff(), "global sh.accept_diff() approved open compact approval popup")
assert_true(ap_quick_called ~= nil and ap_quick_called.idx == 1, "approval popup quick-accept picked accept_idx = 1")

vim.fn.delete(ed_dir, "rf")

-- Toggleable repo-local Markdown debug log (.log/super-harness.md)
local log_mod = require("super_harness.utils.log")
local log_repo = vim.fn.tempname() .. "_mdlog_repo"
vim.fn.mkdir(log_repo .. "/.git/info", "p")
log_mod.configure_file_log({ enabled = false, root = log_repo, dir = ".log", filename = "super-harness.md", git_exclude = true })
assert_eq(log_mod.file_log.enabled, false, "markdown file logging starts disabled by default")
log_mod.trace("test", "should not write when disabled")
assert_eq(vim.fn.filereadable(log_repo .. "/.log/super-harness.md"), 0, "no log file created while disabled")

vim.cmd("SuperHarness log on")
assert_eq(log_mod.file_log.enabled, true, ":SuperHarness log on enables markdown file logging")
log_mod.trace("ref_file", "Captured `[demo.lua]`", { bufnr = 7, enabled = true })
local md_path = sh.log_path()
assert_eq(md_path, log_repo .. "/.log/super-harness.md", "log_path resolves to <repo>/.log/super-harness.md")
assert_eq(vim.fn.filereadable(md_path), 1, "markdown log file created on disk")
local md_content = table.concat(vim.fn.readfile(md_path), "\n")
assert_true(md_content:find("# SuperHarness Debug Log", 1, true) ~= nil, "markdown log includes H1 header")
assert_true(md_content:find("**[TRACE]** `ref_file` — Captured `[demo.lua]`", 1, true) ~= nil, "markdown log records formatted trace bullet")
assert_true(md_content:find("```lua", 1, true) ~= nil, "markdown log formats structured table details in fenced lua block")

local exclude_file = log_repo .. "/.git/info/exclude"
assert_eq(vim.fn.filereadable(exclude_file), 1, "auto-created .git/info/exclude for .log/")
local exclude_content = table.concat(vim.fn.readfile(exclude_file), "\n")
assert_true(exclude_content:find(".log/", 1, true) ~= nil, ".git/info/exclude contains .log/")

vim.cmd("SuperHarness log clear")
local cleared_md = table.concat(vim.fn.readfile(md_path), "\n")
assert_true(cleared_md:find("# SuperHarness Debug Log", 1, true) ~= nil, "clear preserves markdown header")
assert_true(cleared_md:find("Captured `[demo.lua]`", 1, true) == nil, "clear removes previous entries")

vim.cmd("SuperHarness log off")
assert_eq(log_mod.file_log.enabled, false, ":SuperHarness log off disables markdown file logging")
log_mod.configure_file_log({ root = "" })
vim.fn.delete(log_repo, "rf")

-- Hot-reload test
local reloaded = sh.reload()
assert_true(reloaded._initialized == true, ":SuperHarnessReload re-initialized cleanly")

vim.fn.delete(tmp)
vim.fn.delete(hist_file)
print("🎉 ALL BACKENDS & UI TESTS PASSED!")
