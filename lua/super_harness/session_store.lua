local config = require("super_harness.config")
local state = require("super_harness.state")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")

local M = {}

local function workspace_key(cwd)
  local root = git.project_root(cwd)
  local ok, sha = pcall(vim.fn.sha256, root)
  local id = (ok and sha and sha:sub(1, 16)) or root:gsub("[^%w_]", "_")
  return id, root
end

function M.manifest_path(cwd)
  local key = workspace_key(cwd)
  local base = (config.options.session and config.options.session.state_dir)
    or (vim.fn.stdpath("state") .. "/super_harness/workspaces")
  return base .. "/" .. key .. ".json"
end

--- Save current live sessions for this project workspace
---@param cwd? string
---@return boolean
function M.save(cwd)
  local scfg = config.options.session or {}
  if scfg.persist == false then
    return false
  end
  local _, root = workspace_key(cwd)
  local entries = {}
  for _, s in ipairs(state.list()) do
    if s and s.state ~= "exited" and not (s.name and vim.startswith(s.name, "arena-")) then
      table.insert(entries, {
        name = s.name or s.id,
        adapter = s.adapter and s.adapter.name or nil,
        layout = s.layout or "drawer",
        cwd = s.cwd or root,
        last_prompt = s.last_prompt or "",
        active = (s.id == state.active_id),
      })
    end
  end
  return log.write_json(M.manifest_path(root), {
    root = root,
    saved_at = os.time(),
    sessions = entries,
  })
end

--- Load saved session manifest for this project workspace
---@param cwd? string
---@return table|nil
function M.load(cwd)
  local data = log.read_json(M.manifest_path(cwd))
  if type(data) == "table" and type(data.sessions) == "table" then
    return data
  end
  return nil
end

--- Restore previously saved sessions for this project workspace (using --resume/--continue)
---@param cwd? string
---@return integer restored_count
function M.restore(cwd)
  local data = M.load(cwd)
  if not data or #data.sessions == 0 then
    log.info("No saved SuperHarness sessions for this workspace.")
    return 0
  end
  local backends = require("super_harness.backends")
  local existing_names = {}
  for _, s in ipairs(state.list()) do
    if s.state ~= "exited" then
      existing_names[s.name or s.id] = true
    end
  end

  local count = 0
  local active_to_focus = nil
  for _, entry in ipairs(data.sessions) do
    if entry.adapter and not existing_names[entry.name] then
      local sess = backends.spawn(entry.adapter, {
        name = entry.name,
        cwd = entry.cwd,
        layout = entry.active and entry.layout or "background",
        resume = true,
        continue = true,
      })
      if sess then
        count = count + 1
        if entry.active then
          active_to_focus = sess.id
        end
      end
    end
  end
  if active_to_focus then
    state.set_active(active_to_focus)
  end
  if count > 0 then
    log.info(string.format("Restored %d workspace session(s).", count))
  else
    log.info("All saved workspace sessions are already running.")
  end
  return count
end

return M
