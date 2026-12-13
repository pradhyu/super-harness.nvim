local log = require("super_harness.utils.log")

local M = {}

local uv = vim.uv or vim.loop

local ROOT_CACHE_TTL_MS = 60000
local BRANCH_CACHE_TTL_MS = 4000

M._root_cache = {} -- dir -> { value = string|false, ts = ms }
M._branch_cache = {} -- dir -> { value = string|false, ts = ms }
M._gitdir_cache = {} -- root -> { value = string|false, ts = ms }
M._branch_inflight = {} -- dir -> fun(branch:string|nil)[]

local function now_ms()
  if uv and uv.now then
    return uv.now()
  end
  return os.time() * 1000
end

local function normalize_dir(path)
  local dir = path
  if dir and dir ~= "" then
    if uv and uv.fs_stat then
      local st = uv.fs_stat(dir)
      if st and st.type == "file" then
        dir = dir:match("^(.+)/[^/]+$") or vim.fn.fnamemodify(dir, ":h")
      elseif not st then
        -- Non-existent file path (e.g. unsaved new buffer): strip last segment if parent exists
        local parent = dir:match("^(.+)/[^/]+$")
        if parent and parent ~= "" then
          local pst = uv.fs_stat(parent)
          if pst and pst.type == "directory" then
            dir = parent
          end
        end
      end
    elseif vim.fn.filereadable(dir) == 1 then
      dir = vim.fn.fnamemodify(dir, ":h")
    end
  else
    dir = (uv and uv.cwd and uv.cwd()) or vim.fn.getcwd()
  end
  if not dir or dir == "" then
    return ""
  end
  -- Normalize absolute path without trailing slash
  if dir:sub(1, 1) ~= "/" then
    dir = vim.fn.fnamemodify(dir, ":p")
  end
  if #dir > 1 and dir:sub(-1) == "/" then
    dir = dir:gsub("/+$", "")
    if dir == "" then
      dir = "/"
    end
  end
  return dir
end

--- Read small file content synchronously via libuv (microseconds, zero subprocess)
---@param path string
---@param max_bytes? integer
---@return string|nil
local function read_small_file(path, max_bytes)
  if not uv or not uv.fs_open then
    return nil
  end
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local data = uv.fs_read(fd, max_bytes or 4096, 0)
  uv.fs_close(fd)
  return data
end

--- Walk upward from `dir` using pure libuv stat checks to locate the git root (zero subprocess)
---@param dir string
---@return string|nil root, string[] visited
local function find_git_root_fs(dir)
  if not uv or not uv.fs_stat then
    return nil, {}
  end
  local visited = {}
  local cur = dir
  for _ = 1, 64 do
    if not cur or cur == "" then
      break
    end
    table.insert(visited, cur)
    local dot_git = (cur == "/" and "/.git" or (cur .. "/.git"))
    local st = uv.fs_stat(dot_git)
    if st and (st.type == "directory" or st.type == "file") then
      return cur, visited
    end
    if cur == "/" then
      break
    end
    local parent = cur:match("^(.+)/[^/]+$")
    if not parent or parent == "" then
      parent = "/"
    end
    if parent == cur then
      break
    end
    cur = parent
  end
  return nil, visited
end

--- Resolve the actual .git directory for a repository root (handles worktrees & submodules via gitdir:)
---@param root string
---@return string|nil
function M.git_dir(root)
  if not root or root == "" then
    return nil
  end
  local ts = now_ms()
  local cached = M._gitdir_cache[root]
  if cached and (ts - cached.ts) < ROOT_CACHE_TTL_MS then
    return cached.value or nil
  end
  if uv and uv.fs_stat then
    local dot_git = root .. "/.git"
    local st = uv.fs_stat(dot_git)
    if st then
      if st.type == "directory" then
        M._gitdir_cache[root] = { value = dot_git, ts = ts }
        return dot_git
      elseif st.type == "file" then
        local content = read_small_file(dot_git, 1024)
        local gd = content and content:match("gitdir:%s*([^\r\n]+)")
        if gd and gd ~= "" then
          gd = vim.trim(gd)
          if gd:sub(1, 1) ~= "/" then
            gd = vim.fn.fnamemodify(root .. "/" .. gd, ":p"):gsub("/+$", "")
          end
          M._gitdir_cache[root] = { value = gd, ts = ts }
          return gd
        end
      end
    end
  end
  M._gitdir_cache[root] = { value = false, ts = ts }
  return nil
end

--- Read active branch directly from <git_dir>/HEAD without spawning a git subprocess
---@param dir string
---@return string|nil branch, boolean ok
local function read_branch_fs(dir)
  local root = M.git_root(dir)
  if not root then
    return nil, true -- definitively not a git repo
  end
  local gd = M.git_dir(root)
  if not gd then
    return nil, false
  end
  local head = read_small_file(gd .. "/HEAD", 512)
  if not head then
    return nil, false
  end
  head = vim.trim(head)
  local ref = head:match("^ref:%s*refs/heads/(.+)$")
  if ref and ref ~= "" then
    return ref, true
  end
  local other_ref = head:match("^ref:%s*(.+)$")
  if other_ref and other_ref ~= "" then
    return other_ref, true
  end
  -- Detached HEAD (raw SHA) -> matches `git rev-parse --abbrev-ref HEAD` returning "HEAD"
  if head:match("^[0-9a-fA-F]+$") then
    return "HEAD", true
  end
  return nil, false
end

--- Clear cached git_root and git_branch lookups
function M.invalidate_cache()
  M._root_cache = {}
  M._branch_cache = {}
  M._gitdir_cache = {}
end

--- Find git repository root for a given path or cwd (pure-libuv upward walk with ancestor cache; zero subprocesses)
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

  -- Fast zero-subprocess filesystem lookup unless explicit GIT_DIR/GIT_WORK_TREE overrides are set
  if uv and uv.fs_stat and not vim.env.GIT_DIR and not vim.env.GIT_WORK_TREE then
    local root, visited = find_git_root_fs(dir)
    if root then
      -- Resolve symlinks cleanly if needed (matches git rev-parse --show-toplevel)
      local real = uv.fs_realpath and uv.fs_realpath(root) or root
      for _, vdir in ipairs(visited) do
        M._root_cache[vdir] = { value = real, ts = ts }
      end
      M._root_cache[dir] = { value = real, ts = ts }
      return real
    end
    for _, vdir in ipairs(visited) do
      M._root_cache[vdir] = { value = false, ts = ts }
    end
    M._root_cache[dir] = { value = false, ts = ts }
    return nil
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

--- Return active git branch name (reads .git/HEAD directly; TTL-cached, zero subprocesses)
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

  if not vim.env.GIT_DIR then
    local branch, ok = read_branch_fs(dir)
    if ok then
      M._branch_cache[dir] = { value = branch or false, ts = ts }
      return branch
    end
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

--- Asynchronous git branch lookup (pure-libuv .git/HEAD fast path + single-flight async fallback; never blocks UI thread)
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

  if not vim.env.GIT_DIR then
    local branch, ok = read_branch_fs(dir)
    if ok then
      M._branch_cache[dir] = { value = branch or false, ts = ts }
      cb(branch)
      return
    end
  end

  -- Single-flight coalescing for fallback subprocess
  if M._branch_inflight[dir] then
    table.insert(M._branch_inflight[dir], cb)
    return
  end
  M._branch_inflight[dir] = { cb }

  log.system_async({ "git", "-C", dir, "rev-parse", "--abbrev-ref", "HEAD" }, {}, function(stdout, code)
    local result = nil
    if code == 0 then
      local b = vim.trim(stdout)
      if b ~= "" then
        result = b
      end
    end
    M._branch_cache[dir] = { value = result or false, ts = now_ms() }
    local waiters = M._branch_inflight[dir] or {}
    M._branch_inflight[dir] = nil
    for _, w in ipairs(waiters) do
      pcall(w, result)
    end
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
  local abs = filepath:sub(1, 1) == "/" and filepath or vim.fn.fnamemodify(filepath, ":p")
  local base = root or M.project_root(abs)
  if base:sub(1, 1) ~= "/" then
    base = vim.fn.fnamemodify(base, ":p")
  end
  if base:sub(-1) ~= "/" then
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
