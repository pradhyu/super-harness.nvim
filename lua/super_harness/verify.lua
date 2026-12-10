local config = require("super_harness.config")
local log = require("super_harness.utils.log")
local git = require("super_harness.context.git")
local backends = require("super_harness.backends")

local uv = vim.uv or vim.loop

local M = {}

---@type table|nil
M.last_result = nil
M._loop = {
  active = false,
  cmd = nil,
  cwd = nil,
  attempt = 0,
  max_retries = 3,
}
M._augroup = nil

local function now_ms()
  if uv and uv.now then
    return uv.now()
  end
  return os.time() * 1000
end

--- Auto-detect a sensible project verification / test command
---@param cwd? string
---@return string|nil
function M.detect_cmd(cwd)
  local vcfg = config.options.verify or {}
  if type(vcfg.cmd) == "string" and vim.trim(vcfg.cmd) ~= "" then
    return vcfg.cmd
  elseif type(vcfg.cmd) == "table" and #vcfg.cmd > 0 then
    return table.concat(vcfg.cmd, " ")
  end

  local root = git.project_root(cwd)
  if vim.fn.filereadable(root .. "/tests/run_tests.sh") == 1 then
    return "bash tests/run_tests.sh"
  end
  if vim.fn.filereadable(root .. "/Cargo.toml") == 1 then
    return "cargo test"
  end
  if vim.fn.filereadable(root .. "/go.mod") == 1 then
    return "go test ./..."
  end
  if vim.fn.filereadable(root .. "/package.json") == 1 then
    return "npm test"
  end
  if vim.fn.filereadable(root .. "/pyproject.toml") == 1 or vim.fn.filereadable(root .. "/pytest.ini") == 1 then
    return "pytest"
  end
  if vim.fn.filereadable(root .. "/Makefile") == 1 then
    local ok, lines = pcall(vim.fn.readfile, root .. "/Makefile", "", 80)
    if ok and type(lines) == "table" then
      for _, l in ipairs(lines) do
        if l:match("^test%s*:") then
          return "make test"
        end
      end
    end
  end
  return nil
end

--- Run a verification command asynchronously and record M.last_result
---@param cmd string|string[]
---@param opts? { cwd?: string, timeout?: integer }
---@param cb? fun(result: table)
function M.run(cmd, opts, cb)
  opts = opts or {}
  local cwd = opts.cwd or git.project_root()
  local cmd_str = type(cmd) == "table" and table.concat(cmd, " ") or tostring(cmd or "")
  if vim.trim(cmd_str) == "" then
    local empty_res = {
      cmd = "",
      code = 1,
      output = "No verification command configured or detected.",
      duration_ms = 0,
      cwd = cwd,
      timestamp = os.time(),
    }
    M.last_result = empty_res
    if cb then cb(empty_res) end
    return
  end

  local argv = type(cmd) == "table" and cmd or { "sh", "-c", cmd_str }
  local started = now_ms()
  local timeout = opts.timeout or ((config.options.verify or {}).timeout_ms) or 60000

  local function finish(stdout, stderr, code)
    local combined = {}
    if stdout and vim.trim(stdout) ~= "" then
      table.insert(combined, stdout)
    end
    if stderr and vim.trim(stderr) ~= "" then
      table.insert(combined, stderr)
    end
    local res = {
      cmd = cmd_str,
      code = code or 1,
      output = table.concat(combined, "\n"),
      duration_ms = math.max(1, now_ms() - started),
      cwd = cwd,
      timestamp = os.time(),
    }
    M.last_result = res
    if cb then
      pcall(cb, res)
    end
  end

  if vim.system then
    pcall(vim.system, argv, { text = true, cwd = cwd, timeout = timeout }, function(obj)
      vim.schedule(function()
        finish(obj and obj.stdout or "", obj and obj.stderr or "", obj and obj.code or 1)
      end)
    end)
  else
    local out, code = log.system(argv, { cwd = cwd, timeout = timeout })
    vim.schedule(function()
      finish(out, "", code)
    end)
  end
end

--- Format a failing verification run into a surgical agent debugging prompt
---@param res table
---@param max_lines? integer
---@return string
function M.format_failure_prompt(res, max_lines)
  local limit = max_lines or 80
  local raw_lines = vim.split(tostring(res.output or ""):gsub("\r\n", "\n"), "\n", { plain = true })
  local start_idx = math.max(1, #raw_lines - limit + 1)
  local tail = {}
  for i = start_idx, #raw_lines do
    table.insert(tail, raw_lines[i])
  end
  local trimmed_prefix = start_idx > 1 and string.format("... (%d earlier lines truncated)\n", start_idx - 1) or ""
  return string.format(
    "Verification command `%s` failed with exit code %d (%dms). Diagnose the root cause and fix the code so tests pass:\n\n```\n%s%s\n```",
    res.cmd or "",
    res.code or 1,
    res.duration_ms or 0,
    trimmed_prefix,
    table.concat(tail, "\n")
  )
end

function M.get_last_result()
  return M.last_result
end

function M.stop_loop()
  M._loop.active = false
  if M._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, M._augroup)
    M._augroup = nil
  end
end

function M.is_loop_active()
  return M._loop.active == true
end

--- Run verify command once; if it fails, dispatch the failure to the active agent to fix
---@param opts? { cmd?: string, cwd?: string, focus?: boolean, on_done?: fun(res:table) }
function M.verify_and_fix(opts)
  opts = opts or {}
  local cwd = opts.cwd or git.project_root()
  local cmd = opts.cmd or M.detect_cmd(cwd)
  if not cmd or vim.trim(cmd) == "" then
    vim.ui.input({ prompt = "Verification command (e.g. npm test / pytest): " }, function(entered)
      if entered and vim.trim(entered) ~= "" then
        M.verify_and_fix(vim.tbl_extend("force", opts, { cmd = vim.trim(entered) }))
      end
    end)
    return
  end

  log.info("Running verification: " .. cmd)
  M.run(cmd, { cwd = cwd }, function(res)
    if res.code == 0 then
      log.info(string.format("✓ Verification passed: `%s` (%dms)", res.cmd, res.duration_ms))
      M.stop_loop()
    else
      log.warn(string.format("✖ Verification failed (exit %d) — sending failure to agent...", res.code))
      local prompt = M.format_failure_prompt(res)
      backends.send(prompt, { focus = opts.focus == true })
    end
    if opts.on_done then
      pcall(opts.on_done, res)
    end
  end)
end

--- Start a self-healing TDD verify loop: re-runs verify after every agent turn until green or max_retries
---@param opts? { cmd?: string, cwd?: string, max_retries?: integer }
function M.start_loop(opts)
  opts = opts or {}
  local cwd = opts.cwd or git.project_root()
  local cmd = opts.cmd or M.detect_cmd(cwd)
  if not cmd or vim.trim(cmd) == "" then
    vim.ui.input({ prompt = "TDD Verify-Loop command: " }, function(entered)
      if entered and vim.trim(entered) ~= "" then
        M.start_loop(vim.tbl_extend("force", opts, { cmd = vim.trim(entered) }))
      end
    end)
    return
  end

  M.stop_loop()
  local max_retries = tonumber(opts.max_retries) or ((config.options.verify or {}).max_retries) or 3
  M._loop = {
    active = true,
    cmd = cmd,
    cwd = cwd,
    attempt = 0,
    max_retries = max_retries,
  }

  M._augroup = vim.api.nvim_create_augroup("SuperHarnessVerifyLoop", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = M._augroup,
    pattern = "SuperHarnessIdle",
    callback = function()
      if not M._loop.active then
        return
      end
      vim.defer_fn(function()
        if not M._loop.active then
          return
        end
        M._loop.attempt = M._loop.attempt + 1
        if M._loop.attempt > M._loop.max_retries then
          log.warn(string.format("TDD verify loop reached max retries (%d) — pausing.", M._loop.max_retries))
          M.stop_loop()
          return
        end
        log.info(string.format("TDD Loop (%d/%d): re-running `%s`...", M._loop.attempt, M._loop.max_retries, M._loop.cmd))
        M.verify_and_fix({ cmd = M._loop.cmd, cwd = M._loop.cwd, focus = false })
      end, 500)
    end,
  })

  log.info(string.format("Started TDD verify loop (`%s`, max %d retries)", cmd, max_retries))
  M.verify_and_fix({ cmd = cmd, cwd = cwd, focus = false })
end

return M
