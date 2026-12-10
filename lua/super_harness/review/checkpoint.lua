local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")

local M = {}

---@class SuperHarnessCheckpoint
---@field kind "git_tree"|"snapshot"
---@field root string
---@field tree? string
---@field files? table<string, string[]>
---@field created_at integer

--- Create a temporary git tree object capturing the full working tree (including untracked non-ignored files)
--- WITHOUT touching the repository's real .git/index or creating commits/stashes.
---@param root string
---@return string|nil tree_sha
local function write_shadow_tree(root)
  local tmp_idx = vim.fn.tempname()
  pcall(os.remove, tmp_idx)
  local env = { GIT_INDEX_FILE = tmp_idx }

  local _, add_code = log.system({ "git", "-C", root, "add", "-A" }, { env = env, timeout = 8000 })
  if add_code ~= 0 then
    pcall(os.remove, tmp_idx)
    return nil
  end

  local tree_out, tree_code = log.system({ "git", "-C", root, "write-tree" }, { env = env, timeout = 5000 })
  pcall(os.remove, tmp_idx)

  if tree_code ~= 0 then
    return nil
  end
  local sha = vim.trim(tree_out or "")
  if #sha < 7 then
    return nil
  end
  return sha
end

--- Capture a full pre-turn checkpoint for cwd (git shadow-tree if in a git repo, else buffer snapshot)
---@param cwd? string
---@return SuperHarnessCheckpoint
function M.capture(cwd)
  local target = cwd or vim.fn.getcwd()
  local root = git.git_root(target)
  if root then
    local tree = write_shadow_tree(root)
    if tree then
      return {
        kind = "git_tree",
        root = root,
        tree = tree,
        created_at = os.time(),
      }
    end
  end

  -- Snapshot fallback for non-git workspaces
  local files = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and log.is_code_buffer(buf) then
      local abs = vim.api.nvim_buf_get_name(buf)
      if abs ~= "" and vim.fn.filereadable(abs) == 1 then
        local ok, lines = pcall(vim.fn.readfile, abs)
        if ok and type(lines) == "table" then
          files[abs] = lines
        end
      end
    end
  end
  return {
    kind = "snapshot",
    root = target,
    files = files,
    created_at = os.time(),
  }
end

--- Read raw file bytes from a git shadow-tree checkpoint
---@param cp SuperHarnessCheckpoint
---@param rel_path string
---@return string|nil raw_bytes
local function read_blob(cp, rel_path)
  if not cp or cp.kind ~= "git_tree" or not cp.tree or not rel_path or rel_path == "" then
    return nil
  end
  local _, exists_code = log.system({ "git", "-C", cp.root, "cat-file", "-e", cp.tree .. ":" .. rel_path })
  if exists_code ~= 0 then
    return nil
  end
  local raw, code = log.system(
    { "git", "-C", cp.root, "cat-file", "blob", cp.tree .. ":" .. rel_path },
    { text = false, timeout = 5000 }
  )
  if code ~= 0 then
    return nil
  end
  return raw
end

--- Return file lines as they existed in the checkpoint (nil if file did not exist in checkpoint)
---@param cp SuperHarnessCheckpoint
---@param abs_path string
---@return string[]|nil lines, boolean existed
function M.get_file_lines(cp, abs_path)
  if not cp or not abs_path or abs_path == "" then
    return nil, false
  end
  if cp.kind == "git_tree" and cp.tree then
    local rel = git.rel_path(abs_path, cp.root)
    local raw = read_blob(cp, rel)
    if raw == nil then
      return nil, false
    end
    if raw == "" then
      return {}, true
    end
    local normalized = raw:gsub("\r\n", "\n")
    if normalized:sub(-1) == "\n" then
      normalized = normalized:sub(1, -2)
    end
    return vim.split(normalized, "\n", { plain = true }), true
  elseif cp.kind == "snapshot" and cp.files and cp.files[abs_path] then
    return vim.deepcopy(cp.files[abs_path]), true
  end
  return nil, false
end

--- Restore a single file back to its exact pre-turn checkpoint state (deletes file if newly created after checkpoint)
---@param cp SuperHarnessCheckpoint
---@param abs_path string
---@return boolean ok, string|nil action ("restored"|"deleted"|error_msg)
function M.restore_file(cp, abs_path)
  if not cp or not abs_path or abs_path == "" then
    return false, "Invalid checkpoint or file path"
  end

  if cp.kind == "git_tree" and cp.tree then
    local rel = git.rel_path(abs_path, cp.root)
    local raw = read_blob(cp, rel)
    if raw == nil then
      -- File did not exist at checkpoint time -> delete newly created file
      if vim.fn.filereadable(abs_path) == 1 then
        local ok_rm, err_rm = os.remove(abs_path)
        if not ok_rm then
          return false, "Failed to remove newly created file: " .. tostring(err_rm)
        end
        pcall(vim.cmd, "silent! checktime")
        return true, "deleted"
      end
      return true, "unchanged"
    end

    log.ensure_dir(abs_path)
    local f, err = io.open(abs_path, "wb")
    if not f then
      return false, "Failed to write file: " .. tostring(err)
    end
    f:write(raw)
    f:close()
    pcall(vim.cmd, "silent! checktime")
    return true, "restored"
  elseif cp.kind == "snapshot" and cp.files and cp.files[abs_path] then
    local ok = pcall(vim.fn.writefile, cp.files[abs_path], abs_path)
    if ok then
      pcall(vim.cmd, "silent! checktime")
      return true, "restored"
    end
    return false, "Failed to write snapshot file"
  end

  return false, "File not present in checkpoint"
end

--- Compute file-level diff summary between a checkpoint and the current working tree
---@param cp SuperHarnessCheckpoint
---@return table[] entries { { status = "M"|"A"|"D", rel_path = string, abs_path = string }, ... }
function M.diff_from_current(cp)
  if not cp then
    return {}
  end

  local entries = {}
  if cp.kind == "git_tree" and cp.tree then
    local cur_tree = write_shadow_tree(cp.root)
    if not cur_tree or cur_tree == cp.tree then
      return {}
    end
    local out, code = log.system({
      "git",
      "-C",
      cp.root,
      "diff-tree",
      "-r",
      "--no-renames",
      "--name-status",
      cp.tree,
      cur_tree,
    }, { timeout = 5000 })
    if code ~= 0 then
      return {}
    end
    for line in (out or ""):gmatch("[^\r\n]+") do
      local status, rel = line:match("^([AMD])%s+(.+)$")
      if status and rel and rel ~= "" then
        table.insert(entries, {
          status = status,
          rel_path = rel,
          abs_path = cp.root .. "/" .. rel,
        })
      end
    end
    return entries
  elseif cp.kind == "snapshot" and cp.files then
    for abs, old_lines in pairs(cp.files) do
      if vim.fn.filereadable(abs) ~= 1 then
        table.insert(entries, { status = "D", rel_path = git.rel_path(abs, cp.root), abs_path = abs })
      else
        local ok, cur = pcall(vim.fn.readfile, abs)
        if ok and table.concat(cur, "\n") ~= table.concat(old_lines, "\n") then
          table.insert(entries, { status = "M", rel_path = git.rel_path(abs, cp.root), abs_path = abs })
        end
      end
    end
    table.sort(entries, function(a, b)
      return a.rel_path < b.rel_path
    end)
    return entries
  end

  return {}
end

--- Restore the entire working tree back to the exact state captured in the checkpoint
--- (modifies/restores changed & deleted files, deletes newly created files, leaves .git/index untouched)
---@param cp SuperHarnessCheckpoint
---@return boolean ok, { restored: string[], deleted: string[], errors: string[] }
function M.restore_all(cp)
  local report = { restored = {}, deleted = {}, errors = {} }
  if not cp then
    table.insert(report.errors, "No checkpoint available")
    return false, report
  end

  local diffs = M.diff_from_current(cp)
  for _, d in ipairs(diffs) do
    local ok, act = M.restore_file(cp, d.abs_path)
    if ok then
      if act == "deleted" then
        table.insert(report.deleted, d.rel_path)
      elseif act == "restored" then
        table.insert(report.restored, d.rel_path)
      end
    else
      table.insert(report.errors, string.format("%s: %s", d.rel_path, tostring(act)))
    end
  end

  pcall(vim.cmd, "silent! checktime")
  return #report.errors == 0, report
end

return M
