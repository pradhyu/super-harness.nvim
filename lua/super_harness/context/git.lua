local log = require("super_harness.utils.log")

local M = {}

local uv = vim.uv or vim.loop

local ROOT_CACHE_TTL_MS = 15000
local BRANCH_CACHE_TTL_MS = 4000

M._root_cache = {} -- dir -> { value = string|false, ts = ms }
M._branch_cache = {} -- dir -> { value = string|false, ts = ms }

local function now_ms()
  if uv and uv.now then
    return uv.now()
  end
  return os.time() * 1000
end

local function normalize_dir(path)
  local dir = path
  if dir and dir ~= "" then
    if vim.fn.filereadable(dir) == 1 then
      dir = vim.fn.fnamemodify(dir, ":h")
    end
  else
    dir = vim.fn.getcwd()
  end
  return vim.fn.fnamemodify(dir, ":p"):gsub("/$", "")
end

--- Clear cached git_root and git_branch lookups
function M.invalidate_cache()
  M._root_cache = {}
  M._branch_cache = {}
end

--- Find git repository root for a given path or cwd (with TTL cache to avoid repeated git spawns)
---@param path? string
---@return string|nil
function M.git_root(path)
  local dir = normalize_dir(path)
  if dir == "" then
    return nil
  end
  local ts = now_ms()
  local cached = M._root_cache[dir]
  if cached and (ts - cached.ts) < ROOT_CACHE_TTL_MS then
    return cached.value or nil
  end

  local stdout, code = log.system({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
  if code == 0 then
    local root = vim.trim(stdout)
    if root ~= "" then
      M._root_cache[dir] = { value = root, ts = ts }
      return root
    end
  end
  M._root_cache[dir] = { value = false, ts = ts }
  return nil
end

--- Return active git branch name (with TTL cache)
---@param cwd? string
---@return string|nil
function M.git_branch(cwd)
  local dir = normalize_dir(cwd)
  if dir == "" then
    return nil
  end
  local ts = now_ms()
  local cached = M._branch_cache[dir]
  if cached and (ts - cached.ts) < BRANCH_CACHE_TTL_MS then
    return cached.value or nil
  end

  local stdout, code = log.system({ "git", "-C", dir, "rev-parse", "--abbrev-ref", "HEAD" })
  if code == 0 then
    local b = vim.trim(stdout)
    if b ~= "" then
      M._branch_cache[dir] = { value = b, ts = ts }
      return b
    end
  end
  M._branch_cache[dir] = { value = false, ts = ts }
  return nil
end

--- Asynchronous git branch lookup (never blocks UI thread)
---@param cwd? string
---@param cb fun(branch: string|nil)
function M.git_branch_async(cwd, cb)
  local dir = normalize_dir(cwd)
  if dir == "" then
    cb(nil)
    return
  end
  local ts = now_ms()
  local cached = M._branch_cache[dir]
  if cached and (ts - cached.ts) < BRANCH_CACHE_TTL_MS then
    cb(cached.value or nil)
    return
  end
  log.system_async({ "git", "-C", dir, "rev-parse", "--abbrev-ref", "HEAD" }, {}, function(stdout, code)
    if code == 0 then
      local b = vim.trim(stdout)
      if b ~= "" then
        M._branch_cache[dir] = { value = b, ts = now_ms() }
        cb(b)
        return
      end
    end
    M._branch_cache[dir] = { value = false, ts = now_ms() }
    cb(nil)
  end)
end

--- Resolve project root (git root else cwd)
---@param path? string
---@return string
function M.project_root(path)
  return M.git_root(path) or vim.fn.getcwd()
end

--- Convert absolute path to clean relative path from project root
---@param filepath string
---@param root? string
---@return string
function M.rel_path(filepath, root)
  if not filepath or filepath == "" then
    return ""
  end
  local abs = vim.fn.fnamemodify(filepath, ":p")
  local base = vim.fn.fnamemodify(root or M.project_root(abs), ":p")
  if not base:match("/$") then
    base = base .. "/"
  end
  if abs:sub(1, #base) == base then
    return abs:sub(#base + 1)
  end
  return vim.fn.fnamemodify(abs, ":~:.")
end

--- Collect git diff (unstaged or staged)
---@param opts? { staged?: boolean, cwd?: string }
---@return table|nil
function M.collect_diff(opts)
  opts = opts or {}
  local root = M.git_root(opts.cwd)
  if not root then
    return nil
  end
  local cmd = { "git", "-C", root, "diff" }
  if opts.staged then
    table.insert(cmd, "--cached")
  end
  local stdout, code = log.system(cmd)
  if code ~= 0 or vim.trim(stdout) == "" then
    return nil
  end
  local label = opts.staged and "Staged Git Diff" or "Unstaged Git Diff"
  local text = string.format("%s:\n```diff\n%s\n```", label, vim.trim(stdout))
  return {
    key = opts.staged and "git:staged" or "git:unstaged",
    kind = "git_diff",
    label = label,
    text = text,
    tokens = log.estimate_tokens(text),
  }
end

return M
