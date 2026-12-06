local sh = require("super_harness")
local sync = require("super_harness.sync")
local watcher = require("super_harness.sync.watcher")
local review = require("super_harness.review")
local quickfix = require("super_harness.review.quickfix")
local adapters = require("super_harness.adapters")
local context = require("super_harness.context")
local input = require("super_harness.ui.input")
local changes_sidebar = require("super_harness.ui.changes_sidebar")

local function assert_true(c, m) if not c then error("FAIL: " .. (m or "")) end end
local function assert_eq(a, b, m) if a ~= b then error(string.format("FAIL: expected %s got %s (%s)", tostring(b), tostring(a), m or "")) end end

sh.setup({ project_config = false })

local tmpdir = vim.fn.tempname()
vim.fn.mkdir(tmpdir, "p")
local tmpfile = tmpdir .. "/app.lua"
vim.fn.writefile({ "local v = 1", "return v" }, tmpfile)
vim.cmd("edit " .. vim.fn.fnameescape(tmpfile))
local buf = vim.api.nvim_get_current_buf()

-- libuv watcher start & stop
assert_true(sync.watch_project(tmpdir), "uv.fs_event watcher started")
assert_true(#watcher.list() >= 1, "watcher registered")
watcher.stop_all()
assert_eq(#watcher.list(), 0, "watcher stopped cleanly")

-- Pre-prompt flush
vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "local v = 2" })
assert_true(vim.bo[buf].modified, "buffer marked modified")
local saved = sync.flush_modified()
assert_eq(saved, 1, "pre-prompt auto-flush saved 1 buffer")
assert_true(not vim.bo[buf].modified, "buffer no longer modified after flush")

-- Review baseline, change detection, quickfix, revert
review.snapshots = {}
review.accepted = {}
review.mark_baseline(tmpdir)
vim.fn.writefile({ "local v = 999", "return v" }, tmpfile)

local changed = review.get_changed_files(tmpdir)
assert_eq(#changed, 1, "1 changed file detected")
assert_eq(quickfix.populate(false, tmpdir), 1, "quickfix populated with 1 file")

review.accept_file(changed[1].rel_path)
assert_true(review.get_changed_files(tmpdir)[1].accepted == true, "file marked accepted")

assert_true(review.revert_file(tmpfile, tmpdir), "revert restored baseline")
assert_eq(vim.fn.readfile(tmpfile)[1], "local v = 2", "line 1 restored to pre-turn flushed state")

-- PR-style inline review comments
review.clear_comments()
review.add_comment(buf, 1, 2, "Rename v to count")
local payload = review.format_comments_payload(adapters.get("claude"))
assert_true(payload:find("Rename v to count", 1, true) ~= nil, "comment formatted")
review.clear_comments()

-- RPC bridge env, bundled nvim-cli PATH injection & harness_neovim integration
assert_true(type(_G.SuperHarnessBridge) == "table", "_G.SuperHarnessBridge exists")
assert_true(sh.cli ~= nil and type(sh.cli.api) == "table", "bundled harness_neovim API exposed on sh.cli")
assert_eq(vim.fn.exists(":NvimCLI"), 2, ":NvimCLI command registered by bundled RPC layer")
local bin_dir = sync.get_bin_dir()
assert_true(bin_dir ~= nil and vim.fn.executable(bin_dir .. "/nvim-cli") == 1, "bundled bin/nvim-cli is executable")
local orig_path = vim.env.PATH
vim.env.PATH = "/usr/bin:/bin"
local env = sync.env_for_session({ id = "antigravity#1", adapter = "antigravity", cwd = tmpdir })
vim.env.PATH = orig_path
assert_eq(env.SUPER_HARNESS_ID, "antigravity#1", "env SUPER_HARNESS_ID set")
assert_eq(env.NVIM_LISTEN_ADDRESS, nil, "NVIM_LISTEN_ADDRESS not injected (avoids nvim -l socket collision)")
assert_true(env.PATH ~= nil and env.PATH:find(bin_dir, 1, true) ~= nil, "bundled bin/ prepended to session PATH")
assert_true(vim.fn.executable(bin_dir .. "/nvim-cli-editor") == 1, "bundled bin/nvim-cli-editor is executable")
if env.NVIM and env.NVIM ~= "" then
  assert_eq(env.EDITOR, bin_dir .. "/nvim-cli-editor", "env EDITOR points to bundled nvim-cli-editor")
  assert_eq(env.VISUAL, bin_dir .. "/nvim-cli-editor", "env VISUAL points to bundled nvim-cli-editor")
  sh.config.options.rpc.set_editor_env = false
  local env_no_ed = sync.env_for_session({ id = "antigravity#2", adapter = "antigravity", cwd = tmpdir })
  sh.config.options.rpc.set_editor_env = true
  assert_eq(env_no_ed.EDITOR, nil, "respects rpc.set_editor_env = false")
end

-- Per-prompt file change tracking & opt-in Changes Sidebar
local git_repo = vim.fn.tempname()
vim.fn.mkdir(git_repo, "p")
vim.fn.system({ "git", "-C", git_repo, "init" })
vim.fn.system({ "git", "-C", git_repo, "config", "user.email", "test@example.com" })
vim.fn.system({ "git", "-C", git_repo, "config", "user.name", "Test" })
vim.fn.writefile({ "old1", "old2" }, git_repo .. "/pre_dirty.lua")
vim.fn.writefile({ "line1", "line2" }, git_repo .. "/target.lua")
vim.fn.system({ "git", "-C", git_repo, "add", "." })
vim.fn.system({ "git", "-C", git_repo, "commit", "-m", "init" })

-- Dirty one file BEFORE the prompt starts
vim.fn.writefile({ "old1_dirty", "old2" }, git_repo .. "/pre_dirty.lua")

review.clear_prompt_turns()
local turn = review.begin_prompt_turn({ id = "claude#1", cwd = git_repo, adapter = adapters.get("claude") }, "Refactor target.lua and add helper.lua")
assert_eq(turn.id, 1, "started prompt turn #1")

-- Agent edits target.lua and creates helper.lua during the prompt (pre_dirty.lua untouched)
vim.fn.writefile({ "line1", "line2_updated", "line3_new" }, git_repo .. "/target.lua")
vim.fn.writefile({ "return true" }, git_repo .. "/helper.lua")

local turn_files = review.refresh_prompt_changes(git_repo)
assert_eq(#turn_files, 2, "tracked exactly 2 files changed during prompt (ignoring untouched pre_dirty.lua)")
local by_path = {}
for _, f in ipairs(turn_files) do
  by_path[f.rel_path] = f
end
assert_true(by_path["target.lua"] ~= nil, "target.lua tracked in prompt turn")
assert_true(by_path["helper.lua"] ~= nil, "helper.lua tracked in prompt turn")
assert_eq(by_path["pre_dirty.lua"], nil, "pre-existing dirty file excluded from prompt turn")

-- Context collector & @changes token
local ctx_changes = context.collect_prompt_changes({ cwd = git_repo })
assert_true(ctx_changes ~= nil and ctx_changes.text:find("target.lua", 1, true) ~= nil, "collect_prompt_changes includes target.lua")
local exp_changes = input.expand_tokens("Review @changes", { adapter = adapters.get("claude"), bufnr = buf })
assert_true(exp_changes:find("target.lua", 1, true) ~= nil, "@changes token expands tracked prompt changes")

-- Opt-in Changes Sidebar stays closed when disabled, auto-opens passively when enabled
sh.config.options.ui.changes_sidebar.enabled = false
changes_sidebar.close()
changes_sidebar.sync_update(git_repo)
assert_true(not changes_sidebar.is_open(), "sidebar stays closed when changes_sidebar.enabled = false")

local win_before = vim.api.nvim_get_current_win()
sh.config.options.ui.changes_sidebar.enabled = true
changes_sidebar.sync_update(git_repo)
assert_true(changes_sidebar.is_open(), "sidebar auto-opened when changes_sidebar.enabled = true")
assert_eq(vim.api.nvim_get_current_win(), win_before, "auto-open sidebar does not steal focus")
local sb_text = table.concat(vim.api.nvim_buf_get_lines(changes_sidebar._buf, 0, -1, false), "\n")
assert_true(sb_text:find("Prompt #1", 1, true) ~= nil, "sidebar renders Prompt #1 header")
assert_true(sb_text:find("target.lua", 1, true) ~= nil, "sidebar renders changed target.lua")
assert_true(sb_text:find("helper.lua", 1, true) ~= nil, "sidebar renders new helper.lua")

-- Clicking / activating files in sidebar shows git diff in a single reusable scratch buffer (never opens files as listed buffers)
local listed_before = 0
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[b].buflisted then listed_before = listed_before + 1 end
end
changes_sidebar.show_git_diff(by_path["target.lua"])
assert_true(changes_sidebar.is_diff_open(), "git diff preview opened for target.lua")
local diff_buf_1 = changes_sidebar._diff_buf
local diff_text_1 = table.concat(vim.api.nvim_buf_get_lines(diff_buf_1, 0, -1, false), "\n")
assert_true(diff_text_1:find("+line2_updated", 1, true) ~= nil, "git diff contains modified line for target.lua")
assert_eq(vim.bo[diff_buf_1].filetype, "diff", "diff preview uses diff filetype")

changes_sidebar.show_git_diff(by_path["helper.lua"])
assert_eq(changes_sidebar._diff_buf, diff_buf_1, "reuses the same scratch diff buffer across clicks")
local diff_text_2 = table.concat(vim.api.nvim_buf_get_lines(diff_buf_1, 0, -1, false), "\n")
assert_true(diff_text_2:find("+return true", 1, true) ~= nil, "git diff shows new untracked helper.lua content")

local listed_after = 0
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[b].buflisted then listed_after = listed_after + 1 end
end
assert_eq(listed_after, listed_before, "showing changed files & git diff did not open any listed file buffers")

changes_sidebar.close_diff()
assert_true(not changes_sidebar.is_diff_open(), "diff preview closed cleanly")

-- Regression test: reloader.check_and_reload() must never recursively spawn conflict diff tabs on BufEnter
local reloader = require("super_harness.sync.reloader")
local tabs_before = #vim.api.nvim_list_tabpages()
vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "local v = 333" })
reloader._last_flush_time = 1
reloader._notified_conflicts = {}
reloader.check_and_reload()
local tabs_after_first = #vim.api.nvim_list_tabpages()
assert_eq(tabs_after_first, tabs_before + 1, "conflict diff opened at most 1 tab (no BufEnter recursion)")
reloader.check_and_reload()
assert_eq(#vim.api.nvim_list_tabpages(), tabs_after_first, "repeated check_and_reload does not spawn duplicate conflict tabs")
pcall(vim.cmd, "tabclose")

assert_eq(sh.toggle_changes_sidebar(false), false, "toggle_changes_sidebar(false) disables sidebar")
assert_true(not changes_sidebar.is_open(), "sidebar closed after disabling")
review.clear_prompt_turns()
vim.fn.delete(git_repo, "rf")

vim.fn.delete(tmpdir, "rf")
print("🎉 ALL SYNC & REVIEW TESTS PASSED!")
