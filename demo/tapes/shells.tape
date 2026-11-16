# What an agent's shell commands did, in the agents view: a rename done with
# sed lists the files it changed, with the change itself; a check whose output
# the agent filters with grep shows, live, what the command printed before the
# filter.
Output shells.gif

Set Shell "bash"
Set FontSize 16
Set Width 1400
Set Height 800
Set Padding 12
Set TypingSpeed 35ms
# Lower than vhs's default 50, so frame capture keeps up and the GIF plays at
# the pace the sleeps below set.
Set Framerate 20
Set PlaybackSpeed 1.2

# Off camera: open the view on the empty project and start an agent that may
# run sed and make, and nothing else.
Hide
Type `cd "$DEMO_PROJECT" && export PATH="$DEMO_PATH" && clear && DEMO_PERMISSION=acceptEdits DEMO_TOOLS=Bash,Read DEMO_ALLOWED='Bash(sed *),Bash(make *),Read' nvim -u "$DEMO_INIT"`
Enter
Sleep 1500ms
Type " aA"
Wait+Screen@30s /in this project yet/
Type "a"
Wait+Screen@30s /accept edits on/
# Longer than the key badge stays up, so the recording does not open on it.
Sleep 2500ms
Show

Sleep 1s
Type "/rename-price"
# Time to read the command's description in the CLI's menu.
Sleep 1500ms
Enter

# The rename lands in Changes and Activity; then the check starts. (Activity's
# row cuts its description short to make room for the newest output line, so
# the cue is the call in the terminal.)
Wait+Screen@90s /make check 2>&1/
Sleep 1500ms

# Out of the terminal and round to Activity, where the running check is the
# top row, its newest line beside it.
Ctrl+\
Ctrl+N
Sleep 700ms
Tab
Sleep 350ms
Tab
Sleep 1500ms

# Open it: what make prints before grep, as it prints it, until it ends. The
# float's rule says the same while it runs and after, so the cue is the last
# stage, cargo's own build, and a few seconds for the tests.
Type "gg"
Enter
Wait+Screen@60s /Compiling acme-shop/
Sleep 4s
# The end: cargo's whole report, and below it what grep let through.
Type "G"
Sleep 3500ms
Type "q"
Sleep 1200ms

# The rename: a file it changed, under the command, opens as that change.
Down
Sleep 700ms
Enter
Sleep 3500ms
Type "q"
Sleep 1200ms

# Changes: both files, counted.
Tab
Sleep 2500ms
# End hold.
Sleep 2s
