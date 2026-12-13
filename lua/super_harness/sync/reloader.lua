local config = require("super_harness.config")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")

local uv = vim.uv or vim.loop

local M = {}

M._last_flush_time = nil
M._last_check_ms = 0
M._in_check = false
M._notified_conflicts = {}
M._conflict_tab = nil

--- Pre-prompt auto-flush: safely save modified file-backed buffers before agent runs
---@return integer saved_count
function M.flush_modified()
  if not config.options.sync.auto_save_on_send then
    return 0
  end
  local saved = 0
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and log.is_code_buffer(buf) and vim.bo[buf].modified then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and vim.bo[buf].modifiable and not vim.bo[buf].readonly then
        local ok = pcall(vim.api.nvim_buf_call, buf, function()
          vim.cmd("silent! update")
        end)
        if ok then
          saved = saved + 1
        end
      end
    end
  end
  M._last_flush_time = os.time()
  return saved
end

--- Open a side-by-side conflict resolution diff (unsaved buffer vs new disk file),
--- reusing a single conflict tab and guarding against autocmd recursion.
---@param bufnr integer
function M.open_conflict_diff(bufnr)
  local path = vim.api.nvim_buf_get_name(bufnr)
  if path == "" or vim.fn.filereadable(path) ~= 1 then
    return
  end
  local disk_lines = vim.fn.readfile(path)
  local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local ft = vim.bo[bufnr].filetype

  -- Close any previous SuperHarness conflict tab so conflict resolution never accumulates tabs
  if M._conflict_tab and vim.api.nvim_tabpage_is_valid(M._conflict_tab) then
    if #vim.api.nvim_list_tabpages() > 1 then
      local cur_tab = vim.api.nvim_get_current_tabpage()
      pcall(vim.api.nvim_set_current_tabpage, M._conflict_tab)
      pcall(vim.cmd, "noautocmd tabclose")
      if vim.api.nvim_tabpage_is_valid(cur_tab) then
        pcall(vim.api.nvim_set_current_tabpage, cur_tab)
      end
    end
  end
  M._conflict_tab = nil

  local prev_in_check = M._in_check
  M._in_check = true
  pcall(function()
    vim.cmd("noautocmd tabnew")
    M._conflict_tab = vim.api.nvim_get_current_tabpage()
    local left = vim.api.nvim_get_current_buf()
    vim.bo[left].buftype = "nofile"
    vim.bo[left].bufhidden = "wipe"
    vim.bo[left].swapfile = false
    vim.bo[left].buflisted = false
    vim.bo[left].filetype = ft
    vim.b[left].super_harness_buf = true
    vim.api.nvim_buf_set_lines(left, 0, -1, false, buf_lines)
    pcall(vim.api.nvim_buf_set_name, left, "super_harness://unsaved/" .. git.rel_path(path))

    vim.cmd("noautocmd vsplit")
    local right = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(0, right)
    vim.bo[right].buftype = "nofile"
    vim.bo[right].bufhidden = "wipe"
    vim.bo[right].swapfile = false
    vim.bo[right].buflisted = false
    vim.bo[right].filetype = ft
    vim.b[right].super_harness_buf = true
    vim.api.nvim_buf_set_lines(right, 0, -1, false, disk_lines)
    pcall(vim.api.nvim_buf_set_name, right, "super_harness://disk/" .. git.rel_path(path))

    vim.cmd("windo diffthis")
  end)
  M._in_check = prev_in_check
end

--- Safely reload unmodified buffers while preserving cursor/view/folds, and guard unsaved conflicts
---@param opts? { throttled?: boolean, force?: boolean }
function M.check_and_reload(opts)
  if not config.options.sync.silent_autoread or M._in_check then
    return
  end
  local now = (uv and uv.now and uv.now()) or (os.time() * 1000)
  if opts and opts.throttled and not opts.force and (now - M._last_check_ms) < 350 then
    return
  end
  M._last_check_ms = now
  M._in_check = true

  local ok_run, err_run = pcall(function()
    -- Save views & changedtick of visible code windows so we only winrestview windows that actually reloaded
    local saved_views = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local b = vim.api.nvim_win_get_buf(win)
      if log.is_code_buffer(b) then
        local ok, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
        if ok and view then
          saved_views[win] = { view = view, buf = b, tick = vim.api.nvim_buf_get_changedtick(b) }
        end
      end
    end

    -- Check for unsaved conflicts before checktime (once per buffer+mtime to avoid recursive tab/buffer spam)
    if M._last_flush_time then
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and log.is_code_buffer(buf) and vim.bo[buf].modified then
          local path = vim.api.nvim_buf_get_name(buf)
          if path ~= "" then
            local mtime = nil
            if uv and uv.fs_stat then
              local st = uv.fs_stat(path)
              if st and st.type == "file" and st.mtime then
                mtime = st.mtime.sec
              end
            elseif vim.fn.filereadable(path) == 1 then
              mtime = vim.fn.getftime(path)
            end
            if mtime and mtime > M._last_flush_time and M._notified_conflicts[buf] ~= mtime then
              M._notified_conflicts[buf] = mtime
              local rel = git.rel_path(path)
              local action = config.options.sync.conflict_action or "diff"
              log.warn("Buffer Sync Shield: '" .. rel .. "' changed on disk while buffer has unsaved edits.")
              if action == "diff" then
                M.open_conflict_diff(buf)
              end
            end
          end
        end
      end
    end

    pcall(vim.cmd, "silent! checktime")

    -- Restore cursor & fold views ONLY for windows whose buffer actually reloaded
    for win, entry in pairs(saved_views) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(entry.buf) then
        if vim.api.nvim_buf_get_changedtick(entry.buf) ~= entry.tick then
          pcall(vim.api.nvim_win_call, win, function()
            vim.fn.winrestview(entry.view)
          end)
        end
      end
    end
  end)

  M._in_check = false
  if not ok_run then
    log.debug("check_and_reload error: " .. tostring(err_run))
  end
end

return M
