local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local adapters = require("super_harness.adapters")
local context = require("super_harness.context")
local backends = require("super_harness.backends")
local window = require("super_harness.ui.window")

local M = {}

--- Multi-backend picker (Snacks.picker -> Telescope -> vim.ui.select)
---@param opts { title: string, items: table[], format_item: fun(item:table):string, ordinal_item?: fun(item:table):string, preview_item?: fun(item:table):string, preview_title?: string, preview_ft?: string, on_select: fun(item:table) }
function M.select(opts)
  local items = opts.items or {}
  if #items == 0 then
    log.info("Nothing to select for " .. (opts.title or "SuperHarness"))
    return
  end

  local backend = (config.options.ui or {}).picker or "auto"

  if backend == "auto" or backend == "snacks" then
    local ok_snacks, snacks = pcall(require, "snacks")
    if ok_snacks and snacks.picker and snacks.picker.pick then
      local picker_items = {}
      for idx, item in ipairs(items) do
        local entry = { idx = idx, text = opts.format_item(item), raw = item }
        if opts.preview_item then
          entry.preview = {
            text = tostring(opts.preview_item(item) or ""),
            ft = opts.preview_ft or "markdown",
          }
        end
        table.insert(picker_items, entry)
      end
      local snacks_opts = {
        title = opts.title or "SuperHarness",
        items = picker_items,
        format = "text",
        confirm = function(picker, picked)
          picker:close()
          if picked and picked.raw then
            opts.on_select(picked.raw)
          end
        end,
      }
      if opts.preview_item then
        snacks_opts.preview = "preview"
      end
      snacks.picker.pick(snacks_opts)
      return
    end
  end

  if backend == "auto" or backend == "telescope" then
    local ok_tel, pickers = pcall(require, "telescope.pickers")
    if ok_tel then
      local finders = require("telescope.finders")
      local conf = require("telescope.config").values
      local actions = require("telescope.actions")
      local action_state = require("telescope.actions.state")
      local previewer = nil
      if opts.preview_item then
        local ok_prev, previewers = pcall(require, "telescope.previewers")
        if ok_prev and previewers.new_buffer_previewer then
          previewer = previewers.new_buffer_previewer({
            title = opts.preview_title or "Preview",
            define_preview = function(self, entry)
              local text = (entry and entry.value) and opts.preview_item(entry.value) or ""
              local lines = vim.split(tostring(text), "\n", { plain = true })
              vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, lines)
              if opts.preview_ft then
                vim.bo[self.state.bufnr].filetype = opts.preview_ft
              end
            end,
          })
        end
      end
      pickers.new({}, {
        prompt_title = opts.title or "SuperHarness",
        finder = finders.new_table({
          results = items,
          entry_maker = function(item)
            local lbl = opts.format_item(item)
            local ord = opts.ordinal_item and opts.ordinal_item(item) or lbl
            return { value = item, display = lbl, ordinal = ord }
          end,
        }),
        sorter = conf.generic_sorter({}),
        previewer = previewer,
        attach_mappings = function(prompt_bufnr)
          actions.select_default:replace(function()
            actions.close(prompt_bufnr)
            local sel = action_state.get_selected_entry()
            if sel and sel.value then
              opts.on_select(sel.value)
            end
          end)
          return true
        end,
      }):find()
      return
    end
  end

  vim.ui.select(items, {
    prompt = (opts.title or "SuperHarness") .. ":",
    format_item = opts.format_item,
  }, function(choice)
    if choice then
      opts.on_select(choice)
    end
  end)
end

function M.pick_adapter(opts)
  opts = opts or {}
  local list = {}
  for _, a in pairs(adapters.all()) do
    table.insert(list, { adapter = a, installed = adapters.is_installed(a) })
  end
  table.sort(list, function(x, y)
    if x.installed ~= y.installed then
      return x.installed
    end
    return x.adapter.name < y.adapter.name
  end)

  M.select({
    title = "SuperHarness: Launch Agent",
    items = list,
    format_item = function(item)
      local a = item.adapter
      local badge = item.installed and "✓" or "✗"
      return string.format("[%s] %s %-14s  %-20s  (%s)", badge, a.icon or "󰚩", a.name, a.label, table.concat(a.cmd, " "))
    end,
    on_select = function(item)
      if opts.on_pick then
        opts.on_pick(item.adapter)
      else
        backends.spawn(item.adapter.name, { layout = opts.layout, name = opts.name })
      end
    end,
  })
end

function M.pick_session()
  local list = state.list()
  if #list == 0 then
    log.info("No active sessions — launching agent picker...")
    M.pick_adapter()
    return
  end

  local icons = config.options.ui.icons or {}
  M.select({
    title = "SuperHarness: Active Sessions",
    items = list,
    format_item = function(s)
      local active = (s.id == state.active_id) and "*" or " "
      local st = icons[s.state] or "●"
      local vis = window.is_visible(s) and "visible" or s.backend
      local age = log.format_duration(os.time() - (s.started_at or os.time()))
      local last = s.last_prompt ~= "" and (" | " .. log.truncate(s.last_prompt, 42)) or ""
      return string.format("%s %s %-16s [%s/%s] %s%s", active, st, s.id, s.layout, vis, age, last)
    end,
    on_select = function(s)
      backends.show(s.id)
    end,
  })
end

function M.pick_prompt(opts)
  opts = opts or {}
  M.select({
    title = "SuperHarness: Prompt Library",
    items = context.all_prompts(),
    format_item = function(t)
      return string.format("%-18s  %-24s  %s", t.name, t.label, t.description)
    end,
    on_select = function(t)
      local active = state.get_active()
      local adapter = active and active.adapter or adapters.resolve_default()
      local rendered = context.render_template(t.template, {
        adapter = adapter,
        bufnr = opts.bufnr,
        start_line = opts.start_line,
        end_line = opts.end_line,
      })
      if opts.on_render then
        opts.on_render(rendered, t)
      else
        backends.send(rendered, { focus = true })
      end
    end,
  })
end

---@param opts? { sort?: "frecency"|"recent", title?: string, on_select?: fun(rec:table) }
---@return boolean opened
function M.pick_history(opts)
  opts = opts or {}
  local hist = context.get_history({ sort = opts.sort })
  if #hist == 0 then
    log.info("Prompt history is empty.")
    return false
  end
  local is_recent = opts.sort == "recent"
  M.select({
    title = opts.title or (is_recent and "SuperHarness: Previous Prompts (Recent)" or "SuperHarness: Prompt History (Frecency)"),
    items = hist,
    format_item = function(rec)
      local preview = (rec.prompt or ""):gsub("\r?\n", " ")
      if is_recent then
        local age = rec.last_used and log.format_duration(math.max(0, os.time() - rec.last_used)) or ""
        local age_str = age ~= "" and (age .. " ago") or "recent"
        return string.format("%-10s  [%-11s]  %s", age_str, rec.harness or "any", log.truncate(preview, 72))
      end
      return string.format("🔥 %2dx  [%-11s]  %s", rec.count or 1, rec.harness or "any", log.truncate(preview, 72))
    end,
    ordinal_item = function(rec)
      return string.format("%s %s", rec.harness or "", (rec.prompt or ""):gsub("\r?\n", " "))
    end,
    preview_item = function(rec)
      return rec.prompt or ""
    end,
    preview_title = "Prompt Preview",
    preview_ft = "markdown",
    on_select = function(rec)
      if opts.on_select then
        opts.on_select(rec)
      else
        backends.send(rec.prompt, { focus = true })
      end
    end,
  })
  return true
end

function M.pick_slash()
  local active = state.get_active()
  local adapter = active and active.adapter or adapters.resolve_default()
  local cmds = (adapter and adapter.slash_commands) or { "/clear", "/compact", "/help", "/status" }
  local items = vim.tbl_map(function(c)
    return { cmd = c, adapter = adapter and adapter.name or "agent" }
  end, cmds)

  M.select({
    title = string.format("SuperHarness: %s Slash Commands", adapter and adapter.label or "Agent"),
    items = items,
    format_item = function(item)
      return string.format("%-16s  [%s]", item.cmd, item.adapter)
    end,
    on_select = function(item)
      backends.send(item.cmd, { focus = true, record_history = false })
    end,
  })
end

function M.pick_checkpoint()
  local review = require("super_harness.review")
  local turns = review.get_prompt_turns()
  local list = {}
  for i = #turns, 1, -1 do
    local t = turns[i]
    if t and t.checkpoint then
      table.insert(list, t)
    end
  end
  if #list == 0 then
    log.info("No prompt checkpoints recorded yet.")
    return false
  end

  M.select({
    title = "SuperHarness: Rewind to Pre-Prompt Checkpoint",
    items = list,
    format_item = function(t)
      local age = log.format_duration(math.max(0, os.time() - (t.started_at or os.time())))
      local files_n = #(t.files or {})
      local preview = log.truncate((t.prompt or ""):gsub("\r?\n", " "), 52)
      return string.format("Prompt #%d  (%s ago, %d file%s)  %s", t.id, age, files_n, files_n == 1 and "" or "s", preview)
    end,
    preview_item = function(t)
      local out = {
        string.format("Prompt #%d (%s)", t.id, t.adapter or "agent"),
        string.rep("─", 50),
        t.prompt or "",
        "",
        "Files touched:",
      }
      for _, f in ipairs(t.files or {}) do
        table.insert(out, string.format("  [%s] %s (+%d -%d)", f.status or "M", f.rel_path, f.added or 0, f.deleted or 0))
      end
      if #(t.files or {}) == 0 then
        table.insert(out, "  (none recorded)")
      end
      return table.concat(out, "\n")
    end,
    preview_title = "Checkpoint Details",
    preview_ft = "markdown",
    on_select = function(t)
      local ok, report = review.rewind_turn(t.id)
      if ok then
        log.info(string.format(
          "Rewound to before Prompt #%d (%d restored, %d deleted)",
          t.id,
          #(report.restored or {}),
          #(report.deleted or {})
        ))
      else
        log.warn((report.errors and report.errors[1]) or "Rewind failed")
      end
    end,
  })
  return true
end

function M.pick_layout(id)
  local sess = id and state.get(id) or state.get_active()
  local cur_layout = (sess and sess.layout) or config.options.ui.layout or "drawer"
  local cur_pos = (sess and sess.drawer_position) or (config.options.ui.drawer or {}).position or "right"

  local choices = {
    { target = "right", label = "Side Drawer (Right)", active = cur_layout == "drawer" and cur_pos == "right" },
    { target = "left", label = "Side Drawer (Left)", active = cur_layout == "drawer" and cur_pos == "left" },
    { target = "float", label = "Floating Window", active = cur_layout == "float" },
    { target = "bottom", label = "Bottom Split", active = cur_layout == "bottom" },
    { target = "tab", label = "Dedicated Tab", active = cur_layout == "tab" },
  }

  M.select({
    title = "Move SuperHarness Position / Layout",
    items = choices,
    format_item = function(item)
      local badge = item.active and "● " or "  "
      return string.format("%s%-22s  [%s]", badge, item.label, item.target)
    end,
    on_select = function(item)
      backends.set_layout(item.target, id)
    end,
  })
end

return M
