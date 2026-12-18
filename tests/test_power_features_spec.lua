local sh = require("super_harness")
local state = require("super_harness.state")
local adapters = require("super_harness.adapters")
local backends = require("super_harness.backends")
local context = require("super_harness.context")
local worktree = require("super_harness.worktree")
local verify = require("super_harness.verify")
local session_store = require("super_harness.session_store")
local inline_prompt = require("super_harness.ui.inline_prompt")
local transcript = require("super_harness.ui.transcript")
local cheatsheet = require("super_harness.ui.cheatsheet")
local input = require("super_harness.ui.input")
local review = require("super_harness.review")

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
-- 1. Git Worktree-Isolated Arena / Swarm Engine
-- =============================================================================
local repo = vim.fn.tempname()
vim.fn.mkdir(repo, "p")
vim.fn.system({ "git", "-C", repo, "init" })
vim.fn.system({ "git", "-C", repo, "config", "user.email", "test@example.com" })
vim.fn.system({ "git", "-C", repo, "config", "user.name", "Test" })
vim.fn.writefile({ "local x = 1", "return x" }, repo .. "/app.lua")
vim.fn.system({ "git", "-C", repo, "add", "." })
vim.fn.system({ "git", "-C", repo, "commit", "-m", "init" })

-- Dirty app.lua BEFORE creating worktree to verify dirty mirroring
vim.fn.writefile({ "local x = 2", "return x" }, repo .. "/app.lua")

local wt1, err1 = worktree.create("competitor-a", repo)
assert_true(wt1 ~= nil and err1 == nil, "created isolated worktree competitor-a")
assert_true(vim.fn.isdirectory(wt1.path) == 1, "worktree directory exists")
assert_eq(vim.fn.readfile(wt1.path .. "/app.lua")[1], "local x = 2", "worktree mirrors uncommitted working-tree edit")

-- Competitor edits app.lua and adds solution.lua inside isolated worktree (main repo untouched!)
vim.fn.writefile({ "local x = 42", "return x" }, wt1.path .. "/app.lua")
vim.fn.writefile({ "return 'winner'" }, wt1.path .. "/solution.lua")
assert_eq(vim.fn.readfile(repo .. "/app.lua")[1], "local x = 2", "main workspace untouched while competitor edits worktree")
assert_eq(vim.fn.filereadable(repo .. "/solution.lua"), 0, "new worktree file does not leak into main repo")

local wt_files, wt_add, wt_del = worktree.stats("competitor-a")
assert_eq(#wt_files, 2, "worktree stats detects 2 changed files")
assert_true(wt_add >= 2 and wt_del >= 1, "worktree stats computes line deltas")

local diff_text = table.concat(worktree.diff_lines("competitor-a"), "\n")
assert_true(diff_text:find("+local x = 42", 1, true) ~= nil, "worktree unified diff includes competitor edits")

-- Apply winning worktree back to main repo (and verify it's rewindable!)
review.clear_prompt_turns()
local ok_apply, apply_rep = worktree.apply("competitor-a")
assert_true(ok_apply and #apply_rep.applied == 2, "applied Arena winner cleanly into main repo")
assert_eq(vim.fn.readfile(repo .. "/app.lua")[1], "local x = 42", "main repo app.lua updated from Arena winner")
assert_eq(vim.fn.readfile(repo .. "/solution.lua")[1], "return 'winner'", "main repo received Arena winner's new file")

-- Rewind the Arena apply using shadow-tree checkpoint!
local ok_rw = review.rewind_turn()
assert_true(ok_rw, "rewound Arena winner application via shadow-tree checkpoint")
assert_eq(vim.fn.readfile(repo .. "/app.lua")[1], "local x = 2", "rewind restored pre-Arena dirty app.lua")
assert_eq(vim.fn.filereadable(repo .. "/solution.lua"), 0, "rewind removed Arena winner's new file")

-- Arena UI opens & closes cleanly, and cleanup removes worktree
worktree.open_arena_ui()
assert_true(worktree._win ~= nil and vim.api.nvim_win_is_valid(worktree._win), "Arena UI opened")
worktree.close()
assert_eq(worktree.cleanup_all(), 1, "cleanup_all removed 1 worktree")
assert_eq(vim.fn.isdirectory(wt1.path), 0, "worktree directory deleted cleanly")

-- =============================================================================
-- 2. Auto-Verify TDD Fix Loop & @test / @log / @term Context Collectors
-- =============================================================================
local done_res = nil
verify.run("echo 'TEST_OK_LINE'", { cwd = repo }, function(res)
  done_res = res
end)
vim.wait(3000, function() return done_res ~= nil end, 20)
assert_true(done_res ~= nil and done_res.code == 0, "verify.run succeeded asynchronously")
assert_true(done_res.output:find("TEST_OK_LINE", 1, true) ~= nil, "verify.run captured stdout")

local fail_prompt = verify.format_failure_prompt({
  cmd = "pytest",
  code = 1,
  duration_ms = 240,
  output = "AssertionError: expected 42 got 0",
})
assert_true(fail_prompt:find("AssertionError: expected 42 got 0", 1, true) ~= nil, "failure prompt bundles traceback")

local last_test_ctx = context.collect_last_test()
assert_true(last_test_ctx ~= nil and last_test_ctx.text:find("TEST_OK_LINE", 1, true) ~= nil, "@test collector grabs last verify result")

local git_log_ctx = context.collect_git_log({ cwd = repo, count = 5 })
assert_true(git_log_ctx ~= nil and git_log_ctx.text:find("init", 1, true) ~= nil, "@log collector grabs recent git commits")

local exp_test = input.expand_tokens("Inspect @test and @log", { adapter = adapters.get("claude") })
assert_true(exp_test:find("TEST_OK_LINE", 1, true) ~= nil, "@test expands inside Prompt Composer")

-- =============================================================================
-- 3. Inline Cursor-Anchored Ask & Edit Mini-Bar (Cmd+K Style)
-- =============================================================================
vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/app.lua"))
local app_buf = vim.api.nvim_get_current_buf()
local inline_win = inline_prompt.open({ bufnr = app_buf, start_line = 1, end_line = 2, initial_text = "Make x configurable" })
assert_true(inline_win ~= nil and vim.api.nvim_win_is_valid(inline_win), "inline Ask & Edit mini-bar opened")
local target_marks = vim.api.nvim_buf_get_extmarks(app_buf, inline_prompt._ns_target, 0, -1, {})
assert_eq(#target_marks, 2, "highlighted 2 target lines in code buffer while composing")
local built = inline_prompt.build_prompt(adapters.get("claude"), { rel_path = "app.lua", start_line = 1, end_line = 2, bufnr = app_buf }, "Make x configurable")
assert_true(built:find("@app.lua:L1-L2", 1, true) ~= nil and built:find("Make x configurable", 1, true) ~= nil, "build_prompt formats surgical inline edit")
inline_prompt.close()
assert_eq(#vim.api.nvim_buf_get_extmarks(app_buf, inline_prompt._ns_target, 0, -1, {}), 0, "closing mini-bar clears target highlights")

-- =============================================================================
-- 4. Multi-Agent Transcript Parsers (Claude Code + Codex JSONL) & Cheatsheet
-- =============================================================================
local claude_jsonl = vim.fn.tempname() .. ".jsonl"
vim.fn.writefile({
  vim.json.encode({ type = "user", message = { role = "user", content = "Add caching to git_root" }, timestamp = "2026-12-10T10:00:00Z" }),
  vim.json.encode({ type = "assistant", message = { role = "assistant", content = { { type = "text", text = "Added a 15s TTL cache to git_root." } } }, timestamp = "2026-12-10T10:00:05Z" }),
}, claude_jsonl)
local c_turns = transcript.parse_claude_jsonl(claude_jsonl)
assert_eq(#c_turns, 1, "parsed 1 Claude Code JSONL turn")
assert_eq(c_turns[1].question, "Add caching to git_root", "Claude user prompt extracted")
assert_eq(c_turns[1].answer, "Added a 15s TTL cache to git_root.", "Claude assistant text block extracted")
vim.fn.delete(claude_jsonl)

local codex_jsonl = vim.fn.tempname() .. ".jsonl"
vim.fn.writefile({
  vim.json.encode({ payload = { role = "user", content = { { type = "input_text", text = "Refactor watcher" } } } }),
  vim.json.encode({ payload = { role = "assistant", content = { { type = "output_text", text = "Updated watcher to walk subdirs." } } } }),
}, codex_jsonl)
local x_turns = transcript.parse_codex_jsonl(codex_jsonl)
assert_eq(#x_turns, 1, "parsed 1 Codex JSONL turn")
assert_eq(x_turns[1].question, "Refactor watcher", "Codex user prompt extracted")
assert_eq(x_turns[1].answer, "Updated watcher to walk subdirs.", "Codex assistant response extracted")
vim.fn.delete(codex_jsonl)

local cs_win = cheatsheet.open()
assert_true(cs_win ~= nil and vim.api.nvim_win_is_valid(cs_win), "Interactive Help & Command Palette opened")
local cs_text = table.concat(vim.api.nvim_buf_get_lines(cheatsheet._buf, 0, -1, false), "\n")
assert_true(cs_text:find("Inline Ask & Edit", 1, true) ~= nil and cs_text:find("@img", 1, true) ~= nil, "cheatsheet renders keymaps & @-tokens")
local cs_marks = vim.api.nvim_buf_get_extmarks(cheatsheet._buf, cheatsheet._ns, 0, -1, { details = true })
assert_true(#cs_marks >= 30, "cheatsheet applies rich colorful extmark highlights")
local title_hl = vim.api.nvim_get_hl(0, { name = "SuperHarnessHelpTitle", link = false })
local key_hl = vim.api.nvim_get_hl(0, { name = "SuperHarnessHelpKey", link = false })
assert_true(title_hl.fg ~= nil and key_hl.fg ~= nil, "SuperHarnessHelp highlight groups define vivid foreground colors")
cheatsheet.close()

-- =============================================================================
-- 5. Workspace Session Persistence, Quick Cycling & Pure-Lua bin/nvim-cli-editor
-- =============================================================================
state.reset()
state.add({
  id = "planner",
  name = "planner",
  adapter = adapters.get("claude"),
  backend = "nvim_term",
  cwd = repo,
  layout = "drawer",
  state = "idle",
  started_at = os.time(),
  last_activity = os.time(),
  last_prompt = "Plan architecture",
})
state.add({
  id = "coder",
  name = "coder",
  adapter = adapters.get("antigravity"),
  backend = "nvim_term",
  cwd = repo,
  layout = "drawer",
  state = "idle",
  started_at = os.time(),
  last_activity = os.time(),
  last_prompt = "Implement changes",
})
state.set_active("planner")

local cycled = backends.cycle(1)
assert_eq(cycled and cycled.id, "coder", "cycle(+1) switches from planner -> coder")
local cycled_back = backends.cycle(-1)
assert_eq(cycled_back and cycled_back.id, "planner", "cycle(-1) switches from coder -> planner")

assert_true(session_store.save(repo), "saved workspace session manifest")
local loaded = session_store.load(repo)
assert_true(loaded ~= nil and #loaded.sessions == 2, "loaded 2 saved workspace sessions")

-- Verify bin/nvim-cli-editor is pure Lua (nvim -l shebang)
local sync = require("super_harness.sync")
local ed_path = sync.get_bin_dir() .. "/nvim-cli-editor"
local ed_first = vim.fn.readfile(ed_path, "", 1)[1] or ""
assert_true(ed_first:find("nvim -l", 1, true) ~= nil, "bin/nvim-cli-editor uses pure Lua (nvim -l)")

state.reset()
review.clear_prompt_turns()
vim.fn.delete(repo, "rf")

print("🎉 ALL POWER FEATURE TESTS PASSED!")
