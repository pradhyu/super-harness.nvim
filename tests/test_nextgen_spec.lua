local sh = require("super_harness")
local state = require("super_harness.state")
local adapters = require("super_harness.adapters")
local backends = require("super_harness.backends")
local sync = require("super_harness.sync")
local watcher = require("super_harness.sync.watcher")
local git = require("super_harness.context.git")
local review = require("super_harness.review")
local checkpoint = require("super_harness.review.checkpoint")
local inline = require("super_harness.review.inline")
local input = require("super_harness.ui.input")
local statusline = require("super_harness.ui.statusline")

local function assert_true(c, m)
  if not c then
    error("FAIL: " .. (m or ""))
  end
end

local function assert_eq(a, b, m)
  if a ~= b then
    error(string.format("FAIL: expected %s got %s (%s)", tostring(b), tostring(a), m or ""))
  end
end

sh.setup({ project_config = false })

-- =============================================================================
-- 1. Git Shadow-Tree Checkpoints & Time-Travel Rewind
-- =============================================================================
local repo = vim.fn.tempname()
vim.fn.mkdir(repo .. "/sub/deep", "p")
vim.fn.mkdir(repo .. "/node_modules/pkg", "p")
vim.fn.system({ "git", "-C", repo, "init" })
vim.fn.system({ "git", "-C", repo, "config", "user.email", "test@example.com" })
vim.fn.system({ "git", "-C", repo, "config", "user.name", "Test" })

vim.fn.writefile({ "keep_a", "keep_b" }, repo .. "/staged.lua")
vim.fn.writefile({ "orig_1", "orig_2", "orig_3" }, repo .. "/dirty.lua")
vim.fn.writefile({ "to_delete_line" }, repo .. "/victim.lua")
vim.fn.writefile({
  "line 1",
  "line 2",
  "line 3",
  "line 4",
  "line 5",
  "line 6",
  "line 7",
  "line 8",
  "line 9",
  "line 10",
  "line 11",
  "line 12",
}, repo .. "/sub/deep/hunks.lua")
vim.fn.writefile({ "ignored" }, repo .. "/node_modules/pkg/index.js")
vim.fn.system({ "git", "-C", repo, "add", "staged.lua", "dirty.lua", "victim.lua", "sub/deep/hunks.lua" })
vim.fn.system({ "git", "-C", repo, "commit", "-m", "init" })

-- Create a real staged edit AND an uncommitted working-tree edit BEFORE Turn #1
vim.fn.writefile({ "staged_user_edit", "keep_b" }, repo .. "/staged.lua")
vim.fn.system({ "git", "-C", repo, "add", "staged.lua" })
vim.fn.writefile({ "user_uncommitted_1", "orig_2", "orig_3" }, repo .. "/dirty.lua")

review.clear_prompt_turns()
local turn1 = review.begin_prompt_turn({ id = "claude#1", cwd = repo, adapter = adapters.get("claude") }, "Edit dirty.lua, delete victim.lua, create brand_new.lua")
assert_true(turn1.checkpoint ~= nil and turn1.checkpoint.kind == "git_tree", "captured git shadow-tree checkpoint")
assert_true(type(turn1.checkpoint.tree) == "string" and #turn1.checkpoint.tree >= 40, "shadow-tree SHA is valid")

-- Verify real .git/index was NOT mutated by shadow-tree capture
local staged_diff = vim.fn.system({ "git", "-C", repo, "diff", "--cached", "--name-only" })
assert_eq(vim.trim(staged_diff), "staged.lua", "real .git/index remains completely untouched")

-- Simulate agent edits during Turn #1
vim.fn.writefile({ "user_uncommitted_1", "agent_edit_2", "orig_3" }, repo .. "/dirty.lua")
os.remove(repo .. "/victim.lua")
vim.fn.writefile({ "brand new file created by agent" }, repo .. "/brand_new.lua")

-- Single-file revert to pre-turn checkpoint preserves user's pre-existing uncommitted edit
local ok_rev_dirty = review.revert_file(repo .. "/dirty.lua", repo, turn1.id)
assert_true(ok_rev_dirty, "revert_file succeeded via shadow-tree checkpoint")
local dirty_lines = vim.fn.readfile(repo .. "/dirty.lua")
assert_eq(dirty_lines[1], "user_uncommitted_1", "revert_file preserved user's pre-turn uncommitted line 1")
assert_eq(dirty_lines[2], "orig_2", "revert_file undid agent's line 2 edit")

-- Re-apply agent edit to dirty.lua, then rewind ENTIRE Turn #1
vim.fn.writefile({ "user_uncommitted_1", "agent_edit_again", "orig_3" }, repo .. "/dirty.lua")
local ok_rewind, report = review.rewind_turn(turn1.id)
assert_true(ok_rewind, "rewind_turn succeeded")
assert_eq(vim.fn.filereadable(repo .. "/brand_new.lua"), 0, "rewind deleted newly created untracked file")
assert_eq(vim.fn.filereadable(repo .. "/victim.lua"), 1, "rewind restored deleted file")
assert_eq(vim.fn.readfile(repo .. "/victim.lua")[1], "to_delete_line", "restored file content matches checkpoint")
assert_eq(vim.fn.readfile(repo .. "/dirty.lua")[1], "user_uncommitted_1", "rewind preserved pre-turn uncommitted work")
assert_eq(vim.fn.readfile(repo .. "/dirty.lua")[2], "orig_2", "rewind undid agent edits")
assert_true(#report.restored >= 2 and #report.deleted == 1, "rewind report tracks restored and deleted counts")

-- =============================================================================
-- 2. Recursive File Watcher & Cached/Async Git
-- =============================================================================
watcher.stop_all()
assert_true(watcher.watch_recursive(repo, function() end), "recursive watcher started")
local watched = watcher.list()
local watched_set = {}
for _, d in ipairs(watched) do
  watched_set[d] = true
end
assert_true(watched_set[repo] == true, "root directory watched")
assert_true(watched_set[repo .. "/sub"] == true, "nested sub/ directory watched")
assert_true(watched_set[repo .. "/sub/deep"] == true, "deep nested sub/deep/ directory watched")
assert_true(watched_set[repo .. "/node_modules"] == nil, "ignored node_modules/ skipped")
watcher.stop_all()

git.invalidate_cache()
assert_eq(git.git_root(repo .. "/sub/deep"), repo, "git_root resolved from nested subdir")
assert_true(git._root_cache[repo .. "/sub/deep"] ~= nil, "git_root result cached")

local async_branch = nil
git.git_branch_async(repo, function(b)
  async_branch = b
end)
vim.wait(2000, function()
  return async_branch ~= nil
end, 20)
assert_true(type(async_branch) == "string" and async_branch ~= "", "git_branch_async returned branch name")

-- =============================================================================
-- 3. Prompt Composer: @ / Autocomplete, Draft Auto-Save & Prompt Queueing
-- =============================================================================
local tok_comps = input.get_completions("@di", { cwd = repo })
local found_diag, found_diff = false, false
for _, c in ipairs(tok_comps) do
  if c.abbr == "@diag" then found_diag = true end
  if c.abbr == "@diff" then found_diff = true end
end
assert_true(found_diag and found_diff, "@di completes built-in @diag and @diff tokens")

local file_comps = input.get_completions("@hunk", { cwd = repo })
local found_hunks_file = false
for _, c in ipairs(file_comps) do
  if c.abbr == "@sub/deep/hunks.lua" then found_hunks_file = true end
end
assert_true(found_hunks_file, "@hunk fuzzy-completes nested project file @sub/deep/hunks.lua")

local slash_comps = input.get_completions("/pl", { adapter = adapters.get("claude") })
assert_true(#slash_comps >= 1 and slash_comps[1].abbr == "/plan", "/pl completes adapter slash command /plan")

-- Draft auto-save & restore
input.clear_draft()
input.open()
vim.api.nvim_buf_set_lines(input._buf, 0, -1, false, { "Half-written important prompt" })
input.close({ keep_draft = true })
assert_eq(input.get_draft(), "Half-written important prompt", "composer preserves unsent draft on close")
input.open()
local restored_lines = vim.api.nvim_buf_get_lines(input._buf, 0, -1, false)
assert_eq(restored_lines[1], "Half-written important prompt", "reopening composer restores saved draft")
input.clear()
assert_eq(input.get_draft(), nil, "clear() clears saved draft")
input.close({ keep_draft = false })

-- Prompt Queueing + Statusline Queue & Background Attention Indicators
state.reset()
local dispatched_payloads = {}
local mock_sess1 = {
  id = "claude#q1",
  name = "q1",
  adapter = adapters.get("claude"),
  backend = "nvim_term",
  bufnr = nil,
  winid = nil,
  job_id = nil,
  cwd = repo,
  layout = "drawer",
  state = "thinking",
  started_at = os.time(),
  last_activity = os.time(),
  last_prompt = "",
  prompt_queue = {},
}
local mock_sess2 = {
  id = "antigravity#bg",
  name = "bg",
  adapter = adapters.get("antigravity"),
  backend = "nvim_term",
  cwd = repo,
  layout = "background",
  state = "awaiting_input",
  started_at = os.time(),
  last_activity = os.time(),
  last_prompt = "",
  prompt_queue = {},
}
state.add(mock_sess1)
state.add(mock_sess2)
state.set_active("claude#q1")

local ok_enq, qpos = backends.enqueue("Follow-up step 1", { id = "claude#q1" })
assert_true(ok_enq and qpos == 1, "enqueued prompt #1 onto busy session")
assert_eq(#backends.list_queue("claude#q1"), 1, "queue length is 1")

local sl = statusline.get()
assert_true(sl:find("claude#q1", 1, true) ~= nil, "statusline shows active session")
local sl_info = statusline.info()
assert_eq(sl_info.queued_count, 1, "statusline info tracks queued prompt count")
assert_eq(sl_info.bg_attention_count, 1, "statusline info tracks background session awaiting_input")

-- Override nvim_term.send briefly to verify flush_queue dispatches cleanly when idle
local nvim_term = require("super_harness.backends.nvim_term")
local orig_term_send = nvim_term.send
nvim_term.send = function(s, txt)
  table.insert(dispatched_payloads, { id = s.id, text = txt })
  return true, nil
end
assert_eq(backends.flush_queue("claude#q1"), false, "flush_queue does not dispatch while session is still thinking")
mock_sess1.state = "idle"
assert_eq(backends.flush_queue("claude#q1"), true, "flush_queue dispatches queued prompt once idle")
assert_eq(#dispatched_payloads, 1, "dispatched 1 queued prompt")
assert_eq(dispatched_payloads[1].text, "Follow-up step 1", "dispatched exact queued prompt text")
assert_eq(#backends.list_queue("claude#q1"), 0, "queue is now empty")
nvim_term.send = orig_term_send
state.reset()

-- =============================================================================
-- 4. Hunk-Level Review + In-Buffer Inline Extmarks (Hunks & Review Comments)
-- =============================================================================
review.clear_prompt_turns()
review.clear_comments()
local hunks_file = repo .. "/sub/deep/hunks.lua"
vim.cmd("edit " .. vim.fn.fnameescape(hunks_file))
local hbuf = vim.api.nvim_get_current_buf()

local turn2 = review.begin_prompt_turn({ id = "claude#2", cwd = repo, adapter = adapters.get("claude") }, "Modify two separate hunks")
-- Agent modifies lines 1-2 AND line 11 (two distinct hunks)
local edited_hunks = vim.api.nvim_buf_get_lines(hbuf, 0, -1, false)
edited_hunks[1] = "line 1 AGENT_HUNK_1"
edited_hunks[11] = "line 11 AGENT_HUNK_2"
vim.api.nvim_buf_set_lines(hbuf, 0, -1, false, edited_hunks)
vim.cmd("silent! write")

local hunks = inline.get_hunks(hbuf)
assert_eq(#hunks, 2, "detected 2 distinct agent hunks in buffer")

inline.refresh_hunks(hbuf)
local hunk_marks = vim.api.nvim_buf_get_extmarks(hbuf, inline._ns_hunks, 0, -1, {})
assert_true(#hunk_marks >= 2, "rendered inline gutter/badge extmarks for agent hunks")

-- Preview hunk opens and closes cleanly
local pwin = inline.preview_hunk(hbuf, 1)
assert_true(pwin ~= nil and vim.api.nvim_win_is_valid(pwin), "preview_hunk opened floating diff")
inline.close_preview()
assert_true(inline._preview_win == nil, "preview_hunk closed cleanly")

-- Revert ONLY hunk #1 (line 1) and verify hunk #2 (line 11) remains intact!
assert_true(inline.revert_hunk(hbuf, 1), "revert_hunk reverted hunk #1")
local after_rev = vim.api.nvim_buf_get_lines(hbuf, 0, -1, false)
assert_eq(after_rev[1], "line 1", "hunk #1 reverted back to baseline")
assert_eq(after_rev[11], "line 11 AGENT_HUNK_2", "hunk #2 preserved untouched")
assert_eq(#inline.get_hunks(hbuf), 1, "1 pending hunk remains after reverting hunk #1")

-- Accept hunk #2 (line 11) and verify 0 pending hunks remain
assert_true(inline.accept_hunk(hbuf, 11), "accept_hunk accepted hunk #2")
assert_eq(#inline.get_hunks(hbuf), 0, "0 pending hunks remain after accepting hunk #2")

-- Inline review comment extmarks
review.add_comment(hbuf, 3, 4, "Extract helper function here")
local cmarks = vim.api.nvim_buf_get_extmarks(hbuf, inline._ns_comments, 0, -1, { details = true })
assert_true(#cmarks >= 2, "inline comment sign + virtual line extmarks rendered")
review.clear_comments()
local cmarks_after = vim.api.nvim_buf_get_extmarks(hbuf, inline._ns_comments, 0, -1, {})
assert_eq(#cmarks_after, 0, "clearing review comments removes inline extmarks")

-- =============================================================================
-- 5. Semantic LSP RPC Endpoints & Bundled bin/nvim-mcp Server
-- =============================================================================
local hn = require("harness_neovim")
assert_true(type(hn.api.lsp_definition) == "function", "harness_neovim.api.lsp_definition exposed")
assert_true(type(hn.api.lsp_references) == "function", "harness_neovim.api.lsp_references exposed")
assert_true(type(hn.api.lsp_hover) == "function", "harness_neovim.api.lsp_hover exposed")
assert_true(type(hn.api.lsp_symbols) == "function", "harness_neovim.api.lsp_symbols exposed")

-- Verify graceful empty results when no LSP client is attached in headless test
local def_res = hn.api.lsp_definition({ bufnr = hbuf, line = 1, col = 1 })
assert_eq(def_res.count, 0, "lsp_definition gracefully returns 0 locations without LSP")
local sym_res = hn.api.lsp_symbols({ bufnr = hbuf })
assert_eq(sym_res.count, 0, "lsp_symbols gracefully returns 0 symbols without LSP")

-- Verify bin/nvim-mcp executable & MCP protocol handshake + tools/list
local bin_dir = sync.get_bin_dir()
local mcp_bin = bin_dir .. "/nvim-mcp"
assert_true(vim.fn.executable(mcp_bin) == 1, "bundled bin/nvim-mcp is executable")

local req_stream = table.concat({
  vim.json.encode({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} }),
  vim.json.encode({ jsonrpc = "2.0", id = 2, method = "tools/list", params = {} }),
}, "\n") .. "\n"

local mcp_out = vim.fn.system({ mcp_bin }, req_stream)
assert_eq(vim.v.shell_error, 0, "bin/nvim-mcp exited cleanly on EOF")
local resp_lines = vim.split(vim.trim(mcp_out), "\n", { plain = true })
assert_eq(#resp_lines, 2, "bin/nvim-mcp returned 2 JSON-RPC responses")

local r1 = vim.json.decode(resp_lines[1])
assert_eq(r1.id, 1, "initialize response id matches")
assert_eq(r1.result.serverInfo.name, "super-harness-neovim", "MCP serverInfo.name matches")

local r2 = vim.json.decode(resp_lines[2])
assert_eq(r2.id, 2, "tools/list response id matches")
assert_true(type(r2.result.tools) == "table" and #r2.result.tools >= 10, "MCP server exposes >= 10 Neovim/LSP tools")

-- Cleanup
inline.clear_all()
review.clear_prompt_turns()
vim.fn.delete(repo, "rf")

print("🎉 ALL NEXT-GEN FEATURE TESTS PASSED!")
