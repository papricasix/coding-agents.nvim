#!/bin/sh
# Hands an Antigravity hook payload to the Neovim that launched the CLI, and
# does nothing in an Antigravity started anywhere else.
#
# The CLI runs hooks one at a time and waits for each, so this returns at once:
# the payload is kept in a file and a detached process delivers it. Nothing is
# printed. A hook that watches must leave stdout empty: output is read as the
# hook's answer, and `{}` from a PreToolUse hook denies the call (1.5.13).
if [ -z "${CODING_AGENTS_NVIM_SERVER:-}" ]; then
  exit 0
fi
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
PAYLOAD="$(mktemp "${TMPDIR:-/tmp}/claudecode-agy-hook.XXXXXX")" || exit 0
cat >"$PAYLOAD"
(
  "${CODING_AGENTS_NVIM_BIN:-nvim}" --headless -u NONE -i NONE -n -l "$SCRIPT_DIR/hook.lua" "$PAYLOAD" >/dev/null 2>&1 </dev/null
  rm -f "$PAYLOAD"
) >/dev/null 2>&1 </dev/null &
exit 0
