local git = require("super_harness.context.git")
local log = require("super_harness.utils.log")

local M = {}

local EXPLORER_FTS = {
  ["neo-tree"] = true,
  ["NvimTree"] = true,
  ["oil"] = true,
  ["snacks_picker_list"] = true,
  ["netrw"] = true,
}

--- Check whether a buffer belongs to a supported file explorer
---@param bufnr? integer
---@return boolean
function M.is_explorer_buf(bufnr)
  local b = bufnr or vim.api.nvim_get_current_buf()
  if not b or not vim.api.nvim_buf_is_valid(b) then
    return false
  end
  local ft = vim.bo[b].filetype or ""
  return EXPLORER_FTS[ft] == true
end

local function normalize_path(p)
  if type(p) ~= "string" or p == "" then
    return nil
  end
  local abs = vim.fn.fnamemodify(p, ":p"):gsub("/+$", "")
  if abs == "" then
    return nil
  end
  if vim.fn.filereadable(abs) == 1 or vim.fn.isdirectory(abs) == 1 then
    return abs
  end
  return nil
end

local function get_neotree_paths()
  local ok_mgr, mgr = pcall(require, "neo-tree.sources.manager")
  if not ok_mgr or not mgr.get_state then
    return {}
  end
  local ok_st, st = pcall(mgr.get_state, "filesystem")
  if not ok_st or not st or not st.tree then
    return {}
  end
  local ok_n, node = pcall(function()
    return st.tree:get_node()
  end)
  if not ok_n or not node then
    return {}
  end
  local p = normalize_path((node.get_id and node:get_id()) or node.path)
  return p and { p } or {}
end

local function get_nvimtree_paths()
  local ok_api, api = pcall(require, "nvim-tree.api")
  if not ok_api then
    return {}
  end
  local paths = {}
  if api.marks and api.marks.list then
    local ok_m, marks = pcall(api.marks.list)
    if ok_m and type(marks) == "table" and #marks > 0 then
      for _, node in ipairs(marks) do
        local p = normalize_path(node and node.absolute_path)
        if p then
          table.insert(paths, p)
        end
      end
      if #paths > 0 then
        return paths
      end
    end
  end
  if api.tree and api.tree.get_node_under_cursor then
    local ok_n, node = pcall(api.tree.get_node_under_cursor)
    if ok_n and node then
      local p = normalize_path(node.absolute_path)
      if p then
        table.insert(paths, p)
      end
    end
  end
  return paths
end

local function get_oil_paths(bufnr)
  local ok_oil, oil = pcall(require, "oil")
  if not ok_oil or not oil.get_current_dir or not oil.get_cursor_entry then
    return {}
  end
  local ok_d, dir = pcall(oil.get_current_dir, bufnr)
  local ok_e, entry = pcall(oil.get_cursor_entry)
  if not ok_d or type(dir) ~= "string" or dir == "" then
    return {}
  end
  if ok_e and type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" then
    local p = normalize_path(dir:gsub("/+$", "") .. "/" .. entry.name)
    if p then
      return { p }
    end
  end
  local dp = normalize_path(dir)
  return dp and { dp } or {}
end

local function get_snacks_paths()
  local ok_sp, picker = pcall(require, "snacks.picker")
  if not ok_sp or not picker.get then
    return {}
  end
  local ok_list, pickers = pcall(picker.get, { tab = true })
  if not ok_list or type(pickers) ~= "table" then
    return {}
  end
  local paths = {}
  local seen = {}
  for _, p in ipairs(pickers) do
    if p and type(p.selected) == "function" then
      local ok_sel, items = pcall(p.selected, p, { fallback = true })
      if ok_sel and type(items) == "table" then
        for _, item in ipairs(items) do
          local candidate = item and (item._path or item.file or item.path)
          local abs = normalize_path(candidate)
          if abs and not seen[abs] then
            seen[abs] = true
            table.insert(paths, abs)
          end
        end
      end
    end
  end
  return paths
end

local function get_netrw_paths(bufnr)
  local ok_dir, dir = pcall(vim.api.nvim_buf_get_var, bufnr, "netrw_curdir")
  if not ok_dir or type(dir) ~= "string" or dir == "" then
    dir = vim.fn.getcwd()
  end
  local cur_line = vim.trim(vim.api.nvim_get_current_line() or "")
  if cur_line == "" or cur_line:sub(1, 1) == '"' then
    return {}
  end
  local name = cur_line:match("^([^%s@*]+)")
  if not name or name == "./" or name == "../" or name == "." or name == ".." then
    return {}
  end
  local p = normalize_path(dir:gsub("/+$", "") .. "/" .. name)
  return p and { p } or {}
end

--- Collect selected / hovered file or directory paths from the active file explorer buffer
---@param bufnr? integer
---@return string[] abs_paths
function M.get_selected_paths(bufnr)
  local b = bufnr or vim.api.nvim_get_current_buf()
  if not b or not vim.api.nvim_buf_is_valid(b) then
    return {}
  end
  local ft = vim.bo[b].filetype or ""
  if ft == "neo-tree" then
    return get_neotree_paths()
  elseif ft == "NvimTree" then
    return get_nvimtree_paths()
  elseif ft == "oil" then
    return get_oil_paths(b)
  elseif ft == "snacks_picker_list" then
    return get_snacks_paths()
  elseif ft == "netrw" then
    return get_netrw_paths(b)
  end
  return {}
end

--- Convert explorer-selected paths into SuperHarness context items
---@param paths string[]
---@param root? string
---@return table[] items
function M.paths_to_context_items(paths, root)
  local items = {}
  local proj_root = root or git.project_root()
  for _, abs in ipairs(paths or {}) do
    local is_dir = vim.fn.isdirectory(abs) == 1
    local rel = git.rel_path(abs, proj_root)
    if is_dir and rel:sub(-1) ~= "/" then
      rel = rel .. "/"
    end
    table.insert(items, {
      key = (is_dir and "dir:" or "file:") .. rel,
      kind = "file",
      label = (is_dir and "Dir: " or "File: ") .. rel,
      abs_path = abs,
      rel_path = rel,
      ref_only = true,
      tokens = log.estimate_tokens("@" .. rel),
    })
  end
  return items
end

--- Collect context items directly from the current file explorer buffer (if active)
---@param bufnr? integer
---@param root? string
---@return table[] items
function M.collect_items(bufnr, root)
  if not M.is_explorer_buf(bufnr) then
    return {}
  end
  return M.paths_to_context_items(M.get_selected_paths(bufnr), root)
end

return M
