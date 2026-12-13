-- Performance & UI responsiveness regression suite for super-harness.nvim
local sh = require("super_harness")
local git = require("super_harness.context.git")
local log = require("super_harness.utils.log")
local review = require("super_harness.review")
local checkpoint = require("super_harness.review.checkpoint")
local inline = require("super_harness.review.inline")
local changes_sidebar = require("super_harness.ui.changes_sidebar")
local input = require("super_harness.ui.input")
local transcript = require("super_harness.ui.transcript")
local watcher = require("super_harness.sync.watcher")
local sync = require("super_harness.sync")
local adapters = require("super_harness.adapters")
local config = require("super_harness.config")

local uv = vim.uv or vim.loop

local function assert_true(cond, msg)
  if not cond then
    error("ASSERT FAILED: " .. tostring(msg), 2)
  end
end

local function assert_eq(a, b, msg)
  if a ~= b then
    error(string.format("ASSERT EQ FAILED (%s): got=%s expected=%s", tostring(msg), vim.inspect(a), vim.inspect(b)), 2)
  end
end

-- Create an isolated temp git repository with nested subdirs
local tmp_repo = vim.fn.tempname()
vim.fn.mkdir(tmp_repo .. "/a/b/c", "p")
log.system({ "git", "-C", tmp_repo, "init", "-q" })
log.system({ "git", "-C", tmp_repo, "config", "user.email", "perf@test.local" })
log.system({ "git", "-C", tmp_repo, "config", "user.name", "Perf Test" })
local f1 = tmp_repo .. "/a/b/c/file.lua"
vim.fn.writefile({ "local x = 1", "local y = 2", "return x + y" }, f1)
log.system({ "git", "-C", tmp_repo, "add", "-A" })
log.system({ "git", "-C", tmp_repo, "commit", "-q", "-m", "init" })

local real_repo = uv.fs_realpath(tmp_repo) or tmp_repo

-- 1. Zero-subprocess git.git_root & git.git_branch across nested subdirectories
git.invalidate_cache()
local orig_system = log.system
local sync_calls = 0
local sync_cmds = {}
log.system = function(cmd, opts)
  sync_calls = sync_calls + 1
  table.insert(sync_cmds, table.concat(cmd, " "))
  return orig_system(cmd, opts)
end

local t0 = uv.hrtime()
local r1 = git.git_root(tmp_repo .. "/a/b/c/file.lua")
local r2 = git.git_root(tmp_repo .. "/a/b")
local r3 = git.git_root(tmp_repo .. "/a")
local b1 = git.git_branch(tmp_repo .. "/a/b/c")
local dt_git_ms = (uv.hrtime() - t0) / 1e6

assert_eq(r1, real_repo, "git_root from nested file resolves real repo")
assert_eq(r2, real_repo, "git_root from subdir hits ancestor cache")
assert_eq(r3, real_repo, "git_root from parent subdir hits ancestor cache")
assert_true(b1 ~= nil and b1 ~= "", "git_branch reads .git/HEAD directly")
assert_eq(sync_calls, 0, "git_root + git_branch must spawn 0 subprocesses, got: " .. vim.inspect(sync_cmds))
assert_true(dt_git_ms < 20, "pure-libuv git_root + git_branch completes in < 20ms (actual=" .. string.format("%.2fms", dt_git_ms) .. ")")

-- Test git_branch_async also uses zero-subprocess fast path
local async_branch = nil
git.invalidate_cache()
git.git_branch_async(tmp_repo, function(br)
  async_branch = br
end)
assert_eq(async_branch, b1, "git_branch_async resolves immediately via .git/HEAD")
assert_eq(sync_calls, 0, "git_branch_async must spawn 0 sync subprocesses")

-- Restore log.system briefly to test detached HEAD
log.system = orig_system
local head_sha = vim.trim(log.system({ "git", "-C", tmp_repo, "rev-parse", "HEAD" }))
log.system({ "git", "-C", tmp_repo, "checkout", "-q", head_sha })
git.invalidate_cache()
sync_calls = 0
log.system = function(cmd, opts)
  sync_calls = sync_calls + 1
  return orig_system(cmd, opts)
end
assert_eq(git.git_branch(tmp_repo), "HEAD", "detached HEAD returns 'HEAD' via pure-libuv read")
assert_eq(sync_calls, 0, "detached HEAD lookup spawns 0 subprocesses")
log.system = orig_system
log.system({ "git", "-C", tmp_repo, "checkout", "-q", b1 })

-- 2. Checkpoint blob caching & single-call read_blob (no redundant cat-file -e)
git.invalidate_cache()
local cp = checkpoint.capture(tmp_repo)
assert_eq(cp.kind, "git_tree", "checkpoint captured git shadow tree")
sync_calls = 0
sync_cmds = {}
log.system = function(cmd, opts)
  sync_calls = sync_calls + 1
  table.insert(sync_cmds, table.concat(cmd, " "))
  return orig_system(cmd, opts)
end

local lines1, ex1 = checkpoint.get_file_lines(cp, f1)
assert_true(ex1 and #lines1 == 3, "first get_file_lines reads checkpoint blob")
assert_eq(sync_calls, 1, "first read_blob uses 1 git cat-file call (no redundant -e check)")

local lines2, ex2 = checkpoint.get_file_lines(cp, f1)
assert_true(ex2 and lines2[1] == "local x = 1", "second get_file_lines returns cached lines")
assert_eq(sync_calls, 1, "repeated get_file_lines hits immutable blob cache (0 extra git calls)")

-- Missing file negative cache
local m1, mex1 = checkpoint.get_file_lines(cp, tmp_repo .. "/does_not_exist.lua")
local m2, mex2 = checkpoint.get_file_lines(cp, tmp_repo .. "/does_not_exist.lua")
assert_true(not mex1 and m1 == nil and not mex2 and m2 == nil, "missing file returns nil, false")
assert_eq(sync_calls, 2, "missing file is negatively cached (only 1 git call for 2 lookups)")

-- 3. changes_sidebar.sync_update short-circuits with 0 git calls when disabled & closed
log.system = orig_system
review.clear_prompt_turns()
review.begin_prompt_turn({ cwd = tmp_repo }, "test perf turn")
config.options.ui.changes_sidebar.enabled = false
changes_sidebar.close()

sync_calls = 0
sync_cmds = {}
log.system = function(cmd, opts)
  sync_calls = sync_calls + 1
  table.insert(sync_cmds, table.concat(cmd, " "))
  return orig_system(cmd, opts)
end
changes_sidebar.sync_update(tmp_repo)
assert_eq(sync_calls, 0, "disabled & closed changes_sidebar.sync_update spawns 0 git calls: " .. vim.inspect(sync_cmds))

-- 4. input.get_completions non_blocking mode never spawns sync git ls-files
input._files_cache = { root = nil, ts = 0, files = {} }
sync_calls = 0
local comp = input.get_completions("@fi", { cwd = tmp_repo, non_blocking = true })
assert_true(type(comp) == "table" and #comp > 0, "non_blocking completion still returns built-in tokens/buffers")
assert_eq(sync_calls, 0, "non_blocking @ completion spawns 0 sync git subprocesses")

-- 5. inline.refresh_hunks caches by (changedtick, state_gen)
log.system = orig_system
local buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(buf, f1)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local x = 42", "local y = 2", "return x + y" })
inline.refresh_hunks(buf)
local marks1 = vim.api.nvim_buf_get_extmarks(buf, inline._ns_hunks, 0, -1, {})
assert_true(#marks1 > 0, "inline hunks rendered for modified buffer")

sync_calls = 0
log.system = function(cmd, opts)
  sync_calls = sync_calls + 1
  return orig_system(cmd, opts)
end
-- Repeating refresh_hunks with unchanged changedtick & state_gen should be an O(1) cache hit
inline.refresh_hunks(buf)
assert_eq(sync_calls, 0, "cached inline.refresh_hunks spawns 0 git calls")
log.system = orig_system

-- 6. transcript.append_answer O(N) chunk accumulation benchmark (1,000 chunks)
local fake_sess = { id = "perf#1", turns = {} }
transcript.record_question(fake_sess, "stream benchmark")
local t_tr = uv.hrtime()
for i = 1, 1000 do
  transcript.append_answer(fake_sess, "streamed line chunk #" .. i)
end
transcript.finish_turn(fake_sess)
local dt_tr_ms = (uv.hrtime() - t_tr) / 1e6
assert_true(fake_sess.turns[1].answer:find("streamed line chunk #1000", 1, true) ~= nil, "materialized transcript contains final chunk")
assert_true(dt_tr_ms < 50, "1,000 transcript chunks finish in < 50ms (actual=" .. string.format("%.2fms", dt_tr_ms) .. ")")

-- 7. watcher integer _handle_count stays accurate across watch/unwatch/stop_all
watcher.stop_all()
assert_eq(watcher._handle_count, 0, "watcher count starts at 0")
watcher.watch_recursive(tmp_repo, function() end)
assert_true(watcher._handle_count >= 4, "watcher tracks nested dirs via _handle_count")
assert_eq(watcher._handle_count, #watcher.list(), "_handle_count matches watcher.list() length")
watcher.unwatch(tmp_repo .. "/a/b/c")
assert_eq(watcher._handle_count, #watcher.list(), "_handle_count decrements cleanly on unwatch")
watcher.stop_all()
assert_eq(watcher._handle_count, 0, "_handle_count resets to 0 on stop_all")

-- 8. adapters.is_installed TTL cache works cleanly
adapters.invalidate_cache()
local a_t0 = uv.hrtime()
for _ = 1, 50 do
  adapters.detect_installed()
end
local dt_ad_ms = (uv.hrtime() - a_t0) / 1e6
assert_true(dt_ad_ms < 100, "50 cached detect_installed() calls complete in < 100ms (actual=" .. string.format("%.2fms", dt_ad_ms) .. ")")

-- Cleanup
inline.clear_all()
review.clear_prompt_turns()
pcall(vim.api.nvim_buf_delete, buf, { force = true })
vim.fn.delete(tmp_repo, "rf")

print(string.format(
  "[PERF] super-harness.nvim: git_root+branch=%.2fms (0 procs) | 1k transcript chunks=%.2fms | 50x detect_installed=%.2fms",
  dt_git_ms,
  dt_tr_ms,
  dt_ad_ms
))
print("🎉 ALL PERFORMANCE & UI RESPONSIVENESS TESTS PASSED!")
