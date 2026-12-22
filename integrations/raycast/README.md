# Raycast

[Raycast](https://www.raycast.com) is the launcher on the Mac. envi uses it for one thing:
global hotkeys that run small scripts, through Raycast's
[Script Commands](https://github.com/raycast/script-commands).

`script-commands/` holds those scripts. Raycast keeps its settings in its own encrypted
database, so neither the script directory nor the hotkeys can be configured from here. There
is no `init.sh` for that reason: nothing would run at shell start.

## Setting up a machine (once)

1. Raycast Settings, sidebar entry **Script Commands** (or type `script` into the settings
   search). Click `+` next to **Script Folders** and choose
   `~/.envi/integrations/raycast/script-commands` (Cmd+Shift+G in the file dialog takes a
   path, Cmd+Shift+. shows hidden folders such as `.envi`).
2. The scripts appear further down under **Script Commands**. Click **Add Hotkey** in a
   script's row and press the shortcut. If one is missing, run "Reload Script Commands".
3. On the first run macOS asks whether Raycast may control "System Events" (Automation)
   and may need Accessibility access for Raycast. Allow both.

A new script added to `script-commands/` shows up in Raycast on its own after a
`git pull`; only its hotkey has to be assigned by hand.

## Scripts

| Script | What it does | Suggested hotkey |
|---|---|---|
| `vivaldi-quick-commands.sh` | Brings Vivaldi to the front and opens Quick Commands (Cmd+E), so a tab can be found by its custom name from anywhere, tabs in stacks included | Ctrl+Opt+E |

Why a script rather than the Vivaldi extension from the Raycast store: the extension reads
tabs through AppleScript (`title of tab`), which returns the page title, not the name given
to a tab in Vivaldi. Quick Commands searches the custom names.

Avoid a bare Cmd+E as the global hotkey: many apps use it ("Use Selection for Find", eject
in Finder), and Raycast would take it from all of them. Opt+E alone is the acute accent dead
key on a German layout.
