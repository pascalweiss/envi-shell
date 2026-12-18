#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Vivaldi Quick Commands
# @raycast.mode silent

# Optional parameters:
# @raycast.icon 🔎
# @raycast.packageName Vivaldi
# @raycast.description Bring Vivaldi to the front and open Quick Commands (Cmd+E) to jump to a named tab.

# On a machine without Vivaldi, AppleScript would open a "Where is Vivaldi?" picker.
# Report it instead; in silent mode Raycast shows the last output line as a HUD.
if ! open -Ra Vivaldi 2>/dev/null; then
    echo "Vivaldi is not installed"
    exit 1
fi

osascript <<'APPLESCRIPT'
tell application "Vivaldi" to activate
tell application "System Events"
    repeat 40 times
        if frontmost of process "Vivaldi" then exit repeat
        delay 0.05
    end repeat
    keystroke "e" using command down
end tell
APPLESCRIPT
