local log = require("super_harness.utils.log")

local M = {}

M.defaults = {
  -- Default active agent adapter ("antigravity" | "claude" | "aider" | "goose" | "codex" | "gemini" | "opencode" | ... | nil for auto-detect)
  default_adapter = nil,

  -- Priority order when auto-detecting installed CLI agents
  preferred_order = {
    "antigravity",
    "claude",
    "codex",
    "gemini",
    "opencode",
    "aider",
    "goose",
    "amp",
    "copilot",
    "kiro",
    "cursor",
    "cline",
    "pi",
  },

  -- Execution backend ("nvim_term" | "tmux" | "zellij")
  backend = "nvim_term",

  -- Window UI & Layout options
  ui = {
    layout = "drawer", -- "drawer" | "bottom" | "float" | "tab" | "background" | "detached"
    drawer = {
      position = "right", -- "right" | "left"
      width = 0.40,
    },
    bottom = {
      height = 0.35,
    },
    float = {
      width = 0.85,
      height = 0.85,
      border = "rounded",
    },
    winblend = 0,
    auto_insert = true,
    nvim_prompt = false, -- opt-in: use Neovim editable prompt buffer (full Vim keybindings & :commands)
    prompt_composer = {
      layout = "float", -- "float" | "bottom" (docked split below harness)
      height = 8,
      submit_in_normal_cr = true, -- press <CR> in Normal mode to send prompt
      clear_key = "<C-x>", -- quick clear all prompt text (in addition to Vim motions like ggdG / :Clear)
      history_key = "<C-r>", -- fuzzy-search previous prompts (Telescope/Snacks/select) to recall & edit
      queue_key = "<C-e>", -- queue follow-up prompt to auto-dispatch when agent finishes current turn
      save_draft = true, -- preserve unsent draft text if Prompt Composer is closed without sending
      autocomplete = true, -- live @file/@token and /slash completion popup while typing
    },
    changes_sidebar = {
      enabled = false, -- opt-in: show live side panel of files changed per prompt
      position = "left", -- "left" | "right"
      width = 34,
      auto_open = true, -- automatically open sidebar on prompt changes when enabled = true
      show_all_turns = true, -- keep previous prompt turns collapsible in sidebar
    },
    transcript_default_collapsed = false, -- start Q&A transcript turns collapsed for compact overview
    picker = "auto", -- "auto" | "snacks" | "telescope" | "select"
    icons = {
      harness = "󰚩",
      idle = "●",
      thinking = "◐",
      executing = "⚙",
      awaiting_input = "▲",
      errored = "✖",
      exited = "○",
      tray = "󰆧",
      comment = "",
      queue = "󰔟",
    },
  },

  -- Key ergonomics & smart escaping
  default_keymaps = true,
  keymaps = {
    toggle = "<leader>aa",
    toggle_float = "<leader>aA",
    toggle_layout = "<leader>am",
    pick_layout = "<leader>aM",
    new_session = "<leader>an",
    select_session = "<leader>aS",
    hud = "<leader>ah",
    qa_transcript = "<leader>aq",
    inline_edit = "<leader>ak",
    compose = "<leader>ap",
    send_selection = "<leader>as",
    send_file = "<leader>af",
    send_diagnostics = "<leader>ad",
    send_diff = "<leader>aD",
    tray_stage = "<leader>at",
    tray_open = "<leader>aT",
    prompt_library = "<leader>al",
    prompt_history = "<leader>aH",
    broadcast = "<leader>ab",
    arena = "<leader>aW",
    verify = "<leader>aV",
    help = "<leader>a?",
    review_changes = "<leader>ar",
    changes_sidebar = "<leader>ag",
    rewind = "<leader>au",
    next_hunk = "<leader>a]",
    prev_hunk = "<leader>a[",
    accept_hunk = "<leader>ay",
    revert_hunk = "<leader>aU",
    preview_hunk = "<leader>av",
    accept_diff = "<leader>aY", -- quick-accept pending file edit diff / approval from anywhere
    deny_diff = "<leader>aN", -- quick-deny pending file edit diff / approval from anywhere
    add_comment = "<leader>ac",
    delete_comment = "<leader>aX",
    dispatch_comments = "<leader>aC",
    slash_commands = "<leader>a/",
    resume = "<leader>aR",
    zoom = "<leader>az",
    kill = "<leader>ax",
    smart_escape = "<M-Esc>",
    quick_edit = "<M-x>", -- quick-open Neovim Prompt Composer from inside a harness terminal (Terminal & Normal mode)
    insert_ref = "<M-r>", -- insert originating [filename] file ref (@path/to/file) inside a harness terminal
    toggle_ref = "<M-t>", -- toggle originating [filename] reference on/off in harness terminal & Prompt Composer
  },

  -- Context formatting options
  context = {
    include_filepath = true, -- include file path/line reference (e.g. @path/to/file.lua:L10-L20) with context snippets
    include_line_numbers = true,
    ref_only_for_files = true,
    ref_only_for_selection = true, -- send compact summary (e.g. "[Copied 12 lines from @file.lua:L10-L21]") instead of pasting all lines
    keep_source_file_ref = true, -- track originating open file as [filename] badge in harness window & Prompt Composer
    auto_attach_ref_in_composer = true, -- automatically prepend active [filename] reference (@path/to/file) when sending from Prompt Composer
    auto_send_selection_on_focus = true, -- automatically attach recent visual selection when switching to a SuperHarness buffer
    auto_send_selection_timeout_ms = 5000, -- max age (ms) of visual selection to auto-attach on focus
    treesitter_expand = true,
    max_context_lines = 1000,
    bracketed_paste = true,
    auto_submit = false, -- when sending raw context without a prompt, paste into agent input without pressing Enter
    track_prompt_changes = true, -- track file changes per prompt when sending prompts/context to agents
    token_budget_warn = 32000,
    clear_tray_on_send = true,
  },

  -- Buffer synchronization & safety (Buffer Sync Shield)
  sync = {
    auto_save_on_send = true,
    silent_autoread = true,
    fs_watch = true,
    conflict_action = "diff", -- "diff" | "ask" | "keep_buffer"
  },

  -- Review, checkpoints & inline extmarks
  review = {
    inline_hunks = true, -- show subtle gutter signs & virtual badge for agent-edited hunks
    inline_comments = true, -- render queued review comments inline as virtual lines & signs
    checkpoints = true, -- capture git shadow-tree checkpoint before each prompt turn for instant rewind
    edit_diff = {
      enabled = true, -- native Neovim diff for file edits requiring approval (non-auto mode)
      auto_open = true, -- automatically open diff when agent asks for file edit approval
      auto_open_when_visible = true, -- also open native diff even when the harness pane is visible on the side
      layout = "tab", -- "tab" | "split" | "inline" (in-buffer virtual diff preview)
    },
  },

  -- Session & telemetry behavior
  session = {
    idle_threshold_ms = 2500,
    auto_submit = true,
    start_in_project_root = true,
    queue_when_busy = false, -- when true, sending while agent is thinking/executing auto-queues the prompt
    persist = true, -- remember project sessions for :SuperHarness restore
  },

  -- Auto-verify TDD test/build loop
  verify = {
    cmd = nil, -- auto-detects project test runner if nil (or override in .superharness.lua)
    max_retries = 3,
    timeout_ms = 60000,
  },

  -- Bidirectional RPC & built-in nvim-cli (formerly harness-use-neovim)
  rpc = {
    enabled = true,
    auto_start_server = true,
    set_terminal_env = true,
    inject_nvim_socket = true,
    prepend_cli_to_path = true, -- Automatically expose bundled bin/nvim-cli inside every spawned harness PTY
    set_editor_env = true, -- Set EDITOR/VISUAL to bundled nvim-cli-editor so CLI external-editor shortcuts open in host Neovim
    bin_install_dir = vim.fn.expand("~/.local/bin"),
    write_live_context = true,
  },

  -- Native IDE WebSocket Protocol Server (Claude Code / VS Code lockfile + live selection_changed + openDiff)
  ide = {
    enabled = true,
    port = 0, -- 0 = OS-assigned ephemeral localhost port
    lock_dir = "~/.claude/ide",
    write_lock = true,
    ide_name = "Neovim (SuperHarness)",
  },

  -- Zero-latency agent lifecycle hook bridge (PreToolUse / PostToolUse / Notification / Stop -> $NVIM RPC)
  hooks = {
    enabled = true,
  },

  -- Prompt templates & history
  prompts = {
    custom = {},
    history_max = 200,
    history_file = vim.fn.stdpath("state") .. "/super_harness/history.json",
  },

  -- Adapter overrides or custom agent definitions
  adapters = {},

  -- Notifications & statusline
  notifications = {
    enabled = true,
    notify_on_complete = true,
    notify_on_attention = true,
    auto_open_on_attention = true, -- Automatically pop open a prompt/window when the agent needs permission/input
    attention_style = "neovim", -- "neovim" (native Neovim floating popup) | "terminal" (open raw harness PTY)
    attention_layout = "float", -- Layout used when attention_style == "terminal" ("float" | "drawer" | "bottom" | "tab" | nil)
    when = "unfocused", -- "unfocused" | "hidden" | "always"
    desktop = true, -- send OS notification via notify-send / osascript when available
    click_action = true, -- clickable desktop notifications (notify-send -A) to open/focus the session
    focus_terminal_on_click = true, -- focus Neovim's host terminal window (e.g. Hyprland) when clicking a notification
    cooldown_ms = 3000,
    sound = false,
  },

  -- Load repo-local .superharness.json / .superharness.lua
  project_config = true,
  debug = false,

  -- Optional toggleable Markdown debug log (writes to <repo>/.log/super-harness.md when enabled)
  logging = {
    enabled = false, -- off by default; toggle live with :SuperHarness log on|off|toggle|open|clear
    dir = ".log", -- folder relative to project root (or absolute path)
    filename = "super-harness.md",
    git_exclude = true, -- auto-add dir to .git/info/exclude so git status stays clean
    max_size_kb = 1024, -- auto-reset when exceeding size cap
  },
}

M.options = vim.deepcopy(M.defaults)

--- Load project-local overrides from .superharness.json or .superharness.lua
---@param root? string
---@return table
function M.load_project_config(root)
  local dir = root or vim.fn.getcwd()
  local json_path = dir .. "/.superharness.json"
  local lua_path = dir .. "/.superharness.lua"

  if vim.fn.filereadable(json_path) == 1 then
    local decoded = log.read_json(json_path)
    if type(decoded) == "table" then
      return decoded
    end
  end
  if vim.fn.filereadable(lua_path) == 1 then
    local chunk, err = loadfile(lua_path)
    if chunk then
      local ok, res = pcall(chunk)
      if ok and type(res) == "table" then
        return res
      end
    elseif err then
      log.warn("Failed to load .superharness.lua: " .. tostring(err))
    end
  end
  return {}
end

--- Validate and normalize user options
---@param opts? table
---@return table
function M.setup(opts)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  if merged.project_config then
    local proj = M.load_project_config()
    if next(proj) ~= nil then
      merged = vim.tbl_deep_extend("force", merged, proj)
    end
  end
  log.debug_enabled = merged.debug == true
  log.configure_file_log(merged.logging)
  M.options = merged
  return M.options
end

return M
