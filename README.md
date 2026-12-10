# super-harness.nvim 🚀

**The universal Neovim harness & bidirectional orchestrator for CLI-based AI agents.**

Run, switch, feed rich editor context to, broadcast across, and review file edits from **any** CLI AI agent — **Google Antigravity** (`agy`), **Claude Code** (`claude`), **Aider** (`aider`), **Goose** (`goose`), **Codex** (`codex`), **Gemini CLI** (`gemini`), **OpenCode** (`opencode`), **Amp** (`amp`), **Copilot CLI** (`copilot`), **Kiro** (`kiro-cli`), **Cursor Agent** (`cursor-agent`), **Cline** (`cline`), **Pi** (`pi`), or **any custom CLI/script**.

See [`SPEC.md`](./SPEC.md) for the full architectural specification.

---

## ✨ Key Capabilities

- **Universal Agent Adapter Engine**: Built-in adapters for 13+ CLI agents with `$PATH` auto-detection, aliases (`agy` → `antigravity`), native `--resume`/`--continue`/`--model`, adapter-specific file references (`@path:L10-L20` vs `/add path`), bracketed paste protection, per-TUI `submit_delay_ms`, and live output `status_detector` (`idle`, `thinking`, `executing`, `awaiting_input`, `errored`).
- **Pluggable Execution Backends**: Built-in Neovim PTY (`nvim_term`), detached **Tmux** (`tmux`), and **Zellij** (`zellij`).
- **Ergonomic Layouts & Smart Modal Escape**: `drawer` (right/left), `bottom`, `float`, `tab`, `background`, and `detached` layouts, fullscreen zoom (`<leader>az` / `<M-z>`), single `<Esc>` passthrough to agent TUIs with `<Esc><Esc>` / `<M-Esc>` to exit terminal mode, and `gf` inside harness output to jump directly to `file:line` in your code window.
- **Multi-Dimension Context Pipeline & Context Tray**: Collect or stage active files, visual ranges, Treesitter enclosing functions/classes, LSP diagnostics (buffer/workspace), git diffs (staged/unstaged), open buffers, and quickfix lists with live token estimates.
- **Inline Cursor-Anchored Ask & Edit Mini-Bar (`<leader>ak`)**: Cursor `Cmd+K`-style floating prompt anchored right above your selection or enclosing function, with target line highlights, live `@` completion, in-place animated editing spinner, and automatic inline hunk review without leaving your code buffer.
- **Git Worktree-Isolated Arena / Swarm Mode (`<leader>aW` / `:SuperHarness arena`)**: Race multiple agents (e.g. Antigravity vs Claude vs Codex) simultaneously in isolated git worktrees mirrored from your current workspace state, inspect unified diffs side-by-side, and apply the winning solution back into your repo with a rewindable checkpoint.
- **Self-Healing Auto-Verify TDD Loop (`<leader>aV` / `:SuperHarness verify-loop`)**: Auto-detects your project test runner (`tests/run_tests.sh`, `npm test`, `cargo test`, `pytest`, `go test`, `make test`), runs tests asynchronously, automatically feeds failing tracebacks back to your agent, and optionally loops until tests pass.
- **Floating Markdown Prompt Composer (`<leader>ap`)**: Write prompts with Vim motions, live insert-mode `@` file/buffer/token & `/` slash-command fuzzy autocomplete, automatic unsent draft preservation, follow-up prompt queueing (`<C-e>` / `:Queue`) that auto-dispatches on idle, inline `@`-token expansion (`@file`, `@sel`, `@scope`, `@diag`, `@wdiag`, `@diff`, `@staged`, `@bufs`, `@qf`, `@term`, `@log`, `@test`, `@img`, `@changes`, `@tray`), `<C-r>` prompt history search, `<C-t>` token picker, `<C-p>` template library, `<C-s>` send, and `<C-b>` broadcast.
- **Multi-Agent Q&A Transcripts (`<leader>aq`), Workspace Session Restore (`:SuperHarness restore`), Quick Session Cycle (`]a`/`[a`), & Interactive Palette (`<leader>a?`)**: Native collapsible Q&A parsers for Antigravity, Claude Code, and Codex JSONL transcripts, one-command workspace restore, instant session cycling, and a live executable cheatsheet.
- **Active Buffer Sync Shield**: Pre-prompt auto-flush (`:update`), recursive + per-buffer `uv.fs_event` libuv file watcher (reliable on Linux inotify), cached/async git lookups, cursor/fold-preserving `:checktime` hot-reload, and side-by-side conflict diff guard when unsaved edits collide with agent disk writes.
- **Native Review, Checkpoints & Hunk Diff Engine**: Per-prompt **git shadow-tree checkpoints** (zero impact on your real `.git/index`) for one-key time-travel rewind (`<leader>au` / `:SuperHarness rewind`), in-buffer gutter signs + virtual badges for agent hunks (`<leader>a]`/`<leader>a[` jump, `<leader>av` preview, `<leader>ay` accept hunk, `<leader>aU` revert hunk), live editable side-by-side diffsplit (`ga`/`gr` hunk actions, `a`/`r`/`e`/`U`), quickfix change-list (`]f`/`[f`), and PR-style queued inline review comments (`<leader>ac` → `<leader>aC`) rendered inline via extmarks.
- **Bundled Bidirectional RPC, `nvim-cli` & Zero-Dependency MCP Server (`bin/nvim-mcp`)**: Ships `bin/nvim-cli` and `bin/nvim-mcp` (pure LuaJIT, cross-platform) plus `lua/harness_neovim/` natively with semantic LSP RPC endpoints (`lsp_definition`, `lsp_references`, `lsp_hover`, `lsp_symbols`)! Every spawned harness PTY automatically receives `$NVIM` and `bin/` on `$PATH`. Run `:SuperHarness install-cli` to also install `nvim-cli` and `nvim-mcp` to `~/.local/bin`.
- **Hot-Reloadable (`:SuperHarnessReload`)**: Cleanly unloads modules, stops libuv watchers, and re-applies config without restarting Neovim.

---

## 📦 Installation (`lazy.nvim`)

```lua
{
  "pkshrestha/super-harness.nvim",
  dir = vim.fn.expand("~/git/super-harness.nvim"),
  lazy = false,
  opts = {
    default_adapter = nil, -- auto-detects first installed agent
    ui = {
      layout = "drawer", -- "drawer" | "bottom" | "float" | "tab" | "background" | "detached"
    },
    sync = {
      auto_save_on_send = true,
      silent_autoread = true,
      fs_watch = true,
      conflict_action = "diff",
    },
  },
  config = function(_, opts)
    require("super_harness").setup(opts)
  end,
}
```

### Lualine Component

```lua
{
  function() return require("super_harness").statusline() end,
  cond = function() return require("super_harness").statusline() ~= "" end,
}
```

---

## 🧪 Testing & Health

```bash
bash tests/run_tests.sh
```

Inside Neovim, run `:checkhealth super_harness`.
