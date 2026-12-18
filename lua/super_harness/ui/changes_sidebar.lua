local config = require("super_harness.config")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")
local review = require("super_harness.review")
local diffsplit = require("super_harness.review.diffsplit")
local sync = require("super_harness.sync")

local M = {}

M._buf = nil
M._win = nil
M._diff_buf = nil
M._diff_win = nil
M._line_map = {}
M._last_rendered_key = nil

--- Check if the Changes Sidebar window is currently open
---@return boolean
function M.is_open()
  return M._win ~= nil and vim.api.nvim_win_is_valid(M._win) and M._buf ~= nil and vim.api.nvim_buf_is_valid(M._buf)
end

--- Check if the reusable git diff preview window is currently open
---@return boolean
function M.is_diff_open()
  return M._diff_win ~= nil
    and vim.api.nvim_win_is_valid(M._diff_win)
    and M._diff_buf ~= nil
    and vim.api.nvim_buf_is_valid(M._diff_buf)
end

--- Close the reusable git diff preview window/buffer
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

--- Close the Changes Sidebar (and its diff preview)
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
  M._last_rendered_key = nil
end

--- Build unified git diff lines for a single changed file (never opens the file as a buffer)
---@param file_entry table
---@return string[]
function M.get_file_git_diff(file_entry)
  if not file_entry or not file_entry.abs_path then
    return { "(no file selected)" }
  end

  local abs_path = file_entry.abs_path
  local root = git.git_root(abs_path) or git.git_root()
  local rel_path = file_entry.rel_path or (root and git.rel_path(abs_path, root)) or abs_path

  if root then
    -- Fast path for untracked files: skip wasted `git diff` / `git diff --cached` calls
    if file_entry.status == "??" and vim.fn.filereadable(abs_path) == 1 then
      local ok_r, raw_lines = pcall(vim.fn.readfile, abs_path)
      if ok_r and type(raw_lines) == "table" then
        local out_lines = {
          "diff --git a/" .. rel_path .. " b/" .. rel_path,
          "new file",
          "--- /dev/null",
          "+++ b/" .. rel_path,
          string.format("@@ -0,0 +1,%d @@", #raw_lines),
        }
        for _, l in ipairs(raw_lines) do
          table.insert(out_lines, "+" .. l)
        end
        return out_lines
      end
    end

    -- 1. Unstaged working-tree diff
    local out, code = log.system({ "git", "-C", root, "diff", "--no-color", "--", rel_path })
    if code == 0 and out and vim.trim(out) ~= "" then
      return vim.split(out, "\n", { plain = true })
    end

    -- 2. Staged diff (if file was staged)
    local staged, scode = log.system({ "git", "-C", root, "diff", "--cached", "--no-color", "--", rel_path })
    if scode == 0 and staged and vim.trim(staged) ~= "" then
      return vim.split(staged, "\n", { plain = true })
    end

    -- 3. Untracked / brand new file: unified diff against /dev/null
    if vim.fn.filereadable(abs_path) == 1 then
      local no_idx = log.system({ "git", "-C", root, "diff", "--no-color", "--no-index", "--", "/dev/null", abs_path })
      if no_idx and vim.trim(no_idx) ~= "" then
        return vim.split(no_idx, "\n", { plain = true })
      end
    end
  end

  -- 4. Non-git fallback using vim.diff against baseline snapshot
  local baseline = file_entry.baseline_lines or review.get_baseline_lines(abs_path)
  local current = vim.fn.filereadable(abs_path) == 1 and vim.fn.readfile(abs_path) or {}
  local old_str = (#baseline > 0) and (table.concat(baseline, "\n") .. "\n") or ""
  local new_str = (#current > 0) and (table.concat(current, "\n") .. "\n") or ""
  local ok_diff, unified = pcall(vim.diff, old_str, new_str, { result_type = "unified" })
  if ok_diff and type(unified) == "string" and vim.trim(unified) ~= "" then
    local lines = {
      "--- a/" .. rel_path,
      "+++ b/" .. rel_path,
    }
    for _, l in ipairs(vim.split(unified, "\n", { plain = true })) do
      table.insert(lines, l)
    end
    return lines
  end

  return { "(no git diff available for " .. rel_path .. ")" }
end

--- Show the git diff for a changed file in a single reusable scratch float (no buffer spam)
---@param file_entry table
---@return integer|nil winid
function M.show_git_diff(file_entry)
  if not file_entry or not file_entry.abs_path then
    return nil
  end

  local diff_lines = M.get_file_git_diff(file_entry)
  local rel = file_entry.rel_path or file_entry.abs_path

  -- Reuse the single scratch diff buffer so clicking many files never accumulates buffers
  if not M._diff_buf or not vim.api.nvim_buf_is_valid(M._diff_buf) then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "diff"
    vim.b[buf].super_harness_buf = true
    M._diff_buf = buf
  end

  vim.bo[M._diff_buf].modifiable = true
  vim.api.nvim_buf_set_lines(M._diff_buf, 0, -1, false, diff_lines)
  vim.bo[M._diff_buf].modifiable = false

  local title = "  git diff: " .. log.truncate(rel, 60) .. " "
  local cols = vim.o.columns
  local total_lines = vim.o.lines - vim.o.cmdheight
  local width = math.max(50, math.min(120, math.floor(cols * 0.72)))
  local height = math.max(12, math.min(40, math.floor(total_lines * 0.72)))

  if M._diff_win and vim.api.nvim_win_is_valid(M._diff_win) then
    pcall(vim.api.nvim_win_set_config, M._diff_win, {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((total_lines - height) / 2),
      col = math.floor((cols - width) / 2),
      title = title,
      title_pos = "center",
    })
    pcall(vim.api.nvim_win_set_buf, M._diff_win, M._diff_buf)
    pcall(vim.api.nvim_set_current_win, M._diff_win)
    pcall(vim.api.nvim_win_set_cursor, M._diff_win, { 1, 0 })
  else
    M._diff_win = vim.api.nvim_open_win(M._diff_buf, true, {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((total_lines - height) / 2),
      col = math.floor((cols - width) / 2),
      style = "minimal",
      border = (config.options.ui and config.options.ui.float and config.options.ui.float.border) or "rounded",
      title = title,
      title_pos = "center",
    })
    vim.wo[M._diff_win].wrap = false
    vim.wo[M._diff_win].cursorline = true
    vim.wo[M._diff_win].number = true
  end

  local function exit_visual_and(fn)
    return function()
      local mode = vim.api.nvim_get_mode().mode
      local m1 = mode:sub(1, 1)
      if m1 == "v" or m1 == "V" or m1 == "\22" or m1 == "s" or m1 == "S" or m1 == "\19" then
        local esc = vim.api.nvim_replace_termcodes("<C-\\><C-n>", true, false, true)
        vim.api.nvim_feedkeys(esc, "nx", false)
      end
      fn()
    end
  end

  local map_opts = { buffer = M._diff_buf, silent = true }
  vim.keymap.set({ "n", "v" }, "q", exit_visual_and(M.close_diff), vim.tbl_extend("force", map_opts, { nowait = true }))
  vim.keymap.set("n", "<Esc>", M.close_diff, map_opts)
  vim.keymap.set("n", "e", function()
    M.close_diff()
    sync.open_file(file_entry.abs_path)
  end, map_opts)
  vim.keymap.set("n", "D", function()
    M.close_diff()
    diffsplit.open_file_diff(file_entry)
  end, map_opts)

  return M._diff_win
end

--- Render tracked prompt file changes (or workspace git changes) into the sidebar buffer
function M.render()
  if not M._buf or not vim.api.nvim_buf_is_valid(M._buf) then
    return
  end

  local cfg = (config.options.ui and config.options.ui.changes_sidebar) or {}
  local width = math.max(24, cfg.width or 34)
  local turns = review.get_prompt_turns()
  local show_all = cfg.show_all_turns ~= false

  local total_files = 0
  local seen = {}
  for _, t in ipairs(turns) do
    for _, f in ipairs(t.files or {}) do
      if not seen[f.rel_path] then
        seen[f.rel_path] = true
        total_files = total_files + 1
      end
    end
  end

  local workspace_files = {}
  if #turns == 0 then
    workspace_files = review.get_changed_files()
    total_files = #workspace_files
  end

  local lines = {}
  M._line_map = {}

  table.insert(lines, string.format("  Changed Files (%d)", total_files))
  table.insert(lines, " " .. string.rep("─", math.max(16, width - 2)))

  if #turns == 0 then
    if #workspace_files == 0 then
      table.insert(lines, "")
      table.insert(lines, " (no changed files)")
    else
      table.insert(lines, "")
      for _, f in ipairs(workspace_files) do
        local check = f.accepted and "✓" or " "
        local stats = string.format("+%d -%d", f.added or 0, f.deleted or 0)
        local max_name = math.max(10, width - #stats - 10)
        local short_path = log.truncate(f.rel_path, max_name)
        table.insert(lines, string.format(" [%s] %-2s %s %s", check, f.status or "M", short_path, stats))
        M._line_map[#lines] = { kind = "file", data = f }
      end
    end
  else
    local start_idx = #turns
    local end_idx = show_all and 1 or #turns
    for idx = start_idx, end_idx, -1 do
      local t = turns[idx]
      local files = t.files or {}
      local fold_icon = t.collapsed and "▸" or "▾"
      table.insert(lines, "")
      table.insert(lines, string.format(" %s Prompt #%d (%d)", fold_icon, t.id, #files))
      M._line_map[#lines] = { kind = "turn", turn = t }

      local preview = log.truncate((t.prompt or ""):gsub("%s+", " "), math.max(14, width - 4))
      if preview ~= "" then
        table.insert(lines, string.format('   "%s"', preview))
        M._line_map[#lines] = { kind = "turn", turn = t }
      end

      if not t.collapsed then
        if #files == 0 then
          table.insert(lines, "   (no file changes yet)")
        else
          for _, f in ipairs(files) do
            local check = f.accepted and "✓" or " "
            local stats = string.format("+%d -%d", f.added or 0, f.deleted or 0)
            local max_name = math.max(10, width - #stats - 10)
            local short_path = log.truncate(f.rel_path, max_name)
            table.insert(lines, string.format(" [%s] %-2s %s %s", check, f.status or "M", short_path, stats))
            M._line_map[#lines] = { kind = "file", data = f, turn = t }
          end
        end
      end
    end
  end

  table.insert(lines, "")
  table.insert(lines, " " .. string.rep("─", math.max(16, width - 2)))
  table.insert(lines, " Click/<CR> Diff | e Open")
  table.insert(lines, " a Accept | r Revert | U Rewind")
  table.insert(lines, " D Split  | za Fold")
  table.insert(lines, " R Refresh | q Close")

  local rendered_key = table.concat(lines, "\n")
  if rendered_key == M._last_rendered_key then
    return
  end
  M._last_rendered_key = rendered_key

  vim.bo[M._buf].modifiable = true
  vim.api.nvim_buf_set_lines(M._buf, 0, -1, false, lines)
  vim.bo[M._buf].modifiable = false
end

--- Find a safe non-floating window to split from
---@return integer|nil
local function find_non_floating_win()
  local cur = vim.api.nvim_get_current_win()
  local ok_cfg, cur_cfg = pcall(vim.api.nvim_win_get_config, cur)
  if ok_cfg and (not cur_cfg.relative or cur_cfg.relative == "") then
    return cur
  end
  local code_win = sync.get_code_win()
  if code_win and vim.api.nvim_win_is_valid(code_win) then
    return code_win
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local ok, cfg = pcall(vim.api.nvim_win_get_config, w)
    if ok and (not cfg.relative or cfg.relative == "") then
      return w
    end
  end
  return nil
end

--- Open the Changes Sidebar on the side of the editor
---@param opts? { focus?: boolean, position?: string, width?: integer }
---@return integer|nil winid
function M.open(opts)
  opts = opts or {}
  if M.is_open() then
    M.render()
    if opts.focus ~= false then
      pcall(vim.api.nvim_set_current_win, M._win)
    end
    return M._win
  end

  local prev_win = vim.api.nvim_get_current_win()
  local prev_mode = vim.fn.mode()
  local cfg = (config.options.ui and config.options.ui.changes_sidebar) or {}
  local pos = opts.position or cfg.position or "left"
  local width = math.max(24, opts.width or cfg.width or 34)

  local anchor = find_non_floating_win()
  if anchor and anchor ~= prev_win then
    pcall(vim.api.nvim_set_current_win, anchor)
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "super_harness_changes"
  vim.b[buf].super_harness_buf = true
  M._buf = buf

  local side = pos == "right" and "botright" or "topleft"
  vim.cmd(side .. " " .. width .. "vsplit")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  M._win = win

  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true
  vim.wo[win].winfixwidth = true
  pcall(function()
    vim.wo[win].winfixbuf = true
  end)

  M.render()

  local function entry_at(row)
    return M._line_map[row]
  end

  local function current_entry()
    if not M._win or not vim.api.nvim_win_is_valid(M._win) then
      return nil
    end
    local row = vim.api.nvim_win_get_cursor(M._win)[1]
    return entry_at(row)
  end

  local map_opts = { buffer = buf, silent = true }
  vim.keymap.set({ "n", "v" }, "q", function()
    local mode = vim.api.nvim_get_mode().mode
    local m1 = mode:sub(1, 1)
    if m1 == "v" or m1 == "V" or m1 == "\22" or m1 == "s" or m1 == "S" or m1 == "\19" then
      local esc = vim.api.nvim_replace_termcodes("<C-\\><C-n>", true, false, true)
      vim.api.nvim_feedkeys(esc, "nx", false)
    end
    M.close()
  end, vim.tbl_extend("force", map_opts, { nowait = true }))
  vim.keymap.set("n", "R", function()
    review.refresh_prompt_changes()
    M.render()
  end, map_opts)

  local function toggle_fold(e)
    e = e or current_entry()
    if e and e.turn then
      e.turn.collapsed = not e.turn.collapsed
      M.render()
    end
  end
  vim.keymap.set("n", "za", function()
    toggle_fold()
  end, map_opts)
  vim.keymap.set("n", "<Tab>", function()
    toggle_fold()
  end, map_opts)

  local function activate_entry(e)
    e = e or current_entry()
    if not e then
      return
    end
    if e.kind == "turn" then
      toggle_fold(e)
    elseif e.kind == "file" and e.data then
      M.show_git_diff(e.data)
    end
  end

  vim.keymap.set("n", "<CR>", function()
    activate_entry()
  end, map_opts)
  vim.keymap.set("n", "d", function()
    activate_entry()
  end, map_opts)

  -- Single mouse click on a file row shows its git diff; clicking a turn header folds/unfolds it
  vim.keymap.set("n", "<LeftMouse>", function()
    local pos_info = vim.fn.getmousepos()
    if pos_info and pos_info.winid == M._win and pos_info.line and pos_info.line > 0 then
      pcall(vim.api.nvim_set_current_win, M._win)
      local line_count = vim.api.nvim_buf_line_count(buf)
      local target_line = math.min(pos_info.line, line_count)
      pcall(vim.api.nvim_win_set_cursor, M._win, { target_line, 0 })
      activate_entry(entry_at(target_line))
    end
  end, map_opts)

  -- Explicit 'e' opens the file in the code window for editing
  vim.keymap.set("n", "e", function()
    local e = current_entry()
    if e and e.kind == "file" and e.data and e.data.abs_path then
      sync.open_file(e.data.abs_path)
    end
  end, map_opts)

  -- Uppercase 'D' opens full side-by-side diffsplit if desired
  vim.keymap.set("n", "D", function()
    local e = current_entry()
    if e and e.kind == "file" and e.data then
      diffsplit.open_file_diff(e.data)
    end
  end, map_opts)

  vim.keymap.set("n", "a", function()
    local e = current_entry()
    if e and e.kind == "file" and e.data then
      review.accept_file(e.data.rel_path)
      e.data.accepted = true
      M.render()
    end
  end, map_opts)

  vim.keymap.set("n", "r", function()
    local e = current_entry()
    if e and e.kind == "file" and e.data then
      local ok, err = review.revert_file(e.data.abs_path, nil, e.turn and e.turn.id or nil)
      if ok then
        log.info("Reverted " .. e.data.rel_path)
      else
        log.warn(err or "Revert failed")
      end
      review.refresh_prompt_changes()
      M.render()
    end
  end, map_opts)

  vim.keymap.set("n", "U", function()
    local e = current_entry()
    local turn_id = e and e.turn and e.turn.id or nil
    local ok, report, turn = review.rewind_turn(turn_id)
    if ok then
      log.info(string.format(
        "Rewound Prompt #%d (%d restored, %d deleted)",
        turn and turn.id or 0,
        #(report.restored or {}),
        #(report.deleted or {})
      ))
    else
      log.warn((report.errors and report.errors[1]) or "No checkpoint to rewind")
    end
    M.render()
  end, map_opts)

  vim.keymap.set("n", "?", function()
    require("super_harness.ui.cheatsheet").open()
  end, map_opts)

  vim.keymap.set("n", "s", function()
    local ok_sh, sh = pcall(require, "super_harness")
    if ok_sh and sh.send_context then
      sh.send_context("changes")
    end
  end, map_opts)

  -- Restore focus if opened passively (auto_open during prompt/file edits)
  if opts.focus == false and prev_win and vim.api.nvim_win_is_valid(prev_win) then
    pcall(vim.api.nvim_set_current_win, prev_win)
    if prev_mode == "t" or prev_mode == "i" then
      pcall(vim.cmd, "startinsert")
    end
  end

  return win
end

--- Toggle the Changes Sidebar open or closed
---@param opts? table
---@return boolean is_now_open
function M.toggle(opts)
  if M.is_open() then
    M.close()
    return false
  end
  review.refresh_prompt_changes()
  M.open(opts)
  return M.is_open()
end

--- Refresh tracked prompt changes and update/auto-open the sidebar when enabled
---@param cwd? string
function M.sync_update(cwd)
  local cfg = (config.options.ui and config.options.ui.changes_sidebar) or {}
  local is_open = M.is_open()
  local should_auto_open = cfg.enabled == true and cfg.auto_open ~= false
  -- Short-circuit completely when sidebar is closed AND disabled (avoids wasted git status/diff & SHA-256 hashing!)
  if not is_open and not should_auto_open then
    return
  end

  local turn = review.get_active_prompt_turn()
  if not turn then
    if is_open then
      M.render()
    end
    return
  end

  local files = review.refresh_prompt_changes(cwd or turn.cwd)

  if M.is_open() then
    M.render()
  elseif should_auto_open and (#files > 0 or #review.get_prompt_turns() > 0) then
    M.open({ focus = false })
  end
end

--- Non-blocking async variant used by FS watchers, BufWritePost, SuperHarnessIdle, and backends.send
---@param cwd? string
function M.sync_update_async(cwd)
  local cfg = (config.options.ui and config.options.ui.changes_sidebar) or {}
  local is_open = M.is_open()
  local should_auto_open = cfg.enabled == true and cfg.auto_open ~= false
  if not is_open and not should_auto_open then
    return
  end

  local turn = review.get_active_prompt_turn()
  if not turn then
    if is_open then
      M.render()
    end
    return
  end

  review.refresh_prompt_changes_async(cwd or turn.cwd, function(files)
    if M.is_open() then
      M.render()
    elseif should_auto_open and (#files > 0 or #review.get_prompt_turns() > 0) then
      M.open({ focus = false })
    end
  end)
end

return M
