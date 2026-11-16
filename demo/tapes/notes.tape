# Claude opens files in the editor when asked, and leaves notes in them: asked
# to explain how a cart is totalled, it opens the two files side by side, each
# with notes above the lines its answer is about. `]n` walks through them.
Output notes.gif

Set Shell "bash"
Set FontSize 16
Set Width 1400
Set Height 800
Set Padding 12
Set TypingSpeed 35ms
# vhs captures well under its default 50 frames a second here and plays what it
# got at full rate; at 20 the sleeps below are real.
Set Framerate 20

# The tool runs without asking (it otherwise asks once, like any MCP tool).
# Tool search is off, or the tool's schema is loaded with a ToolSearch call first.
# The default permission mode: auto mode asks to be taught about the machine
# after the first turn, in a dialog.
Hide
Type `cd "$DEMO_PROJECT" && export PATH="$DEMO_PATH" && clear && ENABLE_TOOL_SEARCH=false DEMO_PERMISSION=default DEMO_ALLOWED=mcp__nvim__open_files nvim -u "$DEMO_INIT" src/cart.rs`
Enter
Sleep 1500ms
Type " ac"
Wait+Screen@30s /Claude Code v/
Sleep 2s
Show

Sleep 1s
Type@25ms "Explain how Cart::total adds up a cart: open src/cart.rs and src/pricing.rs side by side, with notes on the lines that matter"
# Time to read the prompt before it is sent.
Sleep 1500ms
Enter

# The reads, then both files in a tab of their own, the notes drawn in them.
Wait+Screen@120s /✻ Claude ·/
Sleep 4s
# The next note, and the one after it.
Type "]n"
Sleep 2500ms
Type "]n"
Sleep 2500ms
# End hold.
Sleep 2s
