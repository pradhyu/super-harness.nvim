local log = require("super_harness.utils.log")

local M = {}

local uv = vim.uv or vim.loop

---@type table<string, any> dir -> uv_fs_event_t
M._handles = {}
---@type table<string, fun(dir:string, filename:string|nil)> dir -> callback
M._callbacks = {}
---@type any
M._debounce_timer = nil

local DEFAULT_IGNORE = {
  [".git"] = true,
  ["node_modules"] = true,
  ["target"] = true,
  ["dist"] = true,
  ["build"] = true,
  [".venv"] = true,
  ["venv"] = true,
  ["__pycache__"] = true,
  [".next"] = true,
  [".nuxt"] = true,
  [".cache"] = true,
  ["vendor"] = true,
  [".zig-cache"] = true,
  ["zig-out"] = true,
}

local function normalize_dir(dir)
  if not dir or dir == "" then
    return ""
  end
  local p = vim.fn.fnamemodify(dir, ":p")
  if #p > 1 and p:sub(-1) == "/" then
    p = p:sub(1, -2)
  end
  return p
end

--- Start watching a single directory with libuv fs_event
---@param dir string
---@param on_change fun(dir:string, filename:string|nil)
---@param opts? { auto_watch_subdirs?: boolean, max_watches?: integer, ignore?: table<string, boolean> }
---@return boolean
function M.watch(dir, on_change, opts)
  opts = opts or {}
  if not uv or not uv.new_fs_event or not dir or dir == "" then
    return false
  end
  local norm = normalize_dir(dir)
  if norm == "" or vim.fn.isdirectory(norm) ~= 1 then
    return false
  end
  if M._handles[norm] then
    return true
  end

  local max_watches = opts.max_watches or 256
  if vim.tbl_count(M._handles) >= max_watches then
    return false
  end

  local handle, err = uv.new_fs_event()
  if not handle then
    log.debug("uv.new_fs_event failed: " .. tostring(err))
    return false
  end

  local ignore = opts.ignore or DEFAULT_IGNORE
  M._callbacks[norm] = on_change

  local ok = pcall(function()
    handle:start(norm, {}, function(watch_err, filename)
      if watch_err then
        return
      end
      if filename then
        local first_seg = filename:match("^([^/\\]+)") or filename
        if ignore[first_seg] or filename:match("^%.git") or filename:match("%.swp$") or filename:match("~$") then
          return
        end
        -- Dynamically watch newly created subdirectories on Linux/macOS/Windows
        if opts.auto_watch_subdirs ~= false then
          local full = norm .. "/" .. filename
          local st = uv.fs_stat(full)
          if st and st.type == "directory" and not M._handles[full] then
            vim.schedule(function()
              M.watch_recursive(full, on_change, opts)
            end)
          end
        end
      end

      -- Debounce rapid multi-file writes from agents
      if M._debounce_timer then
        pcall(function()
          M._debounce_timer:stop()
          M._debounce_timer:close()
        end)
        M._debounce_timer = nil
      end
      local t = uv.new_timer()
      if t then
        M._debounce_timer = t
        t:start(120, 0, function()
          pcall(function()
            t:stop()
            t:close()
          end)
          M._debounce_timer = nil
          vim.schedule(function()
            pcall(on_change, norm, filename)
          end)
        end)
      end
    end)
  end)

  if not ok then
    M._callbacks[norm] = nil
    pcall(function()
      handle:close()
    end)
    return false
  end

  M._handles[norm] = handle
  return true
end

--- Recursively watch a directory tree using pure libuv fs_scandir (works reliably on Linux inotify)
---@param root string
---@param on_change fun(dir:string, filename:string|nil)
---@param opts? { max_depth?: integer, max_watches?: integer, ignore?: table<string, boolean> }
---@return boolean
function M.watch_recursive(root, on_change, opts)
  opts = opts or {}
  local norm_root = normalize_dir(root)
  if norm_root == "" or vim.fn.isdirectory(norm_root) ~= 1 then
    return false
  end

  local max_depth = opts.max_depth or 6
  local max_watches = opts.max_watches or 256
  local ignore = opts.ignore or DEFAULT_IGNORE
  local watched_any = false

  local queue = { { dir = norm_root, depth = 0 } }
  local head = 1

  while head <= #queue do
    if vim.tbl_count(M._handles) >= max_watches then
      break
    end
    local item = queue[head]
    head = head + 1

    if M.watch(item.dir, on_change, { auto_watch_subdirs = true, max_watches = max_watches, ignore = ignore }) then
      watched_any = true
    end

    if item.depth < max_depth and uv and uv.fs_scandir then
      local fd = uv.fs_scandir(item.dir)
      if fd then
        while true do
          local name, ftype = uv.fs_scandir_next(fd)
          if not name then
            break
          end
          if not ignore[name] and name:sub(1, 1) ~= "." then
            local child = item.dir .. "/" .. name
            if not ftype then
              local st = uv.fs_stat(child)
              ftype = st and st.type or nil
            end
            if ftype == "directory" then
              table.insert(queue, { dir = child, depth = item.depth + 1 })
            end
          end
        end
      end
    end
  end

  return watched_any
end

--- Guarantee that the parent directory of a loaded code buffer is watched (even outside project root or deep subdirs)
---@param bufnr integer
---@param on_change fun(dir:string, filename:string|nil)
---@return boolean
function M.watch_buffer(bufnr, on_change)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not log.is_code_buffer(bufnr) then
    return false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if not name or name == "" then
    return false
  end
  local parent = vim.fn.fnamemodify(name, ":p:h")
  if parent == "" or vim.fn.isdirectory(parent) ~= 1 then
    return false
  end
  return M.watch(parent, on_change, { auto_watch_subdirs = false, max_watches = 384 })
end

--- Stop watching a specific directory
---@param dir string
function M.unwatch(dir)
  local norm = normalize_dir(dir)
  local h = M._handles[norm] or M._handles[dir]
  if h then
    pcall(function()
      h:stop()
      h:close()
    end)
    M._handles[norm] = nil
    M._handles[dir] = nil
    M._callbacks[norm] = nil
    M._callbacks[dir] = nil
  end
end

--- Stop all active libuv watchers (called by :SuperHarnessReload & VimLeavePre)
function M.stop_all()
  if M._debounce_timer then
    pcall(function()
      M._debounce_timer:stop()
      M._debounce_timer:close()
    end)
    M._debounce_timer = nil
  end
  for dir, h in pairs(M._handles) do
    pcall(function()
      h:stop()
      h:close()
    end)
    M._handles[dir] = nil
  end
  M._callbacks = {}
end

--- Return list of currently watched directories
---@return string[]
function M.list()
  return vim.tbl_keys(M._handles)
end

return M
