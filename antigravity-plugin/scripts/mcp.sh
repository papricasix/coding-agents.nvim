#!/bin/sh
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
exec "${CODING_AGENTS_NVIM_BIN:-nvim}" --headless -u NONE -l "$SCRIPT_DIR/mcp.lua"
