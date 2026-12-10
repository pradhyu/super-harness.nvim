local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")
local adapters = require("super_harness.adapters")
local backends = require("super_harness.backends")
local checkpoint = require("super_harness.review.checkpoint")
local review = require("super_harness.review")

local M = {}

---@type table<string, table> name -> worktree record
M._worktrees = {}
M._buf = nil
M._win = nil
M._diff_buf = nil
M._diff_win = nil
M._line_map = {}

local function sanitize_name(name)
  local s = tostring(name or "wt"):gsub("[^%w_%-]", "-")
  if s == "" then
    s = "wt"
  end
  return s
end

local function git_common_dir(root)
  local out, code = log.system({ "git", "-C", root, "rev-parse", "--git-common-dir" })
  if code == 0 and vim.trim(out) ~= "" then
    local d = vim.trim(out)
    if d:sub(1, 1) ~= "/" then
      d = root .. "/" .. d
    end
    return vim.fn.fnamemodify(d, ":p"):gsub("/$", "")
  end
  return root .. "/.git"
end

--- Overlay uncommitted working-tree changes from `src_root` onto `dst_wt` so the worktree
--- starts from the exact current workspace state (modified, deleted, and untracked files).
local function mirror_dirty_state(src_root, dst_wt)
  local out, code = log.system({ "git", "-C", src_root, "status", "--porcelain" })
  if code ~= 0 or vim.trim(out) == "" then
    return
  end
  for line in out:gmatch("[^\r\n]+") do
    local xy = line:sub(1, 2)
    local rel = vim.trim(line:sub(4))
    local renamed = rel:match("->%s+(.+)$")
    if renamed then
      rel = renamed
    end
    if rel ~= "" then
      local src = src_root .. "/" .. rel
      local dst = dst_wt .. "/" .. rel
      if xy:find("D", 1, true) and vim.fn.filereadable(src) == 0 then
        pcall(os.remove, dst)
      elseif vim.fn.filereadable(src) == 1 then
        log.ensure_dir(dst)
        local inf = io.open(src, "rb")
        if inf then
          local data = inf:read("*all")
          inf:close()
          local outf = io.open(dst, "wb")
          if outf then
            outf:write(data or "")
            outf:close()
          end
        end
      end
    end
  end
end

--- Create an isolated git worktree mirroring the current workspace state
---@param name string
---@param cwd? string
---@return table|nil wt, string|nil err
function M.create(name, cwd)
  local root = git.git_root(cwd)
  if not root then
    return nil, "Git repository required for isolated worktrees"
  end

  local safe = sanitize_name(name)
  local base_dir = git_common_dir(root) .. "/super-harness-worktrees"
  vim.fn.mkdir(base_dir, "p")

  local wt_path = base_dir .. "/" .. safe .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(100, 999))
  local out, code = log.system({ "git", "-C", root, "worktree", "add", "--detach", wt_path, "HEAD" }, { timeout = 8000 })
  if code ~= 0 then
    return nil, "git worktree add failed: " .. vim.trim(out or "")
  end

  mirror_dirty_state(root, wt_path)
  local base_cp = checkpoint.capture(wt_path)

  local record = {
    name = safe,
    root = root,
    path = wt_path,
    base_cp = base_cp,
    session_id = nil,
    adapter = nil,
    prompt = "",
    created_at = os.time(),
  }
  M._worktrees[record.name] = record
  return record, nil
end

--- List active worktrees
---@return table[]
function M.list()
  local out = {}
  for _, wt in pairs(M._worktrees) do
    table.insert(out, wt)
  end
  table.sort(out, function(a, b)
    return (a.created_at or 0) < (b.created_at or 0)
  end)
  return out
end

--- Compute changed files & line stats produced inside a worktree since creation
---@param name string
---@return table[] files, integer total_add, integer total_del
function M.stats(name)
  local wt = M._worktrees[name]
  if not wt or not wt.base_cp or vim.fn.isdirectory(wt.path) ~= 1 then
    return {}, 0, 0
  end
  local diffs = checkpoint.diff_from_current(wt.base_cp)
  local total_add, total_del = 0, 0
  for _, d in ipairs(diffs) do
    local base_lines = checkpoint.get_file_lines(wt.base_cp, d.abs_path) or {}
    local cur_lines = vim.fn.filereadable(d.abs_path) == 1 and vim.fn.readfile(d.abs_path) or {}
    local old_str = #base_lines > 0 and (table.concat(base_lines, "\n") .. "\n") or ""
    local new_str = #cur_lines > 0 and (table.concat(cur_lines, "\n") .. "\n") or ""
    local ok_d, hunks = pcall(vim.diff, old_str, new_str, { result_type = "indices" })
    local add, del = 0, 0
    if ok_d and type(hunks) == "table" then
      for _, h in ipairs(hunks) do
        del = del + (h[2] or 0)
        add = add + (h[4] or 0)
      end
    end
    d.added = add
    d.deleted = del
    total_add = total_add + add
    total_del = total_del + del
  end
  return diffs, total_add, total_del
end

--- Build unified diff lines for all changes produced inside a worktree
---@param name string
---@return string[]
function M.diff_lines(name)
  local wt = M._worktrees[name]
  if not wt or not wt.base_cp then
    return { "(worktree not found)" }
  end
  local diffs = checkpoint.diff_from_current(wt.base_cp)
  if #diffs == 0 then
    return { "(no changes yet in worktree " .. wt.name .. ")" }
  end
  local out = {}
  for _, d in ipairs(diffs) do
    local base_lines = checkpoint.get_file_lines(wt.base_cp, d.abs_path) or {}
    local cur_lines = vim.fn.filereadable(d.abs_path) == 1 and vim.fn.readfile(d.abs_path) or {}
    local old_str = #base_lines > 0 and (table.concat(base_lines, "\n") .. "\n") or ""
    local new_str = #cur_lines > 0 and (table.concat(cur_lines, "\n") .. "\n") or ""
    table.insert(out, string.format("diff --worktree a/%s b/%s [%s]", d.rel_path, d.rel_path, d.status))
    table.insert(out, "--- a/" .. d.rel_path)
    table.insert(out, "+++ b/" .. d.rel_path)
    local ok_u, unified = pcall(vim.diff, old_str, new_str, { result_type = "unified" })
    if ok_u and type(unified) == "string" and unified ~= "" then
      for _, l in ipairs(vim.split(unified, "\n", { plain = true })) do
        table.insert(out, l)
      end
    end
    table.insert(out, "")
  end
  return out
end

--- Apply a winning worktree's changes into the main working tree (captures a rewindable checkpoint first!)
---@param name string
---@return boolean ok, table report
function M.apply(name)
  local report = { applied = {}, deleted = {}, errors = {} }
  local wt = M._worktrees[name]
  if not wt or not wt.base_cp then
    table.insert(report.errors, "Worktree not found: " .. tostring(name))
    return false, report
  end

  local diffs = checkpoint.diff_from_current(wt.base_cp)
  if #diffs == 0 then
    return true, report
  end

  -- Capture a rewindable pre-apply checkpoint in the main workspace
  review.begin_prompt_turn({ id = wt.session_id or wt.name, cwd = wt.root, adapter = wt.adapter }, "Apply Arena winner: " .. wt.name)

  for _, d in ipairs(diffs) do
    local dst = wt.root .. "/" .. d.rel_path
    if d.status == "D" then
      if vim.fn.filereadable(dst) == 1 then
        local ok_rm, err_rm = os.remove(dst)
        if ok_rm then
          table.insert(report.deleted, d.rel_path)
        else
          table.insert(report.errors, d.rel_path .. ": " .. tostring(err_rm))
        end
      end
    else
      local inf = io.open(d.abs_path, "rb")
      if inf then
        local data = inf:read("*all")
        inf:close()
        log.ensure_dir(dst)
        local outf, werr = io.open(dst, "wb")
        if outf then
          outf:write(data or "")
          outf:close()
          table.insert(report.applied, d.rel_path)
        else
          table.insert(report.errors, d.rel_path .. ": " .. tostring(werr))
        end
      else
        table.insert(report.errors, "Could not read " .. d.abs_path)
      end
    end
  end

  pcall(vim.cmd, "silent! checktime")
  review.refresh_prompt_changes(wt.root)
  local ok_in, inline = pcall(require, "super_harness.review.inline")
  if ok_in and inline.refresh_all then
    pcall(inline.refresh_all)
  end
  return #report.errors == 0, report
end

--- Remove an isolated worktree and kill its associated session
---@param name string
---@return boolean
function M.remove(name)
  local wt = M._worktrees[name]
  if not wt then
    return false
  end
  if wt.session_id and state.get(wt.session_id) then
    pcall(backends.kill, wt.session_id)
  end
  if wt.root and wt.path then
    log.system({ "git", "-C", wt.root, "worktree", "remove", "--force", wt.path }, { timeout = 5000 })
    if vim.fn.isdirectory(wt.path) == 1 then
      vim.fn.delete(wt.path, "rf")
    end
    log.system({ "git", "-C", wt.root, "worktree", "prune" }, { timeout = 3000 })
  end
  M._worktrees[name] = nil
  return true
end

--- Clean up all arena worktrees
---@return integer removed
function M.cleanup_all()
  local count = 0
  for name, _ in pairs(vim.deepcopy(M._worktrees)) do
    if M.remove(name) then
      count = count + 1
    end
  end
  return count
end

--- Spawn a parallel Arena race: multiple agents each running in their own isolated git worktree
---@param adapter_names string[]
---@param prompt string
---@param opts? { cwd?: string, layout?: string }
---@return table[] launched, string[] errors
function M.spawn_arena(adapter_names, prompt, opts)
  opts = opts or {}
  local launched = {}
  local errors = {}

  for idx, aname in ipairs(adapter_names or {}) do
    local adapter = adapters.get(aname, true)
    if not adapter or not adapters.is_installed(adapter) then
      table.insert(errors, "Adapter not installed: " .. tostring(aname))
    else
      local wt_name = string.format("arena-%s-%d", adapter.name, idx)
      local wt, werr = M.create(wt_name, opts.cwd)
      if not wt then
        table.insert(errors, tostring(werr))
      else
        local sess, serr = backends.spawn(adapter.name, {
          cwd = wt.path,
          name = wt_name,
          layout = opts.layout or "background",
        })
        if not sess then
          M.remove(wt.name)
          table.insert(errors, tostring(serr))
        else
          wt.session_id = sess.id
          wt.adapter = adapter
          wt.prompt = prompt or ""
          if prompt and vim.trim(prompt) ~= "" then
            vim.defer_fn(function()
              if state.get(sess.id) and sess.state ~= "exited" then
                backends.send(prompt, { id = sess.id, focus = false, record_history = (idx == 1) })
              end
            end, 400)
          end
          table.insert(launched, wt)
        end
      end
    end
  end
  return launched, errors
end

function M.close_diff()
  if M._diff_win and vim.api.nvim_win_is_valid(M._diff_win) then
    pcall(vim.api.nvim_win_close, M._diff_win, true)
  end
  M._diff_win = nil
  if M._diff_buf and vim.api.nvim_buf_is_valid(M._diff_buf) then
    pcall(vim.api.nvim_buf_delete, M._diff_buf, { force = true })
  end
  M._diff_buf = nil
end

function M.close()
  M.close_diff()
  if M._win and vim.api.nvim_win_is_valid(M._win) then
    pcall(vim.api.nvim_win_close, M._win, true)
  end
  M._win = nil
  if M._buf and vim.api.nvim_buf_is_valid(M._buf) then
    pcall(vim.api.nvim_buf_delete, M._buf, { force = true })
  end
  M._buf = nil
  M._line_map = {}
end

function M.show_diff(name)
  M.close_diff()
  local lines = M.diff_lines(name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "diff"
  vim.b[buf].super_harness_buf = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  M._diff_buf = buf

  local cols = vim.o.columns
  local rows = vim.o.lines - vim.o.cmdheight
  local w = math.max(56, math.min(120, math.floor(cols * 0.78)))
  local h = math.max(14, math.min(40, math.floor(rows * 0.74)))
  M._diff_win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = w,
    height = h,
    row = math.floor((rows - h) / 2),
    col = math.floor((cols - w) / 2),
    style = "minimal",
    border = (config.options.ui and config.options.ui.float and config.options.ui.float.border) or "rounded",
    title = " ⚔ Arena Diff: " .. tostring(name) .. " ",
    title_pos = "center",
    footer = " a Apply Winner | q/Esc Close ",
    footer_pos = "center",
  })
  local mopts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", M.close_diff, mopts)
  vim.keymap.set("n", "<Esc>", M.close_diff, mopts)
  vim.keymap.set("n", "a", function()
    M.close_diff()
    local ok, rep = M.apply(name)
    if ok then
      log.info(string.format("Applied Arena winner '%s' (%d applied, %d deleted)!", name, #rep.applied, #rep.deleted))
    else
      log.warn("Apply errors: " .. table.concat(rep.errors, "; "))
    end
  end, mopts)
end

function M.render()
  if not M._buf or not vim.api.nvim_buf_is_valid(M._buf) then
    return
  end
  local list = M.list()
  local lines = {}
  M._line_map = {}

  table.insert(lines, string.format("  ⚔  SuperHarness Worktree Arena (%d isolated workspace%s)", #list, #list == 1 and "" or "s"))
  table.insert(lines, "  " .. string.rep("═", 74))
  table.insert(lines, "")

  if #list == 0 then
    table.insert(lines, "  No active Arena worktrees. Press `n` to race installed agents in isolated worktrees.")
  else
    for _, wt in ipairs(list) do
      local sess = wt.session_id and state.get(wt.session_id) or nil
      local st = sess and sess.state or "idle"
      local files, add, del = M.stats(wt.name)
      table.insert(
        lines,
        string.format("  %-22s  [%-10s]  %2d file(s)  +%d -%d  %s", log.truncate(wt.name, 22), st, #files, add, del, log.truncate(wt.prompt or "", 24))
      )
      M._line_map[#lines] = wt
    end
  end

  table.insert(lines, "")
  table.insert(lines, "  " .. string.rep("─", 74))
  table.insert(lines, "  <CR>/d Diff | a Apply Winner | f Focus PTY | n New Race | x Remove | X Cleanup All | R Refresh | q Close")

  vim.bo[M._buf].modifiable = true
  vim.api.nvim_buf_set_lines(M._buf, 0, -1, false, lines)
  vim.bo[M._buf].modifiable = false
end

--- Open interactive Worktree Arena dashboard (or prompt to start a new race if empty)
function M.open_arena_ui()
  M.close()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "super_harness_arena"
  vim.b[buf].super_harness_buf = true
  M._buf = buf

  local cols = vim.o.columns
  local rows = vim.o.lines - vim.o.cmdheight
  local w = math.min(96, math.max(78, math.floor(cols * 0.76)))
  local h = math.min(28, math.max(14, math.floor(rows * 0.56)))
  M._win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = w,
    height = h,
    row = math.floor((rows - h) / 2),
    col = math.floor((cols - w) / 2),
    style = "minimal",
    border = (config.options.ui and config.options.ui.float and config.options.ui.float.border) or "rounded",
    title = " ⚔ SuperHarness Arena ",
    title_pos = "center",
  })
  vim.wo[M._win].cursorline = true
  M.render()

  local function current_wt()
    if not M._win or not vim.api.nvim_win_is_valid(M._win) then
      return nil
    end
    return M._line_map[vim.api.nvim_win_get_cursor(M._win)[1]]
  end

  local mopts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", M.close, mopts)
  vim.keymap.set("n", "<Esc>", M.close, mopts)
  vim.keymap.set("n", "R", M.render, mopts)
  vim.keymap.set("n", "<CR>", function()
    local wt = current_wt()
    if wt then M.show_diff(wt.name) end
  end, mopts)
  vim.keymap.set("n", "d", function()
    local wt = current_wt()
    if wt then M.show_diff(wt.name) end
  end, mopts)
  vim.keymap.set("n", "f", function()
    local wt = current_wt()
    if wt and wt.session_id then
      M.close()
      backends.show(wt.session_id)
    end
  end, mopts)
  vim.keymap.set("n", "a", function()
    local wt = current_wt()
    if wt then
      local ok, rep = M.apply(wt.name)
      if ok then
        log.info(string.format("Applied Arena winner '%s' (%d applied, %d deleted)!", wt.name, #rep.applied, #rep.deleted))
      else
        log.warn("Apply errors: " .. table.concat(rep.errors, "; "))
      end
      M.render()
    end
  end, mopts)
  vim.keymap.set("n", "x", function()
    local wt = current_wt()
    if wt then
      M.remove(wt.name)
      M.render()
    end
  end, mopts)
  vim.keymap.set("n", "X", function()
    local n = M.cleanup_all()
    log.info(string.format("Cleaned up %d Arena worktree(s).", n))
    M.render()
  end, mopts)
  vim.keymap.set("n", "n", function()
    M.close()
    local installed = adapters.detect_installed()
    local defaults = {}
    for i = 1, math.min(2, #installed) do
      table.insert(defaults, installed[i].name)
    end
    if #defaults == 0 then
      log.warn("No installed CLI agents found on $PATH.")
      return
    end
    vim.ui.input({ prompt = "Arena agents (comma-separated): ", default = table.concat(defaults, ",") }, function(agent_str)
      if not agent_str or vim.trim(agent_str) == "" then return end
      local picked = {}
      for a in agent_str:gmatch("[^,%s]+") do
        table.insert(picked, a)
      end
      vim.ui.input({ prompt = "Arena task prompt: " }, function(prompt)
        if not prompt or vim.trim(prompt) == "" then return end
        local launched, errs = M.spawn_arena(picked, prompt)
        log.info(string.format("Arena launched %d competitor(s) in isolated git worktrees!", #launched))
        if #errs > 0 then
          log.warn("Arena warnings: " .. table.concat(errs, "; "))
        end
        M.open_arena_ui()
      end)
    end)
  end, mopts)
end

return M
