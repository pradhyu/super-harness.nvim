local config = require("super_harness.config")
local state = require("super_harness.state")
local context = require("super_harness.context")
local review = require("super_harness.review")

local M = {}

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local STATE_LABELS = {
  starting = "starting",
  idle = "idle",
  thinking = "thinking",
  executing = "exec",
  awaiting_input = "APPROVE",
  errored = "err",
  exited = "exited",
}

local STATE_HL = {
  starting = "DiagnosticInfo",
  idle = "DiagnosticOk",
  thinking = "DiagnosticInfo",
  executing = "DiagnosticWarn",
  awaiting_input = "DiagnosticWarn",
  errored = "DiagnosticError",
  exited = "Comment",
}

local uv = vim.uv or vim.loop

local function spinner_frame()
  local ms = (uv and uv.now and uv.now()) or (os.time() * 1000)
  local idx = (math.floor(ms / 120) % #SPINNER_FRAMES) + 1
  return SPINNER_FRAMES[idx]
end

--- Return structured statusline metadata (useful for custom Lualine / Heirline highlight styling)
---@return table|nil
function M.info()
  local active = state.get_active()
  if not active then
    return nil
  end
  local bg_attention = 0
  local total_queued = 0
  for _, id in ipairs(state.order or {}) do
    local s = state.sessions[id]
    if s and s.state ~= "exited" then
      if s.id ~= active.id and s.state == "awaiting_input" then
        bg_attention = bg_attention + 1
      end
      if s.prompt_queue then
        total_queued = total_queued + #s.prompt_queue
      end
    end
  end
  return {
    id = active.id,
    adapter = active.adapter and active.adapter.name or "",
    state = active.state,
    hl = STATE_HL[active.state] or "Normal",
    tray_count = #context.tray_list(),
    comment_count = #review.list_comments(),
    queued_count = total_queued,
    bg_attention_count = bg_attention,
  }
end

--- Return a compact statusline string for Lualine / Heirline / Mini.statusline
---@return string
function M.get()
  local active = state.get_active()
  if not active then
    return ""
  end

  local icons = config.options.ui.icons or {}
  local st_icon
  if active.state == "thinking" or active.state == "executing" then
    st_icon = spinner_frame()
  else
    st_icon = icons[active.state] or "●"
  end
  local st_text = STATE_LABELS[active.state] or active.state
  local parts = {
    string.format("%s %s %s %s", active.adapter.icon or icons.harness or "󰚩", active.id, st_icon, st_text),
  }

  local meta = M.info()
  if meta then
    if meta.bg_attention_count > 0 then
      table.insert(parts, string.format("%s%d", icons.awaiting_input or "▲", meta.bg_attention_count))
    end
    if meta.queued_count > 0 then
      table.insert(parts, string.format("%s%d", icons.queue or "Q:", meta.queued_count))
    end
    if meta.tray_count > 0 then
      table.insert(parts, string.format("%s%d", icons.tray or "T:", meta.tray_count))
    end
    if meta.comment_count > 0 then
      table.insert(parts, string.format("%s%d", icons.comment or "C:", meta.comment_count))
    end
  end

  return table.concat(parts, " ")
end

return M
