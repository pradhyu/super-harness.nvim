local config = require("super_harness.config")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")
local review = require("super_harness.review")

local uv = vim.uv or vim.loop

local M = {}

M._ns_hunks = vim.api.nvim_create_namespace("super_harness_review_hunks")
M._ns_comments = vim.api.nvim_create_namespace("super_harness_review_comments")
M._preview_win = nil
M._preview_buf = nil
M._hl_ready = false
M._hl_augroup = nil
M._hunk_render_cache = {} -- bufnr -> { tick, gen, enabled }
M._has_comments_buf = {} -- bufnr -> boolean
M._async_timer = nil
M._pending_bufs = {}
M._pending_all = false

local function setup_highlights()
  if M._hl_ready then
    return
  end
  M._hl_ready = true
  vim.api.nvim_set_hl(0, "SuperHarnessHunkAdd", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessHunkChange", { link = "DiagnosticWarn", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessHunkDelete", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessHunkBadge", { link = "DiagnosticInfo", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessCommentSign", { link = "DiagnosticInfo", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessCommentVirt", { link = "DiagnosticVirtualTextInfo", default = true })
  if not M._hl_augroup then
    M._hl_augroup = vim.api.nvim_create_augroup("SuperHarnessInlineHl", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = M._hl_augroup,
      callback = function()
        M._hl_ready = false
        setup_highlights()
      end,
    })
  end
end

local function lines_to_diff_str(lines)
  if not lines or #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

local function slice(tbl, s, count)
  local out = {}
  if count <= 0 then
    return out
  end
  for i = s, s + count - 1 do
    table.insert(out, tbl[i] or "")
  end
  return out
end

--- Compute diff hunks between pre-turn baseline and the current buffer contents
---@param bufnr? integer
---@param opts? { force?: boolean }
---@return table[] hunks, string[] baseline_lines
function M.get_hunks(bufnr, opts)
  opts = opts or {}
  local buf = bufnr or vim.api.nvim_get_current_buf()
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not log.is_code_buffer(buf) then
    return {}, {}
  end

  local abs = vim.api.nvim_buf_get_name(buf)
  if abs == "" then
    return {}, {}
  end

  local turn = review.get_active_prompt_turn()
  local has_baseline_source = opts.force
    or (turn ~= nil)
    or (review.hunk_baselines[abs] ~= nil)
    or (review.snapshots[abs] ~= nil)
  if not has_baseline_source then
    return {}, {}
  end

  local rel = git.rel_path(abs, turn and (turn.root or turn.cwd) or nil)
  if not opts.force and (review.accepted[rel] == true or review.accepted[abs] == true) then
    return {}, {}
  end

  local baseline = review.get_baseline_lines(abs)
  local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ok_diff, indices = pcall(vim.diff, lines_to_diff_str(baseline), lines_to_diff_str(current), {
    result_type = "indices",
  })
  if not ok_diff or type(indices) ~= "table" or #indices == 0 then
    return {}, baseline
  end

  local hunks = {}
  for idx, h in ipairs(indices) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local kind = "change"
    if ca == 0 and cb > 0 then
      kind = "add"
    elseif cb == 0 and ca > 0 then
      kind = "delete"
    end
    table.insert(hunks, {
      index = idx,
      start_a = sa,
      count_a = ca,
      start_b = sb,
      count_b = cb,
      kind = kind,
      old_lines = slice(baseline, sa, ca),
      new_lines = slice(current, sb, cb),
    })
  end
  return hunks, baseline
end

--- Find the hunk overlapping a 1-indexed buffer line (defaults to current cursor line)
---@param bufnr? integer
---@param line? integer
---@return table|nil hunk, table[] all_hunks, string[] baseline
function M.find_hunk_at(bufnr, line)
  local buf = bufnr or vim.api.nvim_get_current_buf()
  local hunks, baseline = M.get_hunks(buf)
  if #hunks == 0 then
    return nil, hunks, baseline
  end
  local lnum = line
  if not lnum then
    local win = vim.fn.bufwinid(buf)
    if win ~= -1 and vim.api.nvim_win_is_valid(win) then
      lnum = vim.api.nvim_win_get_cursor(win)[1]
    else
      lnum = 1
    end
  end
  for _, h in ipairs(hunks) do
    if h.count_b == 0 then
      local anchor = math.max(1, h.start_b)
      if lnum == anchor or lnum == anchor + 1 then
        return h, hunks, baseline
      end
    else
      if lnum >= h.start_b and lnum <= (h.start_b + h.count_b - 1) then
        return h, hunks, baseline
      end
    end
  end
  return nil, hunks, baseline
end

--- Jump to next (+1) or previous (-1) agent-edited hunk in current buffer
---@param delta integer
---@param bufnr? integer
---@return table|nil hunk
function M.jump_hunk(delta, bufnr)
  local buf = bufnr or vim.api.nvim_get_current_buf()
  local hunks = M.get_hunks(buf)
  if #hunks == 0 then
    log.info("No pending agent hunks in current buffer.")
    return nil
  end
  local win = vim.fn.bufwinid(buf)
  if win == -1 or not vim.api.nvim_win_is_valid(win) then
    win = vim.api.nvim_get_current_win()
  end
  local cur_line = vim.api.nvim_win_get_cursor(win)[1]

  local target = nil
  if delta > 0 then
    for _, h in ipairs(hunks) do
      local anchor = math.max(1, h.start_b)
      if anchor > cur_line then
        target = h
        break
      end
    end
    target = target or hunks[1]
  else
    for i = #hunks, 1, -1 do
      local h = hunks[i]
      local anchor = math.max(1, h.start_b)
      if anchor < cur_line then
        target = h
        break
      end
    end
    target = target or hunks[#hunks]
  end

  local total_lines = math.max(1, vim.api.nvim_buf_line_count(buf))
  local dest = math.min(math.max(1, target.start_b), total_lines)
  pcall(vim.api.nvim_win_set_cursor, win, { dest, 0 })
  pcall(vim.cmd, "normal! zz")
  log.info(string.format("Hunk %d/%d (+%d -%d)", target.index, #hunks, target.count_b, target.count_a))
  return target
end

function M.next_hunk(bufnr)
  return M.jump_hunk(1, bufnr)
end

function M.prev_hunk(bufnr)
  return M.jump_hunk(-1, bufnr)
end

--- Revert ONLY the hunk under cursor (or at `line`) back to pre-turn baseline
---@param bufnr? integer
---@param line? integer
---@return boolean ok
function M.revert_hunk(bufnr, line)
  local buf = bufnr or vim.api.nvim_get_current_buf()
  local hunk = M.find_hunk_at(buf, line)
  if not hunk then
    log.info("No agent hunk at cursor.")
    return false
  end

  if hunk.count_b == 0 then
    -- Pure deletion after start_b: re-insert old_lines
    local insert_at = math.max(0, hunk.start_b)
    vim.api.nvim_buf_set_lines(buf, insert_at, insert_at, false, hunk.old_lines)
  else
    local s0 = math.max(0, hunk.start_b - 1)
    local e0 = s0 + hunk.count_b
    vim.api.nvim_buf_set_lines(buf, s0, e0, false, hunk.old_lines)
  end

  -- Persist reverted hunk to disk if file-backed
  local abs = vim.api.nvim_buf_get_name(buf)
  if abs ~= "" and vim.bo[buf].modifiable and not vim.bo[buf].readonly then
    pcall(vim.api.nvim_buf_call, buf, function()
      vim.cmd("silent! update")
    end)
  end

  M.refresh_hunks(buf)
  review.refresh_prompt_changes()
  log.info(string.format("Reverted hunk #%d (-%d / +%d lines)", hunk.index, hunk.count_b, hunk.count_a))
  return true
end

--- Accept ONLY the hunk under cursor (advances in-memory baseline for that hunk)
---@param bufnr? integer
---@param line? integer
---@return boolean ok
function M.accept_hunk(bufnr, line)
  local buf = bufnr or vim.api.nvim_get_current_buf()
  local hunk, all_hunks, baseline = M.find_hunk_at(buf, line)
  if not hunk then
    log.info("No agent hunk at cursor.")
    return false
  end

  local abs = vim.api.nvim_buf_get_name(buf)
  local updated = {}
  if hunk.count_a == 0 then
    -- Pure addition after start_a in baseline
    for i = 1, hunk.start_a do
      table.insert(updated, baseline[i])
    end
    for _, nl in ipairs(hunk.new_lines) do
      table.insert(updated, nl)
    end
    for i = hunk.start_a + 1, #baseline do
      table.insert(updated, baseline[i])
    end
  else
    for i = 1, hunk.start_a - 1 do
      table.insert(updated, baseline[i])
    end
    for _, nl in ipairs(hunk.new_lines) do
      table.insert(updated, nl)
    end
    for i = hunk.start_a + hunk.count_a, #baseline do
      table.insert(updated, baseline[i])
    end
  end

  review.hunk_baselines[abs] = updated
  review.bump_state_gen()
  if #all_hunks <= 1 then
    local turn = review.get_active_prompt_turn()
    local rel = git.rel_path(abs, turn and (turn.root or turn.cwd) or nil)
    review.accept_file(rel, false, { skip_refresh = true })
  end

  M._hunk_render_cache[buf] = nil
  M.refresh_hunks(buf)
  log.info(string.format("Accepted hunk #%d (%d remaining)", hunk.index, math.max(0, #all_hunks - 1)))
  return true
end

function M.close_preview()
  if M._preview_win and vim.api.nvim_win_is_valid(M._preview_win) then
    pcall(vim.api.nvim_win_close, M._preview_win, true)
  end
  M._preview_win = nil
  if M._preview_buf and vim.api.nvim_buf_is_valid(M._preview_buf) then
    pcall(vim.api.nvim_buf_delete, M._preview_buf, { force = true })
  end
  M._preview_buf = nil
end

--- Open a cursor-anchored floating diff preview of the agent hunk under cursor
---@param bufnr? integer
---@param line? integer
---@return integer|nil winid
function M.preview_hunk(bufnr, line)
  M.close_preview()
  local buf = bufnr or vim.api.nvim_get_current_buf()
  local hunk, all_hunks = M.find_hunk_at(buf, line)
  if not hunk then
    log.info("No agent hunk at cursor.")
    return nil
  end

  local diff_lines = {
    string.format("@@ -%d,%d +%d,%d @@ (Hunk %d/%d)", hunk.start_a, hunk.count_a, hunk.start_b, hunk.count_b, hunk.index, #all_hunks),
  }
  for _, l in ipairs(hunk.old_lines) do
    table.insert(diff_lines, "-" .. l)
  end
  for _, l in ipairs(hunk.new_lines) do
    table.insert(diff_lines, "+" .. l)
  end

  local pbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[pbuf].buftype = "nofile"
  vim.bo[pbuf].bufhidden = "wipe"
  vim.bo[pbuf].swapfile = false
  vim.bo[pbuf].filetype = "diff"
  vim.b[pbuf].super_harness_buf = true
  vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, diff_lines)
  vim.bo[pbuf].modifiable = false
  M._preview_buf = pbuf

  local max_w = 46
  for _, l in ipairs(diff_lines) do
    if #l + 4 > max_w then
      max_w = #l + 4
    end
  end
  local width = math.min(max_w, math.max(46, math.floor(vim.o.columns * 0.72)))
  local height = math.min(#diff_lines, math.max(4, math.floor(vim.o.lines * 0.45)))

  local pwin = vim.api.nvim_open_win(pbuf, true, {
    relative = "cursor",
    row = 1,
    col = 0,
    width = width,
    height = height,
    style = "minimal",
    border = (config.options.ui and config.options.ui.float and config.options.ui.float.border) or "rounded",
    title = string.format("  Hunk %d/%d ", hunk.index, #all_hunks),
    title_pos = "center",
    footer = " a Accept | r Revert | q/Esc Close ",
    footer_pos = "center",
  })
  M._preview_win = pwin

  local target_line = line or math.max(1, hunk.start_b)
  local map_opts = { buffer = pbuf, silent = true, nowait = true }
  vim.keymap.set("n", "q", M.close_preview, map_opts)
  vim.keymap.set("n", "<Esc>", M.close_preview, map_opts)
  vim.keymap.set("n", "a", function()
    M.close_preview()
    M.accept_hunk(buf, target_line)
  end, map_opts)
  vim.keymap.set("n", "r", function()
    M.close_preview()
    M.revert_hunk(buf, target_line)
  end, map_opts)

  return pwin
end

local function compute_hunks_from_baseline(buf, baseline)
  local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ok_diff, indices = pcall(vim.diff, lines_to_diff_str(baseline), lines_to_diff_str(current), {
    result_type = "indices",
  })
  if not ok_diff or type(indices) ~= "table" or #indices == 0 then
    return {}
  end
  local hunks = {}
  for idx, h in ipairs(indices) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local kind = "change"
    if ca == 0 and cb > 0 then
      kind = "add"
    elseif cb == 0 and ca > 0 then
      kind = "delete"
    end
    table.insert(hunks, {
      index = idx,
      start_a = sa,
      count_a = ca,
      start_b = sb,
      count_b = cb,
      kind = kind,
      old_lines = slice(baseline, sa, ca),
      new_lines = slice(current, sb, cb),
    })
  end
  return hunks
end

local function apply_hunk_extmarks(buf, hunks)
  vim.api.nvim_buf_clear_namespace(buf, M._ns_hunks, 0, -1)
  if #hunks == 0 then
    return
  end
  local total_lines = vim.api.nvim_buf_line_count(buf)
  local total_add, total_del = 0, 0
  for _, h in ipairs(hunks) do
    total_add = total_add + h.count_b
    total_del = total_del + h.count_a
    if h.kind == "delete" then
      local row0 = math.min(math.max(0, h.start_b - 1), math.max(0, total_lines - 1))
      pcall(vim.api.nvim_buf_set_extmark, buf, M._ns_hunks, row0, 0, {
        sign_text = "▁",
        sign_hl_group = "SuperHarnessHunkDelete",
        priority = 12,
      })
    else
      local hl = h.kind == "add" and "SuperHarnessHunkAdd" or "SuperHarnessHunkChange"
      for l = h.start_b, math.min(total_lines, h.start_b + h.count_b - 1) do
        pcall(vim.api.nvim_buf_set_extmark, buf, M._ns_hunks, l - 1, 0, {
          sign_text = "▎",
          sign_hl_group = hl,
          priority = 12,
        })
      end
    end
  end

  -- Subtle virtual text summary pill on the first hunk's line
  local first_row0 = math.min(math.max(0, hunks[1].start_b - 1), math.max(0, total_lines - 1))
  pcall(vim.api.nvim_buf_set_extmark, buf, M._ns_hunks, first_row0, 0, {
    virt_text = {
      {
        string.format("  󰚩 Agent: +%d -%d (%d hunk%s)", total_add, total_del, #hunks, #hunks == 1 and "" or "s"),
        "SuperHarnessHunkBadge",
      },
    },
    virt_text_pos = "eol",
    priority = 12,
  })
end

--- Render inline gutter signs & virtual summary pill for agent-edited hunks in a buffer
---@param bufnr? integer
function M.refresh_hunks(bufnr)
  local rcfg = config.options.review or {}
  local enabled = rcfg.inline_hunks ~= false
  local targets = bufnr and { bufnr } or vim.api.nvim_list_bufs()
  setup_highlights()
  local gen = review._state_gen or 0

  for _, buf in ipairs(targets) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      local tick = vim.api.nvim_buf_get_changedtick(buf)
      local prev = M._hunk_render_cache[buf]
      if not (prev and prev.tick == tick and prev.gen == gen and prev.enabled == enabled) then
        if enabled and log.is_code_buffer(buf) then
          local hunks = M.get_hunks(buf)
          apply_hunk_extmarks(buf, hunks)
        else
          vim.api.nvim_buf_clear_namespace(buf, M._ns_hunks, 0, -1)
        end
        M._hunk_render_cache[buf] = { tick = tick, gen = gen, enabled = enabled }
      end
    else
      M._hunk_render_cache[buf] = nil
    end
  end
end

local function refresh_single_buf_hunks_async(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    M._hunk_render_cache[buf] = nil
    return
  end
  local rcfg = config.options.review or {}
  local enabled = rcfg.inline_hunks ~= false
  local gen = review._state_gen or 0
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local prev = M._hunk_render_cache[buf]
  if prev and prev.tick == tick and prev.gen == gen and prev.enabled == enabled then
    return
  end
  if not enabled or not log.is_code_buffer(buf) then
    vim.api.nvim_buf_clear_namespace(buf, M._ns_hunks, 0, -1)
    M._hunk_render_cache[buf] = { tick = tick, gen = gen, enabled = enabled }
    return
  end

  local abs = vim.api.nvim_buf_get_name(buf)
  if abs == "" then
    vim.api.nvim_buf_clear_namespace(buf, M._ns_hunks, 0, -1)
    M._hunk_render_cache[buf] = { tick = tick, gen = gen, enabled = enabled }
    return
  end

  local turn = review.get_active_prompt_turn()
  local has_baseline_source = (turn ~= nil) or (review.hunk_baselines[abs] ~= nil) or (review.snapshots[abs] ~= nil)
  if not has_baseline_source then
    vim.api.nvim_buf_clear_namespace(buf, M._ns_hunks, 0, -1)
    M._hunk_render_cache[buf] = { tick = tick, gen = gen, enabled = enabled }
    return
  end

  local rel = git.rel_path(abs, turn and (turn.root or turn.cwd) or nil)
  if review.accepted[rel] == true or review.accepted[abs] == true then
    vim.api.nvim_buf_clear_namespace(buf, M._ns_hunks, 0, -1)
    M._hunk_render_cache[buf] = { tick = tick, gen = gen, enabled = enabled }
    return
  end

  setup_highlights()
  review.get_baseline_lines_async(abs, nil, nil, function(baseline)
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
      return
    end
    local cur_tick = vim.api.nvim_buf_get_changedtick(buf)
    local cur_gen = review._state_gen or 0
    local hunks = compute_hunks_from_baseline(buf, baseline or {})
    apply_hunk_extmarks(buf, hunks)
    M._hunk_render_cache[buf] = { tick = cur_tick, gen = cur_gen, enabled = enabled }
  end)
end

local function flush_async_refresh()
  local do_all = M._pending_all
  local bufs = M._pending_bufs
  M._pending_all = false
  M._pending_bufs = {}

  if do_all then
    -- Only refresh currently visible code buffers immediately; hidden buffers refresh on BufWinEnter
    local seen = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) then
        local b = vim.api.nvim_win_get_buf(win)
        if not seen[b] then
          seen[b] = true
          refresh_single_buf_hunks_async(b)
          M.refresh_comments(b)
        end
      end
    end
  else
    for b, _ in pairs(bufs) do
      if vim.api.nvim_buf_is_valid(b) then
        refresh_single_buf_hunks_async(b)
        M.refresh_comments(b)
      end
    end
  end
end

--- Debounced asynchronous hunk + comment refresh (never blocks UI thread with sync git calls)
---@param bufnr? integer
function M.refresh_buffer_async(bufnr)
  if bufnr then
    M._pending_bufs[bufnr] = true
  else
    M._pending_all = true
  end
  if not uv or not uv.new_timer then
    flush_async_refresh()
    return
  end
  if not M._async_timer then
    M._async_timer = uv.new_timer()
  end
  if M._async_timer then
    M._async_timer:stop()
    M._async_timer:start(80, 0, vim.schedule_wrap(flush_async_refresh))
  end
end

function M.refresh_all_async()
  M.refresh_buffer_async(nil)
end

--- Render inline extmark signs & virtual lines for queued PR-style review comments
---@param bufnr? integer
function M.refresh_comments(bufnr)
  local rcfg = config.options.review or {}
  local comments = review.list_comments()
  local targets = bufnr and { bufnr } or vim.api.nvim_list_bufs()

  if #comments == 0 then
    for _, buf in ipairs(targets) do
      if M._has_comments_buf[buf] then
        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_clear_namespace(buf, M._ns_comments, 0, -1)
        end
        M._has_comments_buf[buf] = nil
      end
    end
    return
  end

  setup_highlights()
  local icon = (config.options.ui and config.options.ui.icons and config.options.ui.icons.comment) or ""

  for _, buf in ipairs(targets) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      if M._has_comments_buf[buf] then
        vim.api.nvim_buf_clear_namespace(buf, M._ns_comments, 0, -1)
        M._has_comments_buf[buf] = nil
      end
      if rcfg.inline_comments ~= false and log.is_code_buffer(buf) then
        local abs = vim.api.nvim_buf_get_name(buf)
        if abs ~= "" then
          local total_lines = vim.api.nvim_buf_line_count(buf)
          local rendered = false
          for _, c in ipairs(comments) do
            if c.abs_path == abs then
              local s_row = math.min(math.max(1, c.start_line or 1), total_lines)
              local e_row = math.min(math.max(s_row, c.end_line or s_row), total_lines)
              pcall(vim.api.nvim_buf_set_extmark, buf, M._ns_comments, s_row - 1, 0, {
                sign_text = icon,
                sign_hl_group = "SuperHarnessCommentSign",
                priority = 20,
              })
              pcall(vim.api.nvim_buf_set_extmark, buf, M._ns_comments, e_row - 1, 0, {
                virt_lines = {
                  {
                    {
                      string.format("  %s Review #%d (L%d-L%d): %s", icon, c.id, s_row, e_row, c.comment),
                      "SuperHarnessCommentVirt",
                    },
                  },
                },
                priority = 20,
              })
              rendered = true
            end
          end
          if rendered then
            M._has_comments_buf[buf] = true
          end
        end
      end
    else
      M._has_comments_buf[buf] = nil
    end
  end
end

function M.refresh_buffer(bufnr)
  M.refresh_hunks(bufnr)
  M.refresh_comments(bufnr)
end

function M.refresh_all()
  M.refresh_hunks()
  M.refresh_comments()
end

function M.clear_all()
  M.close_preview()
  if M._async_timer then
    pcall(function()
      M._async_timer:stop()
      M._async_timer:close()
    end)
    M._async_timer = nil
  end
  M._pending_bufs = {}
  M._pending_all = false
  M._hunk_render_cache = {}
  M._has_comments_buf = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, M._ns_hunks, 0, -1)
      vim.api.nvim_buf_clear_namespace(buf, M._ns_comments, 0, -1)
    end
  end
end

return M
