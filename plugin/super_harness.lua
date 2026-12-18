if vim.g.loaded_super_harness == 1 then
  return
end
vim.g.loaded_super_harness = 1

local function get_sh()
  return require("super_harness")
end

local function get_adapters()
  return require("super_harness.adapters")
end

local function get_log()
  return require("super_harness.utils.log")
end

local SUBCOMMANDS = {
  "toggle",
  "open",
  "resume",
  "send",
  "send-context",
  "compose",
  "inline",
  "prompt",
  "prompt-mode",
  "history",
  "queue",
  "broadcast",
  "arena",
  "worktrees",
  "verify",
  "verify-loop",
  "verify-stop",
  "tray",
  "ref",
  "review",
  "rewind",
  "checkpoints",
  "next-hunk",
  "prev-hunk",
  "accept-hunk",
  "revert-hunk",
  "preview-hunk",
  "diff-accept",
  "diff-deny",
  "diff-open",
  "diff-layout",
  "explorer",
  "ide",
  "hooks",
  "changes",
  "quickfix",
  "comment",
  "delete-comment",
  "clear-comments",
  "dispatch-comments",
  "sessions",
  "next-session",
  "prev-session",
  "restore",
  "pick",
  "hud",
  "help",
  "qa",
  "transcript",
  "approval",
  "slash",
  "layout",
  "move",
  "zoom",
  "kill",
  "install-cli",
  "log",
  "status",
  "reload",
}

local function range_opts(cmd_opts)
  if cmd_opts and cmd_opts.range == 2 then
    return { start_line = cmd_opts.line1, end_line = cmd_opts.line2 }
  end
  return {}
end

--- Unified :SuperHarness <subcommand> [...] router (matches SPEC.md Section 5.2)
vim.api.nvim_create_user_command("SuperHarness", function(opts)
  local sh = get_sh()
  local adapters = get_adapters()
  local log = get_log()
  local fargs = opts.fargs or {}
  local sub = (fargs[1] or "toggle"):lower()
  local r_opts = range_opts(opts)

  if sub == "toggle" then
    sh.toggle(fargs[2], { layout = fargs[3] })
  elseif sub == "open" then
    sh.open(fargs[2], { layout = fargs[3], name = fargs[4] })
  elseif sub == "resume" then
    sh.resume(fargs[2], { layout = fargs[3] })
  elseif sub == "send" then
    local text = table.concat(vim.list_slice(fargs, 2), " ")
    if text ~= "" then
      sh.send(text, { focus = true })
    else
      sh.compose(r_opts)
    end
  elseif sub == "send-context" then
    local kind = fargs[2] or (opts.range == 2 and "selection" or "file")
    sh.send_context(kind, r_opts)
  elseif sub == "compose" then
    sh.compose(r_opts)
  elseif sub == "inline" then
    sh.inline_edit(r_opts)
  elseif sub == "prompt" then
    sh.pick_prompt(r_opts)
  elseif sub == "prompt-mode" then
    local arg = fargs[2] and fargs[2]:lower() or nil
    if arg == "nvim" or arg == "on" or arg == "true" then
      sh.toggle_prompt_mode(true)
    elseif arg == "terminal" or arg == "off" or arg == "false" then
      sh.toggle_prompt_mode(false)
    else
      sh.toggle_prompt_mode()
    end
  elseif sub == "history" then
    sh.pick_history()
  elseif sub == "queue" then
    local act = fargs[2] and fargs[2]:lower() or ""
    if act == "clear" then
      local n = sh.clear_queue()
      log.info(string.format("Cleared %d queued prompt(s).", n))
    elseif act == "list" or act == "" then
      local q = sh.list_queue()
      if #q == 0 then
        log.info("Prompt queue is empty.")
      else
        local out = { string.format("Queued Prompts (%d):", #q) }
        for i, item in ipairs(q) do
          table.insert(out, string.format("  %d. %s", i, log.truncate((item.text or ""):gsub("\r?\n", " "), 72)))
        end
        log.info(table.concat(out, "\n"))
      end
    else
      local text = table.concat(vim.list_slice(fargs, 2), " ")
      local ok, pos_or_err = sh.enqueue(text, {})
      if ok then
        log.info(string.format("Prompt queued (#%d).", pos_or_err))
      else
        log.error(tostring(pos_or_err))
      end
    end
  elseif sub == "broadcast" then
    local text = table.concat(vim.list_slice(fargs, 2), " ")
    if text ~= "" then
      r_opts.text = text
    end
    sh.broadcast(r_opts)
  elseif sub == "arena" or sub == "worktrees" then
    sh.arena()
  elseif sub == "verify" or sub == "fix-tests" then
    local cmd = table.concat(vim.list_slice(fargs, 2), " ")
    sh.verify({ cmd = cmd ~= "" and cmd or nil })
  elseif sub == "verify-loop" then
    local max_r = tonumber(fargs[2])
    local cmd = max_r and table.concat(vim.list_slice(fargs, 3), " ") or table.concat(vim.list_slice(fargs, 2), " ")
    sh.verify_loop({ max_retries = max_r, cmd = cmd ~= "" and cmd or nil })
  elseif sub == "verify-stop" then
    sh.stop_verify_loop()
  elseif sub == "tray" then
    local act = (fargs[2] or "show"):lower()
    if act == "add" then
      sh.tray_add_current(r_opts)
    elseif act == "clear" then
      sh.context.tray_clear()
      log.info("Context Tray cleared.")
    elseif act == "send" then
      sh.send_context("tray")
    else
      sh.hud("tray")
    end
  elseif sub == "ref" then
    local act = (fargs[2] or "show"):lower()
    if act == "insert" then
      sh.insert_ref_file()
    elseif act == "toggle" then
      local ref = sh.toggle_ref_file()
      if ref then
        log.info(ref.enabled and string.format("Reference file enabled: [%s] (%s)", ref.filename, ref.rel_path) or string.format("Reference file disabled: [%s]", ref.filename))
      else
        log.info("No originating file reference available.")
      end
    elseif act == "clear" or act == "off" then
      sh.clear_ref_file()
      log.info("Originating file reference cleared.")
    elseif act == "set" then
      local ref = sh.set_ref_file(fargs[3])
      if ref then
        log.info(string.format("Reference file set: [%s] (%s)", ref.filename, ref.rel_path))
      else
        log.info("No code file available to set as reference.")
      end
    else
      local ref = sh.get_ref_file({ include_disabled = true })
      if ref then
        log.info(string.format("Reference file: [%s] (%s) [%s]", ref.filename, ref.rel_path, ref.enabled ~= false and "active" or "off"))
      else
        log.info("No originating file reference tracked.")
      end
    end
  elseif sub == "review" then
    sh.review()
  elseif sub == "rewind" then
    local tid = tonumber(fargs[2])
    if tid then
      sh.rewind(tid)
    elseif fargs[2] == "latest" then
      sh.rewind()
    else
      sh.pick_checkpoint()
    end
  elseif sub == "checkpoints" then
    sh.pick_checkpoint()
  elseif sub == "next-hunk" then
    sh.next_hunk()
  elseif sub == "prev-hunk" then
    sh.prev_hunk()
  elseif sub == "accept-hunk" then
    sh.accept_hunk()
  elseif sub == "revert-hunk" then
    sh.revert_hunk()
  elseif sub == "preview-hunk" then
    sh.preview_hunk()
  elseif sub == "diff-accept" then
    local mode_arg = fargs[2] and fargs[2]:lower() or nil
    if mode_arg == "always" or mode_arg == "all" then
      sh.accept_diff_always()
    else
      sh.accept_diff()
    end
  elseif sub == "diff-deny" then
    sh.deny_diff()
  elseif sub == "diff-open" then
    sh.open_edit_diff(fargs[2])
  elseif sub == "diff-layout" then
    sh.diff_switch_layout(fargs[2])
  elseif sub == "explorer" then
    sh.send_explorer(fargs[2] or "send")
  elseif sub == "ide" then
    local act = (fargs[2] or "status"):lower()
    if act == "start" then
      sh.ide_start()
    elseif act == "stop" then
      sh.ide_stop()
    elseif act == "mention" then
      local ok_m, cnt = sh.ide_mention(r_opts)
      log.info(ok_m and string.format("Sent @mention to %d IDE client(s).", cnt) or "No connected IDE WebSocket clients.")
    else
      local st = sh.ide_status()
      log.info(string.format(
        "IDE WebSocket: %s%s | Clients: %d | Lock: %s",
        st.running and "running" or "stopped",
        st.port and (" (127.0.0.1:" .. st.port .. ")") or "",
        st.clients or 0,
        st.lock_path or "none"
      ))
    end
  elseif sub == "hooks" then
    local act = (fargs[2] or "status"):lower()
    if act == "install-project" or act == "install" then
      sh.hooks_install("project")
    elseif act == "install-user" then
      sh.hooks_install("user")
    else
      local st = sh.hooks_status()
      log.info(string.format(
        "Lifecycle Hooks: %s | Bin: %s | Events: %d",
        st.enabled and "enabled" or "disabled",
        st.hook_bin or "missing",
        st.events_received or 0
      ))
    end
  elseif sub == "changes" then
    local act = fargs[2] and fargs[2]:lower() or "toggle"
    if act == "on" or act == "enable" then
      sh.toggle_changes_sidebar(true)
    elseif act == "off" or act == "disable" then
      sh.toggle_changes_sidebar(false)
    elseif act == "refresh" then
      sh.review_engine.refresh_prompt_changes()
      require("super_harness.ui.changes_sidebar").render()
    else
      sh.changes_sidebar()
    end
  elseif sub == "quickfix" then
    sh.populate_quickfix(true)
  elseif sub == "comment" then
    sh.add_comment(r_opts)
  elseif sub == "delete-comment" then
    sh.delete_comment()
  elseif sub == "clear-comments" then
    sh.clear_comments()
  elseif sub == "dispatch-comments" then
    sh.dispatch_comments()
  elseif sub == "sessions" or sub == "session" then
    sh.pick_session()
  elseif sub == "next-session" then
    sh.next_session()
  elseif sub == "prev-session" then
    sh.prev_session()
  elseif sub == "restore" then
    sh.restore_sessions()
  elseif sub == "pick" then
    sh.pick_adapter()
  elseif sub == "hud" then
    sh.hud(fargs[2])
  elseif sub == "help" then
    sh.help()
  elseif sub == "qa" or sub == "transcript" then
    sh.transcript({ filter = fargs[2] })
  elseif sub == "approval" or sub == "approve" then
    sh.approval()
  elseif sub == "slash" then
    sh.pick_slash()
  elseif sub == "layout" or sub == "move" then
    local target = fargs[2] and fargs[2]:lower() or "toggle"
    if target == "pick" or target == "select" then
      sh.pick_layout()
    else
      sh.set_layout(target, fargs[3])
    end
  elseif sub == "zoom" then
    sh.zoom()
  elseif sub == "kill" then
    sh.kill(fargs[2])
  elseif sub == "install-cli" then
    local ok, msg = sh.install_cli(fargs[2])
    if ok then
      log.info(msg)
    else
      log.error(msg)
    end
  elseif sub == "log" then
    local act = (fargs[2] or "toggle"):lower()
    if act == "on" or act == "enable" or act == "true" then
      sh.log_toggle(true)
    elseif act == "off" or act == "disable" or act == "false" then
      sh.log_toggle(false)
    elseif act == "open" or act == "show" or act == "view" then
      sh.log_open()
    elseif act == "clear" or act == "reset" then
      sh.log_clear()
    elseif act == "path" or act == "status" then
      local state_lbl = log.file_log.enabled and "enabled" or "disabled"
      log.info(string.format("Debug log (%s): %s", state_lbl, sh.log_path()))
    else
      sh.log_toggle()
    end
  elseif sub == "reload" then
    local keep = (fargs[2] or ""):lower() == "keep"
    sh.reload({ keep_sessions = keep })
  elseif sub == "status" then
    local active = sh.state.get_active()
    local ref = sh.get_ref_file({ include_disabled = true })
    local ide_st = sh.ide_status()
    local hook_st = sh.hooks_status()
    local installed = vim.tbl_map(function(a) return a.name end, adapters.detect_installed())
    log.info(table.concat({
      "Active Session: " .. (active and (active.id .. " [" .. active.state .. "/" .. active.backend .. "]") or "none"),
      "Reference File: " .. (ref and string.format("[%s] (%s)%s", ref.filename, ref.rel_path, ref.enabled == false and " [off]" or "") or "none"),
      "IDE WebSocket: " .. (ide_st.running and string.format("127.0.0.1:%d (%d client(s))", ide_st.port or 0, ide_st.clients or 0) or "stopped"),
      "Lifecycle Hooks: " .. string.format("%d event(s) received", hook_st.events_received or 0),
      "Total Sessions: " .. tostring(#sh.state.list()),
      "Installed Agents: " .. (#installed > 0 and table.concat(installed, ", ") or "none"),
      "Context Tray: " .. tostring(#sh.context.tray_list()) .. " item(s) (~" .. log.format_tokens(sh.context.tray_tokens()) .. " tok)",
      "Review Comments: " .. tostring(#sh.review_engine.list_comments()),
      "RPC Socket: " .. (sh.sync.get_socket() ~= "" and sh.sync.get_socket() or "(file bridge)"),
    }, "\n"))
  else
    -- Treat unknown first arg as an adapter name for :SuperHarness claude
    sh.toggle(fargs[1], { layout = fargs[2] })
  end
end, {
  nargs = "*",
  range = true,
  complete = function(arg_lead, cmd_line)
    local sh = get_sh()
    local adapters = get_adapters()
    local parts = vim.split(cmd_line, "%s+", { trimempty = true })
    if #parts <= 2 and not cmd_line:match("%s$") then
      local pool = vim.deepcopy(SUBCOMMANDS)
      vim.list_extend(pool, vim.tbl_keys(adapters.all()))
      return vim.tbl_filter(function(item)
        return vim.startswith(item, arg_lead)
      end, pool)
    end
    local sub = (parts[2] or ""):lower()
    if sub == "open" or sub == "toggle" or sub == "resume" then
      if #parts == 2 or (#parts == 3 and not cmd_line:match("%s$")) then
        return vim.tbl_keys(adapters.all())
      end
      return { "drawer", "right", "left", "bottom", "float", "tab", "background", "detached" }
    elseif sub == "layout" or sub == "move" then
      return { "toggle", "side", "drawer", "right", "left", "float", "bottom", "tab", "cycle", "pick" }
    elseif sub == "send-context" then
      return { "selection", "file", "scope", "diagnostics", "workspace_diagnostics", "diff", "staged", "buffers", "quickfix", "term", "log", "test", "img", "changes", "tray" }
    elseif sub == "changes" then
      return { "toggle", "on", "off", "refresh" }
    elseif sub == "queue" then
      return { "list", "clear" }
    elseif sub == "rewind" then
      local ids = { "latest" }
      for _, t in ipairs(sh.review_engine.get_prompt_turns()) do
        table.insert(ids, tostring(t.id))
      end
      return ids
    elseif sub == "hud" then
      return { "sessions", "tray", "review" }
    elseif sub == "tray" then
      return { "show", "add", "clear", "send" }
    elseif sub == "ref" then
      return { "show", "insert", "toggle", "clear", "set" }
    elseif sub == "log" then
      return { "toggle", "on", "off", "open", "clear", "path" }
    elseif sub == "ide" then
      return { "status", "start", "stop", "mention" }
    elseif sub == "hooks" then
      return { "status", "install-project", "install-user" }
    elseif sub == "diff-layout" then
      return { "inline", "tab", "split" }
    elseif sub == "explorer" then
      return { "send", "tray" }
    elseif sub == "reload" then
      return { "keep" }
    elseif sub == "kill" then
      local ids = vim.tbl_map(function(s) return s.id end, sh.state.list())
      table.insert(ids, "all")
      return ids
    end
    return {}
  end,
  desc = "SuperHarness command router: :SuperHarness [toggle|open|send|send-context|review|sessions|hud|kill|reload]",
})

vim.api.nvim_create_user_command("SuperHarnessReload", function(cmd_opts)
  local keep = (cmd_opts.args or ""):lower() == "keep"
  get_sh().reload({ keep_sessions = keep })
end, {
  nargs = "?",
  complete = function()
    return { "keep" }
  end,
  desc = "Hot-reload super-harness.nvim without restarting Neovim (pass 'keep' to preserve live sessions)",
})
