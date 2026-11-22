# Probe Harnesses (`docs/probe-harnesses.md`)

## Probing `claude` CLI (PTY & Headless)

- Strip `CLAUDE*` env vars (especially `CLAUDE_CODE_CHILD_SESSION` and `CLAUDE_CODE_SSE_PORT`) and set `CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1`, `DISABLE_AUTOUPDATER=1`, and keep `USER` (required for macOS Keychain lookup).
- For fake API keys, set `CLAUDE_CODE_MAX_RETRIES=0` to avoid 401 retry loops.
- Put positional prompts _before_ variadic flags like `--allowedTools`.
- Folder trust dialogs default to "No, exit": wait for `Enter to confirm`, send Down until `❯ Yes, I trust` appears, then Enter. Clean up temporary entries in `~/.claude.json` and `~/.claude/projects/` afterwards.
- Avoid `vim.wait` nested inside a `vim.wait` callback in headless drivers, and avoid `:redraw` or `nvim_buf_delete` on agent terminal buffers in headless Neovim 0.12.2 (causes segfaults; exit with `jobstop` + `qa!`).
- Check `readlink ~/.local/bin/claude` after any probe that overrides `XDG_DATA_HOME`.

## Probing `agy` CLI

- Run against a fake local SSE endpoint using `GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:<port>`, `GEMINI_API_KEY=<any>`, and a fake `HOME` with `~/.gemini/antigravity-cli/settings.json` (`modelProvider: "gemini"`, `colorScheme: "terminal"`, `trustedWorkspaces`).
- Empty `tools` list in a request indicates the title generator.
- When `agy` updates, re-capture `tests/fixtures/antigravity/` and run `mise run format`.
