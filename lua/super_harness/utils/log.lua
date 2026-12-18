local M = {}

M.levels = {
  DEBUG = vim.log.levels.DEBUG,
  INFO = vim.log.levels.INFO,
  WARN = vim.log.levels.WARN,
  ERROR = vim.log.levels.ERROR,
}

M.debug_enabled = false

M.file_log = {
  enabled = false,
  dir = ".log",
  filename = "super-harness.md",
  git_exclude = true,
  max_size_kb = 1024,
  root = nil,
}

local _git_excluded_roots = {}

local function resolve_log_root(root)
  if type(root) == "string" and root ~= "" then
    return root
  end
  if type(M.file_log.root) == "string" and M.file_log.root ~= "" then
    return M.file_log.root
  end
  local ok_git, git = pcall(require, "super_harness.context.git")
  if ok_git and git.project_root then
    local ok_r, r = pcall(git.project_root)
    if ok_r and type(r) == "string" and r ~= "" then
      return r
    end
  end
  return vim.fn.getcwd()
end

local function is_abs_path(p)
  return type(p) == "string" and (p:sub(1, 1) == "/" or p:match("^%a:[/\\]") ~= nil)
end

--- Resolve the active Markdown debug log path (<project_root>/.log/super-harness.md by default)
---@param root? string
---@return string path, string root_dir
function M.get_log_path(root)
  local base_root = resolve_log_root(root)
  local dir = M.file_log.dir or ".log"
  local filename = M.file_log.filename or "super-harness.md"
  local full_dir
  if is_abs_path(dir) then
    full_dir = dir:gsub("/+$", "")
  else
    full_dir = base_root:gsub("/+$", "") .. "/" .. dir:gsub("^/+", ""):gsub("/+$", "")
  end
  return full_dir .. "/" .. filename, base_root
end

--- Ensure relative log dir (e.g. `.log/`) is listed in `.git/info/exclude` so git status stays clean
---@param root string
---@param dir string
local function ensure_git_exclude(root, dir)
  if not M.file_log.git_exclude or not root or root == "" or is_abs_path(dir) then
    return
  end
  local clean_dir = dir:gsub("^%./", ""):gsub("^/+", ""):gsub("/+$", "")
  if clean_dir == "" then
    return
  end
  local cache_key = root .. "|" .. clean_dir
  if _git_excluded_roots[cache_key] then
    return
  end
  _git_excluded_roots[cache_key] = true

  local git_entry = root:gsub("/+$", "") .. "/.git"
  local git_dir = nil
  if vim.fn.isdirectory(git_entry) == 1 then
    git_dir = git_entry
  elseif vim.fn.filereadable(git_entry) == 1 then
    local ok_r, lines = pcall(vim.fn.readfile, git_entry, "", 1)
    local gd = ok_r and lines and lines[1] and lines[1]:match("^gitdir:%s*(.+)$")
    if gd and gd ~= "" then
      gd = vim.trim(gd)
      git_dir = is_abs_path(gd) and gd or (root:gsub("/+$", "") .. "/" .. gd)
    end
  end
  if not git_dir then
    return
  end

  local exclude_path = git_dir:gsub("/+$", "") .. "/info/exclude"
  local pattern = clean_dir .. "/"
  local existing = {}
  if vim.fn.filereadable(exclude_path) == 1 then
    local ok_r, lines = pcall(vim.fn.readfile, exclude_path)
    if ok_r and type(lines) == "table" then
      existing = lines
      for _, line in ipairs(lines) do
        local t = vim.trim(line)
        if t == pattern or t == clean_dir or t == ("/" .. pattern) or t == ("/" .. clean_dir) then
          return
        end
      end
    end
  end
  if M.ensure_dir(exclude_path) then
    local f = io.open(exclude_path, "a")
    if f then
      if #existing > 0 and existing[#existing] ~= "" then
        f:write("\n")
      end
      f:write("# SuperHarness debug logs\n" .. pattern .. "\n")
      f:close()
    end
  end
end

local function write_md_header(f, root_dir)
  f:write("# SuperHarness Debug Log\n\n")
  f:write(string.format("- **Started:** `%s`\n", os.date("%Y-%m-%d %H:%M:%S")))
  f:write(string.format("- **Workspace:** `%s`\n\n", tostring(root_dir or "")))
  f:write("---\n\n")
end

--- Configure toggleable Markdown file logging
---@param opts? table
function M.configure_file_log(opts)
  if type(opts) ~= "table" then
    return
  end
  if opts.enabled ~= nil then
    M.file_log.enabled = opts.enabled == true
  end
  if type(opts.dir) == "string" and opts.dir ~= "" then
    M.file_log.dir = opts.dir
  end
  if type(opts.filename) == "string" and opts.filename ~= "" then
    M.file_log.filename = opts.filename
  end
  if opts.git_exclude ~= nil then
    M.file_log.git_exclude = opts.git_exclude ~= false
  end
  if tonumber(opts.max_size_kb) then
    M.file_log.max_size_kb = math.max(16, tonumber(opts.max_size_kb))
  end
  if opts.root ~= nil then
    M.file_log.root = (type(opts.root) == "string" and opts.root ~= "") and opts.root or nil
  end
end

local function level_to_name(level)
  if level == vim.log.levels.ERROR then
    return "ERROR"
  elseif level == vim.log.levels.WARN then
    return "WARN"
  elseif level == vim.log.levels.DEBUG then
    return "DEBUG"
  end
  return "INFO"
end

--- Append a formatted Markdown entry to the debug log file when file logging is enabled
---@param level_name string
---@param msg string
---@param tag? string
---@param details? any
---@return boolean
function M.write_log(level_name, msg, tag, details)
  if not M.file_log.enabled then
    return false
  end
  local path, root_dir = M.get_log_path()
  if not M.ensure_dir(path) then
    return false
  end
  ensure_git_exclude(root_dir, M.file_log.dir or ".log")

  local max_bytes = (M.file_log.max_size_kb or 1024) * 1024
  local fsize = vim.fn.getfsize(path)
  local need_header = (fsize <= 0) or (fsize > max_bytes)
  local mode = need_header and "w" or "a"
  local f = io.open(path, mode)
  if not f then
    return false
  end
  if need_header then
    write_md_header(f, root_dir)
  end

  local ts = os.date("%H:%M:%S")
  local tag_str = (tag and tag ~= "") and string.format(" `%s` —", tostring(tag)) or ""
  local clean_msg = tostring(msg or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local first_line, rest = clean_msg:match("^([^\n]*)\n(.*)$")
  if first_line then
    f:write(string.format("- `%s` **[%s]**%s %s\n", ts, level_name, tag_str, first_line))
    f:write("  ```text\n")
    for _, l in ipairs(vim.split(rest, "\n", { plain = true })) do
      f:write("  " .. l .. "\n")
    end
    f:write("  ```\n")
  else
    f:write(string.format("- `%s` **[%s]**%s %s\n", ts, level_name, tag_str, clean_msg))
  end

  if details ~= nil then
    local d_str
    if type(details) == "table" then
      d_str = vim.inspect(details)
    else
      d_str = tostring(details)
    end
    if vim.trim(d_str) ~= "" then
      local fence = type(details) == "table" and "lua" or "text"
      f:write("  ```" .. fence .. "\n")
      for _, l in ipairs(vim.split(d_str:gsub("\r\n", "\n"):gsub("\r", "\n"), "\n", { plain = true })) do
        f:write("  " .. l .. "\n")
      end
      f:write("  ```\n")
    end
  end

  f:close()
  return true
end

--- Write a trace entry ONLY to the Markdown debug log (never spams vim.notify)
---@param tag string
---@param msg string
---@param details? any
function M.trace(tag, msg, details)
  if M.file_log.enabled then
    pcall(M.write_log, "TRACE", msg, tag, details)
  end
end

--- Clear / reset the Markdown debug log file
---@param root? string
---@return string path, boolean ok
function M.clear_log(root)
  local path, root_dir = M.get_log_path(root)
  if not M.ensure_dir(path) then
    return path, false
  end
  local f = io.open(path, "w")
  if not f then
    return path, false
  end
  write_md_header(f, root_dir)
  f:close()
  return path, true
end

--- Structured notification helper
---@param msg string
---@param level? integer
function M.notify(msg, level)
  if M.file_log.enabled then
    pcall(M.write_log, level_to_name(level), tostring(msg))
  end
  vim.schedule(function()
    vim.notify(tostring(msg), level or vim.log.levels.INFO, { title = "SuperHarness" })
  end)
end

function M.debug(msg)
  if M.debug_enabled then
    M.notify("[DEBUG] " .. tostring(msg), vim.log.levels.DEBUG)
  elseif M.file_log.enabled then
    pcall(M.write_log, "DEBUG", tostring(msg))
  end
end

function M.info(msg)
  M.notify(msg, vim.log.levels.INFO)
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

function M.error(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

local _cached_ancestors = nil

--- Walk /proc/<pid>/stat to collect ancestor PIDs of the current Neovim process (Linux)
---@return table<integer, boolean>
local function get_ancestor_pids()
  if _cached_ancestors then
    return _cached_ancestors
  end
  local pids = {}
  local cur = vim.fn.getpid()
  for _ = 1, 16 do
    if not cur or cur <= 1 or pids[cur] then
      break
    end
    pids[cur] = true
    local ok, lines = pcall(vim.fn.readfile, string.format("/proc/%d/stat", cur))
    if not ok or not lines or not lines[1] then
      break
    end
    -- Format: pid (comm) state ppid ...
    local rest = lines[1]:match("%)%s+%S+%s+(%d+)")
    cur = tonumber(rest)
  end
  _cached_ancestors = pids
  return pids
end

--- Best-effort focus of the OS terminal window hosting this Neovim instance (Hyprland)
function M.focus_host_window()
  if not vim.env.HYPRLAND_INSTANCE_SIGNATURE or vim.env.HYPRLAND_INSTANCE_SIGNATURE == "" then
    return
  end
  if vim.fn.executable("hyprctl") ~= 1 or not vim.system then
    return
  end
  local ancestors = get_ancestor_pids()
  pcall(vim.system, { "hyprctl", "clients", "-j" }, { text = true, timeout = 2000 }, function(res)
    if not res or res.code ~= 0 or not res.stdout or res.stdout == "" then
      return
    end
    local ok, clients = pcall(vim.json.decode, res.stdout)
    if not ok or type(clients) ~= "table" then
      return
    end
    for _, c in ipairs(clients) do
      if type(c) == "table" and c.pid and ancestors[tonumber(c.pid)] and c.address then
        pcall(vim.system, { "hyprctl", "dispatch", "focuswindow", "address:" .. tostring(c.address) }, { detach = true })
        return
      end
    end
  end)
end

--- Send an asynchronous OS desktop notification (notify-send on Linux, osascript on macOS).
--- Silently no-ops in headless mode (e.g. unit tests) or if no notifier binary is installed.
--- When `opts.on_click` is provided on Linux, uses `notify-send -A` so clicking the notification invokes the callback.
---@param title string
---@param body string
---@param opts? { urgency?: "low"|"normal"|"critical", on_click?: fun(), action_label?: string }
function M.desktop_notify(title, body, opts)
  opts = opts or {}
  vim.schedule(function()
    if #vim.api.nvim_list_uis() == 0 then
      return
    end
    local urgency = opts.urgency or "normal"
    local has_click = type(opts.on_click) == "function"
    if vim.fn.executable("notify-send") == 1 then
      if has_click and vim.system then
        local label = opts.action_label or "Open in Neovim"
        local cmd = {
          "notify-send",
          "-a",
          "SuperHarness",
          "-u",
          urgency,
          "-A",
          "default=" .. tostring(label),
          tostring(title),
          tostring(body),
        }
        pcall(vim.system, cmd, { text = true }, function(res)
          if res and res.code == 0 and vim.trim(res.stdout or "") == "default" then
            vim.schedule(function()
              pcall(opts.on_click)
            end)
          end
        end)
        return
      end
      local cmd = { "notify-send", "-a", "SuperHarness", "-u", urgency, tostring(title), tostring(body) }
      if vim.system then
        pcall(vim.system, cmd, { detach = true })
      else
        pcall(vim.fn.jobstart, cmd, { detach = true })
      end
    elseif vim.fn.executable("osascript") == 1 then
      local esc_title = tostring(title):gsub('"', '\\"')
      local esc_body = tostring(body):gsub('"', '\\"')
      local cmd = { "osascript", "-e", string.format('display notification "%s" with title "%s"', esc_body, esc_title) }
      if vim.system then
        pcall(vim.system, cmd, { detach = true })
      else
        pcall(vim.fn.jobstart, cmd, { detach = true })
      end
    end
  end)
end

--- Run a synchronous system command safely
---@param cmd string[]
---@param opts? { cwd?: string, timeout?: integer, env?: table<string, string>, text?: boolean }
---@return string stdout, integer code
function M.system(cmd, opts)
  opts = opts or {}
  if vim.system then
    local sys_opts = {
      text = opts.text ~= false,
      cwd = opts.cwd,
      timeout = opts.timeout or 4000,
    }
    if opts.env then
      sys_opts.env = opts.env
    end
    local ok, obj = pcall(function()
      return vim.system(cmd, sys_opts):wait()
    end)
    if ok and obj then
      return obj.stdout or "", obj.code or 1
    end
    return "", 1
  end
  local out = vim.fn.system(cmd)
  return out or "", vim.v.shell_error
end

--- Run an asynchronous system command safely (falls back to sync if vim.system is unavailable)
---@param cmd string[]
---@param opts? { cwd?: string, timeout?: integer, env?: table<string, string>, text?: boolean }
---@param cb fun(stdout: string, code: integer)
function M.system_async(cmd, opts, cb)
  opts = opts or {}
  if vim.system then
    local sys_opts = {
      text = opts.text ~= false,
      cwd = opts.cwd,
      timeout = opts.timeout or 4000,
    }
    if opts.env then
      sys_opts.env = opts.env
    end
    local ok = pcall(vim.system, cmd, sys_opts, function(obj)
      local out = (obj and obj.stdout) or ""
      local code = (obj and obj.code) or 1
      vim.schedule(function()
        pcall(cb, out, code)
      end)
    end)
    if ok then
      return
    end
  end
  local out, code = M.system(cmd, opts)
  vim.schedule(function()
    pcall(cb, out, code)
  end)
end

--- Ensure parent directory exists safely
---@param filepath string
---@return boolean
function M.ensure_dir(filepath)
  local dir = vim.fn.fnamemodify(filepath, ":h")
  if dir and dir ~= "" and vim.fn.isdirectory(dir) == 0 then
    local ok = pcall(vim.fn.mkdir, dir, "p")
    return ok and vim.fn.isdirectory(dir) == 1
  end
  return true
end

--- Read JSON file safely
---@param filepath string
---@return table|nil
function M.read_json(filepath)
  if not filepath or vim.fn.filereadable(filepath) ~= 1 then
    return nil
  end
  local lines = vim.fn.readfile(filepath)
  if not lines or #lines == 0 then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, table.concat(lines, "\n"))
  if ok and type(decoded) == "table" then
    return decoded
  end
  return nil
end

--- Write JSON file safely
---@param filepath string
---@param data table
---@return boolean
function M.write_json(filepath, data)
  if not M.ensure_dir(filepath) then
    return false
  end
  local ok, encoded = pcall(vim.json.encode, data)
  if not ok then
    return false
  end
  local wok = pcall(vim.fn.writefile, { encoded }, filepath)
  return wok
end

--- Write JSON file asynchronously using libuv (never blocks the UI main loop)
---@param filepath string
---@param data table
---@param cb? fun(ok: boolean)
function M.write_json_async(filepath, data, cb)
  local uv = vim.uv or vim.loop
  if not uv or not uv.fs_open then
    local ok = M.write_json(filepath, data)
    if cb then
      vim.schedule(function()
        pcall(cb, ok)
      end)
    end
    return
  end
  if not M.ensure_dir(filepath) then
    if cb then
      vim.schedule(function()
        pcall(cb, false)
      end)
    end
    return
  end
  local ok, encoded = pcall(vim.json.encode, data)
  if not ok then
    if cb then
      vim.schedule(function()
        pcall(cb, false)
      end)
    end
    return
  end
  local payload = encoded .. "\n"
  uv.fs_open(filepath, "w", 420, function(open_err, fd)
    if open_err or not fd then
      if cb then
        vim.schedule(function()
          pcall(cb, false)
        end)
      end
      return
    end
    uv.fs_write(fd, payload, 0, function(write_err)
      uv.fs_close(fd, function()
        if cb then
          vim.schedule(function()
            pcall(cb, write_err == nil)
          end)
        end
      end)
    end)
  end)
end

--- Estimate LLM tokens (~4 chars per token)
---@param text string|nil
---@return integer
function M.estimate_tokens(text)
  if type(text) ~= "string" or text == "" then
    return 0
  end
  return math.max(1, math.ceil(#text / 4))
end

---@param count integer
---@return string
function M.format_tokens(count)
  count = tonumber(count) or 0
  if count >= 1000 then
    return string.format("%.1fk", count / 1000)
  end
  return tostring(count)
end

---@param secs number
---@return string
function M.format_duration(secs)
  secs = math.max(0, math.floor(tonumber(secs) or 0))
  if secs < 60 then
    return string.format("%ds", secs)
  elseif secs < 3600 then
    return string.format("%dm %ds", math.floor(secs / 60), secs % 60)
  end
  return string.format("%dh %dm", math.floor(secs / 3600), math.floor((secs % 3600) / 60))
end

---@param str string
---@param max_len integer
---@return string
function M.truncate(str, max_len)
  if type(str) ~= "string" then
    return ""
  end
  if #str <= max_len then
    return str
  end
  if max_len <= 3 then
    return str:sub(1, max_len)
  end
  return str:sub(1, max_len - 3) .. "..."
end

--- Check whether a buffer is a normal editable code buffer
---@param bufnr integer
---@return boolean
function M.is_code_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if vim.b[bufnr].super_harness_buf then
    return false
  end
  return vim.bo[bufnr].buftype == ""
end

return M
