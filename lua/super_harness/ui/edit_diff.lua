local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")

local M = {}

M._active = nil
M._results = {}
M._seq = 0
M._hl_ready = false
M._inline_ns = vim.api.nvim_create_namespace("super_harness_edit_diff_inline")
M._augroup = vim.api.nvim_create_augroup("SuperHarnessEditDiff", { clear = true })

local function setup_highlights()
  if M._hl_ready then
    return
  end
  M._hl_ready = true
  vim.api.nvim_set_hl(0, "SuperHarnessDiffTitle", { link = "DiagnosticWarn", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessDiffAccept", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessDiffDeny", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessDiffInlineAdd", { link = "DiffAdd", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessDiffInlineDel", { link = "DiffDelete", default = true })
  vim.api.nvim_set_hl(0, "SuperHarnessDiffInlineHeader", { link = "DiagnosticInfo", default = true })
end

local function escape_sl(s)
  return tostring(s or ""):gsub("%%", "%%%%")
end

local function next_diff_id()
  M._seq = M._seq + 1
  return string.format("diff_%d_%d", os.time(), M._seq)
end

--- Split text into lines preserving blank interior lines (stripping single trailing newline)
---@param text string|string[]|nil
---@return string[]
local function to_lines(text)
  if type(text) == "table" then
    return vim.deepcopy(text)
  end
  if type(text) ~= "string" or text == "" then
    return {}
  end
  local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  if normalized:sub(-1) == "\n" then
    normalized = normalized:sub(1, -2)
  end
  return vim.split(normalized, "\n", { plain = true })
end

--- Read current file lines from a loaded Neovim buffer (including unsaved edits) or disk
---@param abs_path string|nil
---@return string[] lines, boolean exists
local function read_original_lines(abs_path)
  if not abs_path or abs_path == "" then
    return {}, false
  end
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == abs_path then
      return vim.api.nvim_buf_get_lines(b, 0, -1, false), true
    end
  end
  if vim.fn.filereadable(abs_path) == 1 then
    return vim.fn.readfile(abs_path), true
  end
  return {}, false
end

--- Resolve a file token extracted from TUI output to an absolute path
---@param candidate string|nil
---@param cwd? string
---@return string|nil abs_path, boolean exists
local function resolve_file_path(candidate, cwd)
  if not candidate or candidate == "" then
    return nil, false
  end
  local cleaned = vim.trim(candidate):gsub("^[`\"'(%[<@*]+", ""):gsub("[`\"')%]>.,;:*?]+$", "")
  cleaned = cleaned:gsub("^[ab]/", "")
  if cleaned == "" or cleaned == "/dev/null" then
    return nil, false
  end

  local roots = {}
  if cwd and cwd ~= "" then
    table.insert(roots, cwd)
  end
  local nvim_cwd = vim.fn.getcwd()
  if nvim_cwd and nvim_cwd ~= "" and nvim_cwd ~= cwd then
    table.insert(roots, nvim_cwd)
  end

  -- 1. Direct or root-relative existing file
  local tries = { cleaned }
  if cleaned:sub(1, 1) ~= "/" then
    for _, r in ipairs(roots) do
      table.insert(tries, r .. "/" .. cleaned)
    end
  end
  for _, p in ipairs(tries) do
    if vim.fn.filereadable(p) == 1 then
      return vim.fn.fnamemodify(p, ":p"), true
    end
  end

  -- 2. Match against open loaded code buffers (handles basename-only prompts like "edit to window.lua?")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) and log.is_code_buffer(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        if name == cleaned or vim.fn.fnamemodify(name, ":t") == cleaned or name:sub(-#cleaned - 1) == ("/" .. cleaned) then
          return name, true
        end
      end
    end
  end

  -- 3. Check tracked originating ref_file
  local ref = state.get_ref_file({ include_disabled = true })
  if ref and ref.path and ref.path ~= "" then
    if ref.filename == cleaned or ref.rel_path == cleaned or ref.path == cleaned then
      return ref.path, vim.fn.filereadable(ref.path) == 1
    end
  end

  -- 4. If it looks like a valid new file path (has a file extension or directory separator)
  if cleaned:find("/", 1, true) or cleaned:match("%.[%w_]+$") then
    if cleaned:sub(1, 1) == "/" then
      return cleaned, false
    end
    local base = roots[1] or nvim_cwd
    return vim.fn.fnamemodify(base .. "/" .. cleaned, ":p"), false
  end

  return nil, false
end

--- Classify interactive approval prompt options into accept / always / deny indices
---@param prompt table|nil
---@return { accept_idx: integer|nil, always_idx: integer|nil, deny_idx: integer|nil }
function M.classify_options(prompt)
  local res = { accept_idx = nil, always_idx = nil, deny_idx = nil }
  if not prompt or type(prompt.options) ~= "table" or #prompt.options == 0 then
    return res
  end

  for i, opt in ipairs(prompt.options) do
    local lower = tostring(opt.label or ""):lower()
    local is_always = lower:find("always", 1, true) ~= nil
      or lower:find("allow all", 1, true) ~= nil
      or lower:find("auto%-accept") ~= nil
      or lower:find("don't ask", 1, true) ~= nil
      or lower:find("for this session", 1, true) ~= nil
      or lower:find("all edits", 1, true) ~= nil

    local is_deny = lower:match("^no[%s%.,%!%:;]") ~= nil
      or lower == "no"
      or lower:find("deny", 1, true) ~= nil
      or lower:find("reject", 1, true) ~= nil
      or lower:find("cancel", 1, true) ~= nil
      or lower:find("decline", 1, true) ~= nil
      or lower:find("skip", 1, true) ~= nil

    local is_accept = not is_always
      and not is_deny
      and (
        lower:match("^yes") ~= nil
        or lower:find("allow once", 1, true) ~= nil
        or lower:find("allow", 1, true) ~= nil
        or lower:find("approve", 1, true) ~= nil
        or lower:find("accept", 1, true) ~= nil
        or lower:find("apply", 1, true) ~= nil
        or lower:find("continue", 1, true) ~= nil
      )

    if is_always and not res.always_idx then
      res.always_idx = i
    elseif is_deny and not res.deny_idx then
      res.deny_idx = i
    elseif is_accept and not res.accept_idx then
      res.accept_idx = i
    end
  end

  if not res.accept_idx and #prompt.options >= 1 and res.deny_idx ~= 1 then
    res.accept_idx = 1
  end
  if not res.deny_idx and #prompt.options >= 2 then
    for i = #prompt.options, 1, -1 do
      if i ~= res.accept_idx and i ~= res.always_idx and not prompt.options[i].is_other then
        res.deny_idx = i
        break
      end
    end
  end

  return res
end

--- Parse unified diff or numbered TUI diff lines into structured hunks
---@param raw_lines string[]
---@return table[] hunks
local function parse_diff_hunks(raw_lines)
  local hunks = {}

  -- Pass 1: Standard unified diff hunks (@@ -a,b +c,d @@)
  local i = 1
  while i <= #raw_lines do
    local line = raw_lines[i] or ""
    local old_start = line:match("^%s*@@%s*%-(%d+)[^@]*@@")
    if old_start then
      local hunk = {
        old_start = tonumber(old_start),
        ops = {},
        has_change = false,
      }
      i = i + 1
      while i <= #raw_lines do
        local l = raw_lines[i] or ""
        if l:match("^%s*@@%s*%-") or l:match("^diff %-%-git") then
          break
        end
        local ch = l:sub(1, 1)
        if ch == "+" and l:sub(1, 3) ~= "+++" then
          table.insert(hunk.ops, { kind = "+", text = l:sub(2) })
          hunk.has_change = true
        elseif ch == "-" and l:sub(1, 3) ~= "---" then
          table.insert(hunk.ops, { kind = "-", text = l:sub(2) })
          hunk.has_change = true
        elseif ch == " " then
          table.insert(hunk.ops, { kind = " ", text = l:sub(2) })
        elseif l == "\\ No newline at end of file" then
          -- ignore marker
        else
          break
        end
        i = i + 1
      end
      if hunk.has_change then
        table.insert(hunks, hunk)
      end
    else
      i = i + 1
    end
  end

  if #hunks > 0 then
    return hunks
  end

  -- Pass 2: Numbered TUI diff lines (Claude Code / Antigravity / Codex style):
  -- e.g. "  12   local x = 1", "  13 - local y = 2", "  13 + local y = 3"
  local cur_hunk = nil
  local function flush_cur()
    if cur_hunk and cur_hunk.has_change then
      table.insert(hunks, cur_hunk)
    end
    cur_hunk = nil
  end

  for _, raw in ipairs(raw_lines) do
    -- Strip optional box-drawing vertical borders
    local l = (raw or ""):gsub("^%s*[│┃║▏]%s?", ""):gsub("%s?[│┃║▕]%s*$", "")
    local lnum_str, sign, content = l:match("^%s*(%d+)%s+([%+%-])%s?(.*)$")
    if not lnum_str then
      -- Also handle "12   context line" (number followed by 2+ spaces, when already inside or starting a diff block)
      local ctx_num, ctx_text = l:match("^%s*(%d+)%s%s+(.*)$")
      if ctx_num and ctx_text and not ctx_text:match("^%d+[%.%)]%s") then
        local ln = tonumber(ctx_num)
        if not cur_hunk then
          cur_hunk = { old_start = ln, last_num = ln, ops = {}, has_change = false }
        elseif cur_hunk.last_num and math.abs(ln - cur_hunk.last_num) > 2 then
          flush_cur()
          cur_hunk = { old_start = ln, last_num = ln, ops = {}, has_change = false }
        else
          cur_hunk.last_num = ln
        end
        table.insert(cur_hunk.ops, { kind = " ", text = ctx_text, lnum = ln })
      else
        -- Stop current hunk on non-diff lines (like prompt questions or borders)
        if cur_hunk and cur_hunk.has_change then
          flush_cur()
        else
          cur_hunk = nil
        end
      end
    else
      local ln = tonumber(lnum_str)
      if not cur_hunk then
        cur_hunk = { old_start = ln, last_num = ln, ops = {}, has_change = false }
      elseif cur_hunk.last_num and math.abs(ln - cur_hunk.last_num) > 3 then
        flush_cur()
        cur_hunk = { old_start = ln, last_num = ln, ops = {}, has_change = false }
      else
        cur_hunk.last_num = ln
      end
      table.insert(cur_hunk.ops, { kind = sign, text = content or "", lnum = ln })
      cur_hunk.has_change = true
    end
  end
  flush_cur()

  return hunks
end

--- Apply parsed diff hunks onto original file lines in memory to construct proposed file lines
---@param orig_lines string[]
---@param hunks table[]
---@return string[]|nil proposed_lines, boolean applied_any
function M.apply_hunks(orig_lines, hunks)
  if not hunks or #hunks == 0 then
    return nil, false
  end

  local out = vim.deepcopy(orig_lines or {})
  local applied_any = false
  local line_offset = 0

  for _, hunk in ipairs(hunks) do
    local old_seq = {}
    local new_seq = {}
    for _, op in ipairs(hunk.ops) do
      if op.kind == " " then
        table.insert(old_seq, op.text)
        table.insert(new_seq, op.text)
      elseif op.kind == "-" then
        table.insert(old_seq, op.text)
      elseif op.kind == "+" then
        table.insert(new_seq, op.text)
      end
    end

    local target_idx = nil
    local hint = math.max(1, (hunk.old_start or 1) + line_offset)

    local function matches_at(start_idx, exact)
      if start_idx < 1 or (start_idx + #old_seq - 1) > #out then
        return false
      end
      for k = 1, #old_seq do
        local a = out[start_idx + k - 1] or ""
        local b = old_seq[k] or ""
        if exact then
          if a ~= b then
            return false
          end
        else
          if vim.trim(a) ~= vim.trim(b) then
            return false
          end
        end
      end
      return true
    end

    if #old_seq == 0 then
      -- Pure addition (e.g. new file or insert at hint)
      target_idx = math.max(1, math.min(hint, #out + 1))
    else
      -- Search outward from hint (exact first, then whitespace-trimmed fallback)
      for _, exact in ipairs({ true, false }) do
        if matches_at(hint, exact) then
          target_idx = hint
          break
        end
        local max_delta = math.max(hint, #out - hint + 1)
        for d = 1, max_delta do
          if matches_at(hint - d, exact) then
            target_idx = hint - d
            break
          end
          if matches_at(hint + d, exact) then
            target_idx = hint + d
            break
          end
        end
        if target_idx then
          break
        end
      end
    end

    if target_idx then
      local rebuilt = {}
      for idx = 1, target_idx - 1 do
        table.insert(rebuilt, out[idx])
      end
      for _, nl in ipairs(new_seq) do
        table.insert(rebuilt, nl)
      end
      for idx = target_idx + #old_seq, #out do
        table.insert(rebuilt, out[idx])
      end
      out = rebuilt
      line_offset = line_offset + (#new_seq - #old_seq)
      applied_any = true
    end
  end

  if not applied_any then
    return nil, false
  end
  return out, true
end

--- Inspect rendered TUI screen + parsed approval prompt to detect a pending file-edit approval
---@param screen_text string
---@param cwd? string
---@param prompt? table
---@return table|nil edit_info
function M.parse_tui_edit(screen_text, cwd, prompt)
  local raw = tostring(screen_text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  if raw == "" then
    return nil
  end
  local lines = vim.split(raw, "\n", { plain = true })

  local file_token = nil
  local has_edit_intent = false

  -- Scan from top to bottom, keeping the most recent file edit header/question
  for _, line in ipairs(lines) do
    local clean = vim.trim(line):gsub("^%s*[│┃║▏●⏺•▸▶❯]+%s*", ""):gsub("%s*[│┃║▕]+%s*$", "")
    local lower = clean:lower()

    -- Tool headers: Edit(path), Update(path), Write(path), Create(path), Patch(path)
    local tool_path = clean:match("^[Ee]dit%(([^%)%s]+)%)")
      or clean:match("^[Uu]pdate%(([^%)%s]+)%)")
      or clean:match("^[Ww]rite%(([^%)%s]+)%)")
      or clean:match("^[Cc]reate%(([^%)%s]+)%)")
      or clean:match("^[Pp]atch%(([^%)%s]+)%)")
      or clean:match("edit_file%(([^%)%s]+)%)")
      or clean:match("write_to_file%(([^%)%s]+)%)")
      or clean:match("replace_file_content%(([^%)%s]+)%)")
    if tool_path and tool_path ~= "" then
      file_token = tool_path
      has_edit_intent = true
    end

    -- Unified diff headers: +++ b/path/to/file
    local diff_path = clean:match("^%+%+%+%s+[ab]/(.+)$") or clean:match("^%+%+%+%s+([^%s]+)$")
    if diff_path and diff_path ~= "" and diff_path ~= "/dev/null" then
      file_token = diff_path
      has_edit_intent = true
    end

    -- Natural-language edit approval prompts
    local q_path = clean:match("[Ee]dit%s+to%s+([^%s%?]+)")
      or clean:match("[Ww]rite%s+to%s+([^%s%?]+)")
      or clean:match("[Cc]reate%s+file%s+([^%s%?]+)")
      or clean:match("[Cc]reate%s+([^%s%?]+%.%w+)%??")
      or clean:match("[Aa]pply%s+changes%s+to%s+([^%s%?]+)")
      or clean:match("[Uu]pdate%s+([^%s%?]+%.%w+)%??")
    if q_path and q_path ~= "" then
      has_edit_intent = true
      if not file_token then
        file_token = q_path
      end
    end

    if lower:find("make this edit", 1, true)
      or lower:find("apply this edit", 1, true)
      or lower:find("overwrite file", 1, true)
      or lower:find("create this file", 1, true)
    then
      has_edit_intent = true
    end
  end

  if not has_edit_intent or not file_token then
    return nil
  end

  local abs_path, exists = resolve_file_path(file_token, cwd)
  if not abs_path then
    log.trace("edit_diff", string.format("Could not resolve file token %q", tostring(file_token)))
    return nil
  end

  local hunks = parse_diff_hunks(lines)
  if #hunks == 0 then
    log.trace("edit_diff", string.format("Detected edit intent for `%s` but parsed 0 diff hunks", abs_path))
    return nil
  end

  local orig_lines = read_original_lines(abs_path)
  local proposed_lines, applied = M.apply_hunks(orig_lines, hunks)
  if not applied or not proposed_lines then
    log.trace("edit_diff", string.format("Failed to apply %d hunk(s) onto `%s`", #hunks, abs_path))
    return nil
  end

  log.trace("edit_diff", string.format("Parsed pending edit for `%s` (%d hunk(s))", abs_path, #hunks))

  local classes = M.classify_options(prompt)
  return {
    file_path = abs_path,
    rel_path = git.rel_path(abs_path, cwd),
    filename = vim.fn.fnamemodify(abs_path, ":t"),
    is_new_file = not exists,
    orig_lines = orig_lines,
    proposed_lines = proposed_lines,
    hunks = hunks,
    accept_idx = classes.accept_idx,
    always_idx = classes.always_idx,
    deny_idx = classes.deny_idx,
  }
end

function M.is_open()
  local act = M._active
  if not act or act.resolved then
    return false
  end
  if act.layout == "inline" then
    return act.inline_win ~= nil
      and vim.api.nvim_win_is_valid(act.inline_win)
      and act.inline_buf ~= nil
      and vim.api.nvim_buf_is_valid(act.inline_buf)
  end
  local left_ok = act.left_win and vim.api.nvim_win_is_valid(act.left_win)
  local right_ok = act.right_win and vim.api.nvim_win_is_valid(act.right_win)
  return left_ok or right_ok
end

function M.get_active()
  return M.is_open() and M._active or nil
end

local function restore_inline_ui(act)
  if act.inline_buf and vim.api.nvim_buf_is_valid(act.inline_buf) then
    pcall(vim.api.nvim_buf_clear_namespace, act.inline_buf, M._inline_ns, 0, -1)
    for _, key in ipairs(act.inline_keys or {}) do
      pcall(vim.keymap.del, "n", key, { buffer = act.inline_buf })
    end
    for _, saved in ipairs(act.saved_keymaps or {}) do
      pcall(vim.fn.mapset, "n", false, saved)
    end
    pcall(vim.api.nvim_buf_del_user_command, act.inline_buf, "DiffAccept")
    pcall(vim.api.nvim_buf_del_user_command, act.inline_buf, "DiffDeny")
    if act.inline_scratch then
      pcall(vim.api.nvim_buf_delete, act.inline_buf, { force = true })
    end
  end
  if act.inline_win and vim.api.nvim_win_is_valid(act.inline_win) and act.prev_winbar ~= nil then
    pcall(function()
      vim.wo[act.inline_win].winbar = act.prev_winbar
    end)
  end
end

--- Close the active edit diff view cleanly without disturbing the user's original layout
---@param opts? { dismiss?: boolean, silent?: boolean, preserve_resolution?: boolean }
---@return boolean
function M.close(opts)
  opts = opts or {}
  local act = M._active
  if not act then
    return false
  end
  M._active = nil

  -- If dismissed before an explicit accept/deny, resolve MCP waiters cleanly so they never hang
  if not act.resolved and not opts.preserve_resolution then
    act.resolved = true
    act.decision = "cancel"
    if act.mode == "mcp" then
      M._results[act.id] = {
        resolved = true,
        accepted = false,
        decision = "cancel",
        file = act.file_path,
      }
    end
    if opts.dismiss and act.sess and act.prompt and act.prompt.sig then
      act.sess._last_prompt_sig = act.prompt.sig
    end
    if act.on_resolve then
      pcall(act.on_resolve, {
        accepted = false,
        decision = "cancel",
        file = act.file_path,
      })
    end
  end

  if act.layout == "inline" then
    restore_inline_ui(act)
  else
    -- Close diff tabpage or split windows
    if act.tabpage and vim.api.nvim_tabpage_is_valid(act.tabpage) and #vim.api.nvim_list_tabpages() > 1 then
      local tabnr = vim.api.nvim_tabpage_get_number(act.tabpage)
      pcall(vim.cmd, tabnr .. "tabclose")
    else
      for _, w in ipairs({ act.right_win, act.left_win }) do
        if w and vim.api.nvim_win_is_valid(w) then
          pcall(vim.api.nvim_win_close, w, true)
        end
      end
    end

    for _, b in ipairs({ act.left_buf, act.right_buf }) do
      if b and vim.api.nvim_buf_is_valid(b) then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      end
    end
  end

  if act.prev_tab and vim.api.nvim_tabpage_is_valid(act.prev_tab) then
    pcall(vim.api.nvim_set_current_tabpage, act.prev_tab)
  end
  if act.prev_win and vim.api.nvim_win_is_valid(act.prev_win) then
    pcall(vim.api.nvim_set_current_win, act.prev_win)
  end

  return true
end

local function dispatch_tui_choice(act, choice_idx, fallback_send)
  local sess = act.sess
  local prompt = act.prompt
  if not sess or not prompt then
    return
  end

  if prompt.sig then
    sess._last_prompt_sig = prompt.sig
  end
  if sess.state == "awaiting_input" then
    sess.state = "thinking"
  end
  if sess._last_notify then
    sess._last_notify["attention"] = nil
  end

  local ok_ap, approval = pcall(require, "super_harness.ui.approval")
  if not ok_ap then
    return
  end

  local action
  if choice_idx and prompt.options and prompt.options[choice_idx] then
    if prompt.kind == "confirm" then
      action = { type = "confirm", idx = choice_idx, send = prompt.options[choice_idx].send or fallback_send }
    else
      action = { type = "select", idx = choice_idx }
    end
  elseif fallback_send then
    action = { type = "confirm", send = fallback_send }
  else
    action = { type = "cancel" }
  end

  local steps = approval.build_keystrokes(prompt, action)
  if act.on_submit then
    act.on_submit(action, steps)
  else
    approval._send_steps(sess, steps)
  end
end

--- Resolve the active edit diff with "accept", "always", or "deny"
---@param decision "accept"|"always"|"deny"
---@return boolean
function M.resolve(decision)
  local act = M._active
  if not act or act.resolved then
    return false
  end

  local final_contents = nil
  if act.right_buf and vim.api.nvim_buf_is_valid(act.right_buf) then
    final_contents = table.concat(vim.api.nvim_buf_get_lines(act.right_buf, 0, -1, false), "\n")
  elseif act.proposed_lines then
    final_contents = table.concat(act.proposed_lines, "\n")
  end

  act.resolved = true
  act.decision = decision
  act.final_contents = final_contents

  local accepted = (decision == "accept" or decision == "always")
  local result = {
    resolved = true,
    accepted = accepted,
    decision = decision,
    file = act.file_path,
    rel_path = act.rel_path,
    contents = final_contents,
  }

  if act.mode == "mcp" then
    M._results[act.id] = result
  end

  M.close({ silent = true })

  if act.mode == "tui_approval" then
    if decision == "always" then
      dispatch_tui_choice(act, act.always_idx or act.accept_idx or 1, "y\r")
    elseif decision == "accept" then
      dispatch_tui_choice(act, act.accept_idx or 1, "y\r")
    else
      dispatch_tui_choice(act, act.deny_idx, "n\r")
    end
  end

  if act.on_resolve then
    pcall(act.on_resolve, result)
  end

  local verb = decision == "always" and "Allowed all edits"
    or (accepted and "Accepted edit" or "Denied edit")
  log.info(string.format("%s: %s", verb, act.rel_path or act.filename or "file"))
  return true
end

function M.accept()
  return M.resolve("accept")
end

function M.accept_always()
  local act = M._active
  if not act or act.resolved then
    return false
  end
  if act.always_idx then
    return M.resolve("always")
  end
  return M.resolve("accept")
end

function M.deny()
  return M.resolve("deny")
end

--- Poll the resolution status of an MCP diff request
---@param diff_id string
---@return table
function M.poll_result(diff_id)
  if M._results[diff_id] then
    local res = M._results[diff_id]
    M._results[diff_id] = nil
    return res
  end
  if M._active and M._active.id == diff_id and M.is_open() then
    return { resolved = false, pending = true, diff_id = diff_id }
  end
  return { resolved = true, accepted = false, decision = "cancel", diff_id = diff_id }
end

--- Switch the currently open edit diff between "inline" (in-buffer virtual preview) and "tab" (side-by-side)
---@param target_layout? "inline"|"tab"|"split"
---@return table|nil
function M.switch_layout(target_layout)
  local act = M._active
  if not act or act.resolved then
    return nil
  end
  local next_layout = target_layout or (act.layout == "inline" and "tab" or "inline")
  local proposed = act.proposed_lines
  if act.right_buf and vim.api.nvim_buf_is_valid(act.right_buf) then
    proposed = vim.api.nvim_buf_get_lines(act.right_buf, 0, -1, false)
  end
  local reopen_opts = {
    id = act.id,
    mode = act.mode,
    file_path = act.file_path,
    rel_path = act.rel_path,
    filename = act.filename,
    is_new_file = act.is_new_file,
    orig_lines = act.orig_lines,
    proposed_lines = proposed,
    editable = act.editable,
    sess = act.sess,
    prompt = act.prompt,
    accept_idx = act.accept_idx,
    always_idx = act.always_idx,
    deny_idx = act.deny_idx,
    on_submit = act.on_submit,
    on_resolve = act.on_resolve,
    layout = next_layout,
  }
  M.close({ silent = true, preserve_resolution = true })
  return M.open(reopen_opts)
end

local function open_inline_preview(opts, ctx)
  local orig_lines = ctx.orig_lines
  local proposed_lines = ctx.proposed_lines
  local file_path = ctx.file_path
  local rel_path = ctx.rel_path
  local filename = ctx.filename

  local sync = require("super_harness.sync")
  local target_win = sync.get_code_win() or ctx.prev_win
  local inline_buf = nil
  local inline_scratch = false

  if file_path ~= "" and not opts.is_new_file then
    if target_win and vim.api.nvim_win_is_valid(target_win) then
      pcall(vim.api.nvim_set_current_win, target_win)
    end
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == file_path then
        inline_buf = b
        break
      end
    end
    if inline_buf then
      pcall(vim.api.nvim_win_set_buf, vim.api.nvim_get_current_win(), inline_buf)
    elseif vim.fn.filereadable(file_path) == 1 then
      pcall(vim.cmd, "edit " .. vim.fn.fnameescape(file_path))
      inline_buf = vim.api.nvim_get_current_buf()
    end
  end

  if not inline_buf or not vim.api.nvim_buf_is_valid(inline_buf) then
    inline_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[inline_buf].buftype = "nofile"
    vim.bo[inline_buf].bufhidden = "wipe"
    vim.bo[inline_buf].swapfile = false
    vim.b[inline_buf].super_harness_buf = true
    vim.api.nvim_buf_set_lines(inline_buf, 0, -1, false, #orig_lines > 0 and orig_lines or { "" })
    if ctx.ft and ctx.ft ~= "" then
      vim.bo[inline_buf].filetype = ctx.ft
    end
    if target_win and vim.api.nvim_win_is_valid(target_win) then
      pcall(vim.api.nvim_set_current_win, target_win)
    end
    pcall(vim.api.nvim_win_set_buf, vim.api.nvim_get_current_win(), inline_buf)
    inline_scratch = true
  end

  local inline_win = vim.api.nvim_get_current_win()
  local prev_winbar = vim.wo[inline_win].winbar
  local buf_lines = vim.api.nvim_buf_get_lines(inline_buf, 0, -1, false)
  local orig_str = table.concat(buf_lines, "\n") .. "\n"
  local prop_str = table.concat(proposed_lines, "\n") .. "\n"

  local ok_d, raw_hunks = pcall(vim.diff, orig_str, prop_str, { result_type = "indices" })
  local diff_hunks = (ok_d and type(raw_hunks) == "table") and raw_hunks or {}

  vim.api.nvim_buf_clear_namespace(inline_buf, M._inline_ns, 0, -1)
  local added_total, deleted_total = 0, 0
  local hunk_rows = {}
  local max_line = math.max(1, #buf_lines)

  for _, h in ipairs(diff_hunks) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    deleted_total = deleted_total + ca
    added_total = added_total + cb
    local anchor_1 = math.max(1, math.min(sa > 0 and sa or 1, max_line))
    table.insert(hunk_rows, anchor_1)

    for k = 0, ca - 1 do
      local r0 = math.max(0, math.min(sa + k - 1, max_line - 1))
      pcall(vim.api.nvim_buf_set_extmark, inline_buf, M._inline_ns, r0, 0, {
        line_hl_group = "SuperHarnessDiffInlineDel",
        sign_text = "-",
        sign_hl_group = "SuperHarnessDiffDeny",
      })
    end

    if cb > 0 then
      local vlines = {}
      for k = 0, cb - 1 do
        local text = proposed_lines[sb + k] or ""
        table.insert(vlines, { { "+ " .. text, "SuperHarnessDiffInlineAdd" } })
      end
      local after_row0
      local virt_above = false
      if sa == 0 then
        after_row0 = 0
        virt_above = true
      elseif ca > 0 then
        after_row0 = math.max(0, math.min(sa + ca - 2, max_line - 1))
      else
        after_row0 = math.max(0, math.min(sa - 1, max_line - 1))
      end
      pcall(vim.api.nvim_buf_set_extmark, inline_buf, M._inline_ns, after_row0, 0, {
        virt_lines = vlines,
        virt_lines_above = virt_above,
      })
    end
  end

  if #hunk_rows > 0 then
    pcall(vim.api.nvim_win_set_cursor, inline_win, { hunk_rows[1], 0 })
    pcall(vim.cmd, "normal! zz")
  end

  local km = config.options.keymaps or {}
  local acc_key = km.accept_diff or "<leader>aY"
  local den_key = km.deny_diff or "<leader>aN"
  local always_seg = opts.always_idx and " │ A Always" or ""
  pcall(function()
    vim.wo[inline_win].winbar = string.format(
      "%%#SuperHarnessDiffTitle# PROPOSED [%s] (+%d -%d)  │  %%#SuperHarnessDiffAccept# a/%s Accept%s  │  %%#SuperHarnessDiffDeny# d/%s Deny  │  %%#Comment# ]c/[c Hunk │ S Split │ q Close",
      escape_sl(filename),
      added_total,
      deleted_total,
      escape_sl(acc_key),
      escape_sl(always_seg),
      escape_sl(den_key)
    )
  end)

  local inline_keys = { "a", "y", "A", "d", "n", "r", "S", "]c", "[c", "q", "<Esc>" }
  local saved_keymaps = {}
  for _, key in ipairs(inline_keys) do
    local existing = vim.fn.maparg(key, "n", false, true)
    if type(existing) == "table" and existing.buffer == 1 and existing.lhs then
      table.insert(saved_keymaps, existing)
    end
  end

  local act = {
    id = ctx.diff_id,
    mode = opts.mode or "tui_approval",
    layout = "inline",
    file_path = file_path,
    rel_path = rel_path,
    filename = filename,
    is_new_file = opts.is_new_file == true,
    orig_lines = orig_lines,
    proposed_lines = proposed_lines,
    hunk_rows = hunk_rows,
    sess = opts.sess,
    prompt = opts.prompt,
    accept_idx = opts.accept_idx,
    always_idx = opts.always_idx,
    deny_idx = opts.deny_idx,
    on_submit = opts.on_submit,
    on_resolve = opts.on_resolve,
    prev_tab = ctx.prev_tab,
    prev_win = ctx.prev_win,
    prev_winbar = prev_winbar,
    inline_win = inline_win,
    inline_buf = inline_buf,
    inline_scratch = inline_scratch,
    inline_keys = inline_keys,
    saved_keymaps = saved_keymaps,
    editable = opts.editable == true,
    resolved = false,
    decision = nil,
  }
  M._active = act

  local bopts = { buffer = inline_buf, silent = true, nowait = true }
  vim.api.nvim_buf_create_user_command(inline_buf, "DiffAccept", function() M.accept() end, { desc = "Accept proposed edit" })
  vim.api.nvim_buf_create_user_command(inline_buf, "DiffDeny", function() M.deny() end, { desc = "Deny proposed edit" })
  vim.keymap.set("n", "a", function() M.accept() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Accept proposed edit" }))
  vim.keymap.set("n", "y", function() M.accept() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Accept proposed edit" }))
  vim.keymap.set("n", "A", function() M.accept_always() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Always allow edits" }))
  vim.keymap.set("n", "d", function() M.deny() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Deny proposed edit" }))
  vim.keymap.set("n", "n", function() M.deny() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Deny proposed edit" }))
  vim.keymap.set("n", "r", function() M.deny() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Reject proposed edit" }))
  vim.keymap.set("n", "S", function() M.switch_layout("tab") end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Switch to side-by-side tab diff" }))
  vim.keymap.set("n", "q", function() M.close({ dismiss = true }) end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Close inline edit diff" }))
  vim.keymap.set("n", "<Esc>", function() M.close({ dismiss = true }) end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Close inline edit diff" }))

  local function jump_hunk(dir)
    if #hunk_rows == 0 or not vim.api.nvim_win_is_valid(inline_win) then
      return
    end
    local cur = vim.api.nvim_win_get_cursor(inline_win)[1]
    if dir > 0 then
      for _, r in ipairs(hunk_rows) do
        if r > cur then
          pcall(vim.api.nvim_win_set_cursor, inline_win, { r, 0 })
          pcall(vim.cmd, "normal! zz")
          return
        end
      end
      pcall(vim.api.nvim_win_set_cursor, inline_win, { hunk_rows[1], 0 })
    else
      for i = #hunk_rows, 1, -1 do
        if hunk_rows[i] < cur then
          pcall(vim.api.nvim_win_set_cursor, inline_win, { hunk_rows[i], 0 })
          pcall(vim.cmd, "normal! zz")
          return
        end
      end
      pcall(vim.api.nvim_win_set_cursor, inline_win, { hunk_rows[#hunk_rows], 0 })
    end
    pcall(vim.cmd, "normal! zz")
  end
  vim.keymap.set("n", "]c", function() jump_hunk(1) end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Next proposed hunk" }))
  vim.keymap.set("n", "[c", function() jump_hunk(-1) end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Previous proposed hunk" }))

  return act
end

--- Open a native Neovim edit diff (side-by-side tab/split or in-buffer inline virtual preview)
---@param opts table
---@return table|nil active_diff
function M.open(opts)
  opts = opts or {}
  setup_highlights()

  -- Leave terminal/insert mode so diff keymaps (a/y/A/d/n/q) work immediately
  local mode = vim.api.nvim_get_mode().mode
  local m1 = mode and mode:sub(1, 1) or ""
  if m1 == "t" or m1 == "i" or m1 == "R" then
    pcall(vim.cmd, "stopinsert")
  end

  M.close({ silent = true })

  local prev_tab = vim.api.nvim_get_current_tabpage()
  local prev_win = vim.api.nvim_get_current_win()

  local file_path = opts.file_path or ""
  local rel_path = opts.rel_path or (file_path ~= "" and git.rel_path(file_path, opts.cwd) or "[Edit]")
  local filename = opts.filename or (file_path ~= "" and vim.fn.fnamemodify(file_path, ":t") or rel_path)
  local orig_lines = opts.orig_lines or select(1, read_original_lines(file_path))
  local proposed_lines = to_lines(opts.proposed_lines or opts.new_contents or {})
  local editable = opts.editable == true
  local diff_id = opts.id or next_diff_id()

  local ft = opts.filetype
  if (not ft or ft == "") and file_path ~= "" and vim.filetype and vim.filetype.match then
    ft = vim.filetype.match({ filename = file_path })
  end

  local layout = opts.layout or ((config.options.review and config.options.review.edit_diff) or {}).layout or "tab"
  if layout == "inline" then
    return open_inline_preview(opts, {
      prev_tab = prev_tab,
      prev_win = prev_win,
      file_path = file_path,
      rel_path = rel_path,
      filename = filename,
      orig_lines = orig_lines,
      proposed_lines = proposed_lines,
      diff_id = diff_id,
      ft = ft,
    })
  end

  local tabpage = nil
  if layout == "tab" then
    vim.cmd("tabnew")
    tabpage = vim.api.nvim_get_current_tabpage()
  else
    vim.cmd("vsplit")
  end

  local left_win = vim.api.nvim_get_current_win()
  local left_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[left_buf].buftype = "nofile"
  vim.bo[left_buf].bufhidden = "wipe"
  vim.bo[left_buf].swapfile = false
  vim.b[left_buf].super_harness_buf = true
  vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, orig_lines)
  pcall(vim.api.nvim_buf_set_name, left_buf, string.format("super_harness://original/%s#%s", rel_path, diff_id))
  if ft and ft ~= "" then
    vim.bo[left_buf].filetype = ft
  end
  vim.bo[left_buf].modifiable = false
  vim.api.nvim_win_set_buf(left_win, left_buf)

  vim.cmd("rightbelow vsplit")
  local right_win = vim.api.nvim_get_current_win()
  local right_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[right_buf].buftype = "nofile"
  vim.bo[right_buf].bufhidden = "wipe"
  vim.bo[right_buf].swapfile = false
  vim.b[right_buf].super_harness_buf = true
  vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, proposed_lines)
  pcall(vim.api.nvim_buf_set_name, right_buf, string.format("super_harness://proposed/%s#%s", rel_path, diff_id))
  if ft and ft ~= "" then
    vim.bo[right_buf].filetype = ft
  end
  vim.bo[right_buf].modifiable = editable
  vim.api.nvim_win_set_buf(right_win, right_buf)

  pcall(vim.api.nvim_win_call, left_win, function()
    vim.cmd("diffthis")
  end)
  pcall(vim.api.nvim_win_call, right_win, function()
    vim.cmd("diffthis")
  end)

  -- Jump cursor to first diff hunk
  pcall(vim.api.nvim_set_current_win, right_win)
  pcall(vim.cmd, "normal! gg]czz")

  local km = config.options.keymaps or {}
  local acc_key = km.accept_diff or "<leader>aY"
  local den_key = km.deny_diff or "<leader>aN"
  local always_seg = opts.always_idx and "  │  A Always Allow" or ""
  local edit_tag = editable and " (editable)" or ""
  local orig_label = opts.is_new_file and ("NEW FILE: " .. rel_path) or ("ORIGINAL: " .. rel_path)

  pcall(function()
    vim.wo[left_win].winbar = string.format("%%#Comment# %s", escape_sl(orig_label))
    if editable then
      vim.wo[right_win].winbar = string.format(
        "%%#SuperHarnessDiffTitle# PROPOSED [%s] (editable)  │  %%#SuperHarnessDiffAccept# %s/:DiffAccept Accept  │  %%#SuperHarnessDiffDeny# %s/:DiffDeny Deny",
        escape_sl(filename),
        escape_sl(acc_key),
        escape_sl(den_key)
      )
    else
      vim.wo[right_win].winbar = string.format(
        "%%#SuperHarnessDiffTitle# PROPOSED [%s]  │  %%#SuperHarnessDiffAccept# a/%s Accept%s  │  %%#SuperHarnessDiffDeny# d/%s Deny  │  %%#Comment# q Close",
        escape_sl(filename),
        escape_sl(acc_key),
        escape_sl(always_seg),
        escape_sl(den_key)
      )
    end
  end)

  local act = {
    id = diff_id,
    mode = opts.mode or "tui_approval",
    layout = layout,
    file_path = file_path,
    rel_path = rel_path,
    filename = filename,
    is_new_file = opts.is_new_file == true,
    orig_lines = orig_lines,
    proposed_lines = proposed_lines,
    sess = opts.sess,
    prompt = opts.prompt,
    accept_idx = opts.accept_idx,
    always_idx = opts.always_idx,
    deny_idx = opts.deny_idx,
    on_submit = opts.on_submit,
    on_resolve = opts.on_resolve,
    tabpage = tabpage,
    prev_tab = prev_tab,
    prev_win = prev_win,
    left_win = left_win,
    right_win = right_win,
    left_buf = left_buf,
    right_buf = right_buf,
    editable = editable,
    resolved = false,
    decision = nil,
  }
  M._active = act

  -- Quick diff-window shortcuts (preserve standard Vim editing keys on editable right_buf)
  for _, b in ipairs({ left_buf, right_buf }) do
    local bopts = { buffer = b, silent = true, nowait = true }
    vim.api.nvim_buf_create_user_command(b, "DiffAccept", function() M.accept() end, { desc = "Accept proposed edit" })
    vim.api.nvim_buf_create_user_command(b, "DiffDeny", function() M.deny() end, { desc = "Deny proposed edit" })

    if not editable or b == left_buf then
      vim.keymap.set("n", "a", function() M.accept() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Accept proposed edit" }))
      vim.keymap.set("n", "y", function() M.accept() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Accept proposed edit" }))
      vim.keymap.set("n", "A", function() M.accept_always() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Always allow edits" }))
      vim.keymap.set("n", "d", function() M.deny() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Deny proposed edit" }))
      vim.keymap.set("n", "n", function() M.deny() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Deny proposed edit" }))
      vim.keymap.set("n", "r", function() M.deny() end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Reject proposed edit" }))
      vim.keymap.set("n", "I", function() M.switch_layout("inline") end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Switch to inline virtual diff" }))
      vim.keymap.set("n", "q", function() M.close({ dismiss = true }) end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Close edit diff" }))
      vim.keymap.set("n", "<Esc>", function() M.close({ dismiss = true }) end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Close edit diff" }))
    end
    if act.mode == "tui_approval" and act.sess and (not editable or b == left_buf) then
      vim.keymap.set("n", "t", function()
        local target = act.sess
        M.close({ dismiss = true })
        local ok_term, nvim_term = pcall(require, "super_harness.backends.nvim_term")
        if ok_term and nvim_term.open_session then
          nvim_term.open_session(target, {
            layout = (config.options.notifications or {}).attention_layout or "float",
            temporary_layout = true,
            title_prefix = "▲ Attention — ",
            enter_insert = true,
          })
        end
      end, vim.tbl_extend("force", bopts, { desc = "SuperHarness: Switch to harness terminal" }))
    end

    vim.api.nvim_create_autocmd("BufWipeout", {
      group = M._augroup,
      buffer = b,
      once = true,
      callback = function()
        if M._active == act and not act.resolved then
          vim.schedule(function()
            if M._active == act and not act.resolved then
              M.close({ dismiss = true, silent = true })
            end
          end)
        end
      end,
    })
  end

  return act
end

--- Open native edit diff from a parsed TUI edit-approval screen
---@param sess SuperHarnessSession|nil
---@param prompt table
---@param edit_info table
---@param opts? { on_submit?: fun(action:table, steps:table[]), on_resolve?: fun(res:table) }
---@return table|nil
function M.open_from_tui(sess, prompt, edit_info, opts)
  opts = opts or {}
  if not edit_info then
    return nil
  end
  return M.open({
    mode = "tui_approval",
    file_path = edit_info.file_path,
    rel_path = edit_info.rel_path,
    filename = edit_info.filename,
    is_new_file = edit_info.is_new_file,
    orig_lines = edit_info.orig_lines,
    proposed_lines = edit_info.proposed_lines,
    editable = false,
    sess = sess,
    prompt = prompt,
    accept_idx = edit_info.accept_idx,
    always_idx = edit_info.always_idx,
    deny_idx = edit_info.deny_idx,
    cwd = sess and sess.cwd or nil,
    on_submit = opts.on_submit,
    on_resolve = opts.on_resolve,
  })
end

--- Open native editable side-by-side diff for MCP `neovim_open_diff`
---@param file_path string
---@param new_contents string
---@param opts? { tab_name?: string, cwd?: string }
---@return table|nil
function M.open_mcp(file_path, new_contents, opts)
  opts = opts or {}
  local abs_path, exists = resolve_file_path(file_path, opts.cwd)
  abs_path = abs_path or vim.fn.fnamemodify(tostring(file_path or ""), ":p")
  local orig_lines = read_original_lines(abs_path)
  return M.open({
    mode = "mcp",
    file_path = abs_path,
    rel_path = git.rel_path(abs_path, opts.cwd),
    filename = opts.tab_name or vim.fn.fnamemodify(abs_path, ":t"),
    is_new_file = not exists,
    orig_lines = orig_lines,
    new_contents = new_contents or "",
    editable = true,
    cwd = opts.cwd,
    layout = opts.layout,
    on_resolve = opts.on_resolve,
  })
end

return M
