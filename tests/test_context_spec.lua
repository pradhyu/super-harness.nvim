local sh = require("super_harness")
local context = require("super_harness.context")
local adapters = require("super_harness.adapters")
local input = require("super_harness.ui.input")
local backends = require("super_harness.backends")

local function assert_true(c, m) if not c then error("FAIL: " .. (m or "")) end end
local function assert_eq(a, b, m) if a ~= b then error(string.format("FAIL: expected %s got %s (%s)", tostring(b), tostring(a), m or "")) end end

local hist_file = vim.fn.tempname() .. "_hist.json"
sh.setup({ project_config = false, sync = { fs_watch = false }, prompts = { history_file = hist_file } })

local tmp = vim.fn.tempname() .. ".lua"
vim.fn.writefile({ "local function sum(a, b)", "  return a + b", "end", "", "return sum" }, tmp)
vim.cmd("edit " .. vim.fn.fnameescape(tmp))
local buf = vim.api.nvim_get_current_buf()
vim.bo[buf].filetype = "lua"

local f = context.collect_file(buf, { ref_only = true })
assert_true(f ~= nil and f.ref_only == true, "collect_file ref_only")
local sel = context.collect_selection(buf, 1, 3)
assert_true(sel ~= nil and sel.content:find("a + b", 1, true) ~= nil, "collect_selection")
local sc = context.collect_scope(buf, 2)
assert_true(sc ~= nil and sc.kind == "scope", "collect_scope")

-- Compact selection reference (default ref_only_for_selection=true) vs full code block
local claude = adapters.get("claude")
sh.config.options.context.include_filepath = true
sh.config.options.context.ref_only_for_selection = true
local sel_compact = adapters.format_payload(claude, "", { sel })
assert_eq(sel_compact, string.format("[Copied 3 lines from @%s:L1-L3]", sel.rel_path), "default selection payload is compact summary ref")
assert_true(sel_compact:find("a + b", 1, true) == nil, "compact selection does not dump full code into prompt")

local sel_one = context.collect_selection(buf, 2, 2)
local sel_one_compact = adapters.format_payload(claude, "", { sel_one })
assert_eq(sel_one_compact, string.format("[Copied 1 line from @%s:L2]", sel_one.rel_path), "single-line selection uses singular 'line'")

local exp_compact = input.expand_tokens("@sel", { adapter = claude, bufnr = buf, start_line = 1, end_line = 3 })
assert_eq(exp_compact, string.format("[Copied 3 lines from @%s:L1-L3]", sel.rel_path), "composer @sel expands to compact ref by default")

-- ref_only_for_selection = false includes full fenced code block
sh.config.options.context.ref_only_for_selection = false
local sel_with_path = adapters.format_payload(claude, "", { sel })
assert_true(sel_with_path:find("@" .. sel.rel_path .. ":L1-L3\n```lua\n", 1, true) ~= nil, "selection payload includes claude file ref when ref_only_for_selection=false")
assert_true(sel_with_path:find("a + b", 1, true) ~= nil, "selection payload includes code content when ref_only_for_selection=false")

local exp_with_path = input.expand_tokens("@sel", { adapter = claude, bufnr = buf, start_line = 1, end_line = 3 })
assert_true(exp_with_path:find("@" .. sel.rel_path .. ":L1-L3", 1, true) ~= nil, "composer @sel includes file ref when include_filepath=true")

sh.config.options.context.include_filepath = false
local sel_no_path = adapters.format_payload(claude, "", { sel })
assert_true(sel_no_path:find(sel.rel_path, 1, true) == nil, "selection payload omits file ref when include_filepath=false")
assert_true(sel_no_path:find("```lua\n", 1, true) == 1, "selection payload starts with fenced code block when include_filepath=false")
assert_true(sel_no_path:find("a + b", 1, true) ~= nil, "selection payload still includes code content when include_filepath=false")

local f_no_path = context.collect_file(buf)
assert_true(f_no_path ~= nil and f_no_path.ref_only == false, "collect_file falls back to content when include_filepath=false")
assert_true(f_no_path.text:find(f_no_path.rel_path, 1, true) == nil, "collect_file omits file header when include_filepath=false")

local exp_no_path = input.expand_tokens("@sel", { adapter = claude, bufnr = buf, start_line = 1, end_line = 3 })
assert_true(exp_no_path:find(sel.rel_path, 1, true) == nil, "composer @sel omits file ref when include_filepath=false")
assert_true(exp_no_path:find("a + b", 1, true) ~= nil, "composer @sel still includes selected code when include_filepath=false")
sh.config.options.context.include_filepath = true
sh.config.options.context.ref_only_for_selection = true

-- send_context("selection") pastes without auto-submitting by default
local orig_send = backends.send
local captured_send = nil
backends.send = function(text, opts)
  captured_send = { text = text, opts = opts }
  return true, nil
end
local ok_ctx = sh.send_context("selection", { bufnr = buf, start_line = 1, end_line = 3, focus = false })
assert_true(ok_ctx, "send_context selection succeeded")
assert_eq(captured_send.opts.submit, false, "send_context selection does not auto-submit by default")
assert_eq(#captured_send.opts.context_items, 1, "send_context selection passes selection item")

-- send_context with prompt auto-submits per session.auto_submit
sh.send_context("selection", { bufnr = buf, start_line = 1, end_line = 3, prompt = "Explain this", focus = false })
assert_eq(captured_send.opts.submit, true, "send_context with prompt auto-submits")
backends.send = orig_send

local ns = vim.api.nvim_create_namespace("sh_test_diag")
vim.diagnostic.set(ns, buf, { { lnum = 1, col = 0, severity = vim.diagnostic.severity.ERROR, message = "bad var" } })
local diag = context.collect_diagnostics(buf)
assert_true(diag ~= nil and diag.text:find("bad var", 1, true) ~= nil, "collect_diagnostics")
vim.diagnostic.reset(ns, buf)

-- Context Tray
context.tray_clear()
context.tray_add(f)
context.tray_add(f)
assert_eq(#context.tray_list(), 1, "tray deduplicates")
context.tray_add(sel)
assert_eq(#context.tray_list(), 2, "tray has 2 items")
assert_true(context.tray_tokens() > 0, "tray tokens > 0")
local fmt = context.tray_format(adapters.get("claude"), "Review")
assert_true(fmt:find("Review", 1, true) ~= nil, "tray_format includes prompt")
context.tray_clear()

-- Prompt templates & frecency history
local rendered = context.render_template("Explain {file}", { bufnr = buf })
assert_true(rendered:find("Explain @", 1, true) ~= nil, "template rendered")
context.record_history("First prompt", "claude")
context.record_history("Hot prompt", "antigravity")
context.record_history("Hot prompt", "antigravity")
context.record_history("Most recent prompt\nline 2", "antigravity")
context.history = {}
context._history_loaded = false
local h = context.get_history()
assert_eq(h[1].prompt, "Hot prompt", "frecency ranks top prompt #1")
local h_recent = context.get_history({ sort = "recent" })
assert_eq(h_recent[1].prompt, "Most recent prompt\nline 2", "recent sort ranks most recently recorded prompt #1")
assert_eq(h_recent[2].prompt, "Hot prompt", "recent sort ranks second most recent prompt #2")

vim.fn.delete(tmp)
vim.fn.delete(hist_file)
print("🎉 ALL CONTEXT TESTS PASSED!")
