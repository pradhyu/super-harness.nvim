local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")
local adapters = require("super_harness.adapters")
local checkpoint = require("super_harness.review.checkpoint")

local M = {}

---@type table<string, string[]> Snapshot of file contents before agent turn (abs_path -> lines)
M.snapshots = {}
---@type table<string, string[]> Per-file baseline overrides after partial hunk accepts (abs_path -> lines)
M.hunk_baselines = {}
---@type table<string, boolean>
M.accepted = {}
---@type table[]
M.comments = {}
M._comment_seq = 0
M._baseline_time = nil
---@type table[] Per-prompt file change tracking history
M.prompt_turns = {}
M._prompt_seq = 0

local function refresh_inline_comments(bufnr)
  local ok, inline = pcall(require, "super_harness.review.inline")
  if ok and inline.refresh_comments then
    pcall(inline.refresh_comments, bufnr)
  end
end

local function refresh_inline_hunks(bufnr)
  local ok, inline = pcall(require, "super_harness.review.inline")
  if ok and inline.refresh_hunks then
    pcall(inline.refresh_hunks, bufnr)
  end
end

local function file_signature(abs_path)
  if not abs_path or abs_path == "" or vim.fn.filereadable(abs_path) ~= 1 then
    return nil, {}
  end
  local ok, lines = pcall(vim.fn.readfile, abs_path)
  if not ok or type(lines) ~= "table" then
    return nil, {}
  end
  local joined = table.concat(lines, "\n")
  local ok_hash, hash = pcall(vim.fn.sha256, joined)
  return (ok_hash and hash) or joined, lines
end

local function compute_line_delta(old_lines, new_lines)
  local old_counts = {}
  for _, l in ipairs(old_lines or {}) do
    old_counts[l] = (old_counts[l] or 0) + 1
  end
  local added = 0
  for _, l in ipairs(new_lines or {}) do
    if old_counts[l] and old_counts[l] > 0 then
      old_counts[l] = old_counts[l] - 1
    else
      added = added + 1
    end
  end
  local deleted = 0
  for _, c in pairs(old_counts) do
    deleted = deleted + c
  end
  return added, deleted
end

--- Snapshot current dirty/untracked files and start tracking changes for a new prompt turn
---@param sess? table
---@param prompt_text? string
---@return table turn
function M.begin_prompt_turn(sess, prompt_text)
  local cwd = (sess and sess.cwd) or vim.fn.getcwd()
  M.mark_baseline(cwd)
  local root = git.git_root(cwd)
  local baseline_files = {}

  if root then
    local cur = M.get_changed_files(root)
    for _, f in ipairs(cur) do
      local hash, lines = file_signature(f.abs_path)
      baseline_files[f.rel_path] = {
        status = f.status,
        added = f.added or 0,
        deleted = f.deleted or 0,
        hash = hash,
        lines = lines,
      }
    end
  else
    for abs, lines in pairs(M.snapshots) do
      local rel = git.rel_path(abs, cwd)
      local hash, cur_lines = file_signature(abs)
      baseline_files[rel] = {
        status = "M",
        added = 0,
        deleted = 0,
        hash = hash,
        lines = cur_lines or lines,
      }
    end
  end

  -- Capture git shadow-tree checkpoint (zero impact on real .git/index)
  local cp = checkpoint.capture(cwd)
  M.hunk_baselines = {}

  -- Collapse older turns so the latest prompt is focused in the sidebar
  for _, prev in ipairs(M.prompt_turns) do
    prev.collapsed = true
  end

  M._prompt_seq = M._prompt_seq + 1
  local turn = {
    id = M._prompt_seq,
    prompt = vim.trim(prompt_text or ""),
    adapter = sess and sess.adapter and sess.adapter.name or "",
    session_id = sess and sess.id or "",
    started_at = os.time(),
    cwd = cwd,
    root = root,
    checkpoint = cp,
    baseline_files = baseline_files,
    files = {},
    collapsed = false,
  }
  table.insert(M.prompt_turns, turn)
  return turn
end

--- Return all tracked prompt turns
---@return table[]
function M.get_prompt_turns()
  return M.prompt_turns
end

--- Return a tracked prompt turn by numeric ID (defaults to active/latest turn)
---@param turn_id? integer
---@return table|nil
function M.get_prompt_turn(turn_id)
  if not turn_id then
    return M.prompt_turns[#M.prompt_turns]
  end
  local target = tonumber(turn_id)
  for _, t in ipairs(M.prompt_turns) do
    if t.id == target then
      return t
    end
  end
  return nil
end

--- Return the most recent active prompt turn
---@return table|nil
function M.get_active_prompt_turn()
  return M.prompt_turns[#M.prompt_turns]
end

--- Clear tracked prompt turn history
function M.clear_prompt_turns()
  M.prompt_turns = {}
  M._prompt_seq = 0
  M.hunk_baselines = {}
end

--- Time-travel rewind: restore the working tree to its exact pre-turn shadow-tree checkpoint
---@param turn_id? integer
---@return boolean ok, table report, table|nil turn
function M.rewind_turn(turn_id)
  local turn = M.get_prompt_turn(turn_id)
  if not turn or not turn.checkpoint then
    return false, { restored = {}, deleted = {}, errors = { "No checkpoint found for turn " .. tostring(turn_id or "latest") } }, turn
  end

  local ok, report = checkpoint.restore_all(turn.checkpoint)
  M.accepted = {}
  M.hunk_baselines = {}
  M.refresh_prompt_changes(turn.root or turn.cwd)
  refresh_inline_hunks()
  return ok, report, turn
end

--- Recompute files changed during the active prompt turn compared to its pre-prompt baseline
---@param cwd? string
---@return table[]
function M.refresh_prompt_changes(cwd)
  local turn = M.get_active_prompt_turn()
  if not turn then
    return {}
  end

  local target_cwd = cwd or turn.root or turn.cwd
  local current_files = M.get_changed_files(target_cwd)
  local tracked = {}

  for _, f in ipairs(current_files) do
    local base = turn.baseline_files[f.rel_path]
    local cur_hash, cur_lines = file_signature(f.abs_path)
    if not base then
      local added, deleted = f.added or 0, f.deleted or 0
      if added == 0 and deleted == 0 and f.status == "??" then
        added = #cur_lines
      end
      table.insert(tracked, {
        status = f.status,
        rel_path = f.rel_path,
        abs_path = f.abs_path,
        added = added,
        deleted = deleted,
        accepted = M.accepted[f.rel_path] == true or M.accepted[f.abs_path] == true,
      })
    elseif cur_hash ~= base.hash then
      local added, deleted = compute_line_delta(base.lines, cur_lines)
      table.insert(tracked, {
        status = f.status,
        rel_path = f.rel_path,
        abs_path = f.abs_path,
        added = added,
        deleted = deleted,
        accepted = M.accepted[f.rel_path] == true or M.accepted[f.abs_path] == true,
        baseline_lines = base.lines,
      })
    end
  end

  turn.files = tracked
  return tracked
end

--- Capture pre-turn snapshots for open file buffers
---@param cwd? string
function M.mark_baseline(cwd)
  M._baseline_time = os.time()
  M.accepted = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and log.is_code_buffer(buf) then
      local path = vim.api.nvim_buf_get_name(buf)
      if path ~= "" and vim.fn.filereadable(path) == 1 and not M.snapshots[path] then
        M.snapshots[path] = vim.fn.readfile(path)
      end
    end
  end
end

--- List all changed files (git status + diff numstat, or snapshot fallback)
---@param cwd? string
---@return table[]
function M.get_changed_files(cwd)
  local root = git.git_root(cwd)
  local files = {}

  if root then
    local status_out, code = log.system({ "git", "-C", root, "status", "--porcelain" })
    if code ~= 0 then
      return {}
    end

    local stats = {}
    local num_out, ncode = log.system({ "git", "-C", root, "diff", "--numstat" })
    if ncode == 0 then
      for line in num_out:gmatch("[^\r\n]+") do
        local added, deleted, fpath = line:match("^(%d+)%s+(%d+)%s+(.+)$")
        if fpath then
          stats[fpath] = { added = tonumber(added) or 0, deleted = tonumber(deleted) or 0 }
        end
      end
    end

    for line in status_out:gmatch("[^\r\n]+") do
      local xy = line:sub(1, 2)
      local rel = vim.trim(line:sub(4))
      local renamed = rel:match("->%s+(.+)$")
      if renamed then
        rel = renamed
      end
      if rel ~= "" then
        local abs = root .. "/" .. rel
        local st = stats[rel] or { added = 0, deleted = 0 }
        table.insert(files, {
          status = vim.trim(xy) ~= "" and vim.trim(xy) or "M",
          rel_path = rel,
          abs_path = abs,
          added = st.added,
          deleted = st.deleted,
          accepted = M.accepted[rel] == true or M.accepted[abs] == true,
        })
      end
    end
    return files
  end

  -- Snapshot fallback for non-git workspaces
  for abs, old_lines in pairs(M.snapshots) do
    if vim.fn.filereadable(abs) == 1 then
      local cur = vim.fn.readfile(abs)
      if table.concat(cur, "\n") ~= table.concat(old_lines, "\n") then
        local rel = git.rel_path(abs)
        table.insert(files, {
          status = "M",
          rel_path = rel,
          abs_path = abs,
          added = math.max(0, #cur - #old_lines),
          deleted = math.max(0, #old_lines - #cur),
          accepted = M.accepted[rel] == true or M.accepted[abs] == true,
        })
      end
    end
  end
  table.sort(files, function(a, b)
    return a.rel_path < b.rel_path
  end)
  return files
end

--- Get baseline lines for a file (hunk-accepted baseline, turn checkpoint, pre-turn baseline, git HEAD, else snapshot)
---@param abs_path string
---@param cwd? string
---@param turn_id? integer
---@return string[]
function M.get_baseline_lines(abs_path, cwd, turn_id)
  if M.hunk_baselines[abs_path] then
    return vim.deepcopy(M.hunk_baselines[abs_path])
  end
  local turn = M.get_prompt_turn(turn_id)
  if turn then
    if turn.checkpoint then
      local cp_lines, existed = checkpoint.get_file_lines(turn.checkpoint, abs_path)
      if existed and type(cp_lines) == "table" then
        return cp_lines
      elseif turn.checkpoint.kind == "git_tree" then
        -- File did not exist before this turn (newly created by agent)
        return {}
      end
    end
    if turn.baseline_files then
      local rel = git.rel_path(abs_path, turn.root or turn.cwd or cwd)
      local base = turn.baseline_files[rel]
      if base and type(base.lines) == "table" then
        return vim.deepcopy(base.lines)
      end
    end
  end
  local root = git.git_root(cwd or abs_path)
  if root then
    local rel = git.rel_path(abs_path, root)
    local out, code = log.system({ "git", "-C", root, "show", "HEAD:" .. rel })
    if code == 0 then
      return vim.split(out, "\n", { plain = true })
    end
  end
  if M.snapshots[abs_path] then
    return vim.deepcopy(M.snapshots[abs_path])
  end
  return {}
end

--- Accept/stage a changed file
---@param path string
---@param stage_git? boolean
function M.accept_file(path, stage_git)
  M.accepted[path] = true
  if stage_git then
    local root = git.git_root(path)
    if root then
      log.system({ "git", "-C", root, "add", "--", git.rel_path(path, root) })
    end
  end
  refresh_inline_hunks()
end

--- Accept all changed files in current turn
---@param cwd? string
---@param stage_git? boolean
---@return integer count
function M.accept_all(cwd, stage_git)
  local files = M.get_changed_files(cwd)
  for _, f in ipairs(files) do
    M.accept_file(f.rel_path, stage_git)
  end
  return #files
end

--- Revert a changed file to its pre-turn checkpoint (preserving earlier uncommitted work), git HEAD, or snapshot
---@param abs_path string
---@param cwd? string
---@param turn_id? integer
---@return boolean, string|nil
function M.revert_file(abs_path, cwd, turn_id)
  local turn = M.get_prompt_turn(turn_id)
  if turn and turn.checkpoint then
    local ok_cp, act = checkpoint.restore_file(turn.checkpoint, abs_path)
    if ok_cp then
      local rel = git.rel_path(abs_path, turn.root or turn.cwd or cwd)
      M.accepted[rel] = nil
      M.accepted[abs_path] = nil
      M.hunk_baselines[abs_path] = nil
      refresh_inline_hunks()
      return true, act
    end
  end

  local root = git.git_root(cwd or abs_path)
  if root then
    local rel = git.rel_path(abs_path, root)
    local _, code = log.system({ "git", "-C", root, "checkout", "--", rel })
    if code == 0 then
      M.accepted[rel] = nil
      M.accepted[abs_path] = nil
      M.hunk_baselines[abs_path] = nil
      pcall(vim.cmd, "silent! checktime")
      refresh_inline_hunks()
      return true, nil
    end
  end

  if M.snapshots[abs_path] then
    local ok = pcall(vim.fn.writefile, M.snapshots[abs_path], abs_path)
    if ok then
      M.accepted[abs_path] = nil
      M.hunk_baselines[abs_path] = nil
      pcall(vim.cmd, "silent! checktime")
      refresh_inline_hunks()
      return true, nil
    end
  end

  return false, "No baseline or snapshot available for " .. tostring(abs_path)
end

--- Revert all changed files from current turn
---@param cwd? string
---@return integer reverted_count
function M.revert_all(cwd)
  local files = M.get_changed_files(cwd)
  local count = 0
  for _, f in ipairs(files) do
    if M.revert_file(f.abs_path, cwd) then
      count = count + 1
    end
  end
  return count
end

-- =============================================================================
-- PR-Style Inline Review Comments Queue
-- =============================================================================

function M.add_comment(bufnr, start_line, end_line, comment_text)
  if not comment_text or vim.trim(comment_text) == "" then
    return nil
  end
  local abs = vim.api.nvim_buf_get_name(bufnr)
  local rel = abs ~= "" and git.rel_path(abs) or ("[Buffer #" .. bufnr .. "]")
  local total = vim.api.nvim_buf_line_count(bufnr)
  start_line = math.max(1, math.min(start_line or 1, total))
  end_line = math.max(start_line, math.min(end_line or start_line, total))
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_line - 1, end_line, false)

  M._comment_seq = M._comment_seq + 1
  local entry = {
    id = M._comment_seq,
    rel_path = rel,
    abs_path = abs,
    start_line = start_line,
    end_line = end_line,
    snippet = table.concat(lines, "\n"),
    comment = vim.trim(comment_text),
    created_at = os.time(),
  }
  table.insert(M.comments, entry)
  refresh_inline_comments(bufnr)
  return entry
end

function M.list_comments()
  return M.comments
end

function M.remove_comment(idx)
  if M.comments[idx] then
    table.remove(M.comments, idx)
    refresh_inline_comments()
    return true
  end
  return false
end

--- Remove review comment(s) overlapping a buffer line (defaults to current buffer & cursor line)
---@param bufnr? integer
---@param line? integer
---@return integer removed_count
function M.remove_comment_at(bufnr, line)
  local buf = bufnr or vim.api.nvim_get_current_buf()
  local abs = vim.api.nvim_buf_get_name(buf)
  local lnum = line or vim.api.nvim_win_get_cursor(0)[1]
  local removed = 0
  for i = #M.comments, 1, -1 do
    local c = M.comments[i]
    if c.abs_path == abs and lnum >= (c.start_line or 1) and lnum <= (c.end_line or c.start_line or 1) then
      table.remove(M.comments, i)
      removed = removed + 1
    end
  end
  if removed > 0 then
    refresh_inline_comments(buf)
  end
  return removed
end

function M.clear_comments()
  M.comments = {}
  refresh_inline_comments()
end

function M.format_comments_payload(adapter)
  if #M.comments == 0 then
    return ""
  end
  adapter = adapter or adapters.resolve_default()
  local blocks = { "Please address the following code review comments:" }
  for i, c in ipairs(M.comments) do
    local ref = adapters.format_file_ref(adapter, c.rel_path, c.start_line, c.end_line)
    local block = string.format("%d. %s\n   Comment: %s", i, ref, c.comment)
    if c.snippet and vim.trim(c.snippet) ~= "" then
      block = block .. "\n   ```\n" .. c.snippet .. "\n   ```"
    end
    table.insert(blocks, block)
  end
  return table.concat(blocks, "\n\n")
end

return M
