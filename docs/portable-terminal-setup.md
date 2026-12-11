# Portable terminal setup

In awesoMux, open **Settings → Advanced** to find the active `config.toml`.
The installed app uses `~/.config/awesomux/config.toml`. Development profiles
have their own directories.

1. Save private backups of the source and destination configs before editing.
   Quit awesoMux on the destination Mac, then merge the settings you want into
   its existing files. Edit keys under existing TOML headers and append only
   missing tables. Keep one definition per key.
2. Copy the visual preferences you want from `[appearance]`, such as
   `theme`, `accent`, `mono_font`, and `font_size`. Install any custom fonts
   on the destination. Copy your app shortcut overrides from
   `[keyboard.shortcuts.<id>]`. Use **Settings → Keys** to check the bindings
   against the destination's keyboard layout and other shortcuts.
3. Transfer any Ghostty theme separately using the steps below. Start awesoMux
   and verify the appearance and shortcuts. To undo the transfer, quit the
   destination app and restore the backed-up settings, including the Ghostty
   theme selection. If you created a Ghostty config for the transfer, move
   it out of the config directory. A theme added under a new name can stay unused.

Leave session snapshots, running sessions and sockets, app preferences and
Keychain credentials on the original Mac. Keep local paths, remote hosts,
agent integrations, permissions and trust settings out of the transfer.
Copy only settings you recognize from each file. Keep unsupported settings
in the original backup so you can recover them later.

A save can preserve ordinary unknown keys inside `[appearance]` and
`[terminal]` and plain unknown top-level TOML tables. Those values have no
effect. Unknown keys in other sections may be dropped. Arrays of tables
(`[[table]]`) can interfere with saving nearby settings. Keep source arrays
in the backup. After a save, compare existing destination arrays and nearby
settings with the backup.

## Use a Ghostty theme

Choose **Settings → Appearance → Terminal background → Ghostty**
(`terminal_background_mode = "ghostty"` in TOML). VoiceOver calls the picker
**Terminal background source**. awesoMux loads the Ghostty configuration
through libghostty. A custom named theme goes in
`$XDG_CONFIG_HOME/ghostty/themes/` (normally `~/.config/ghostty/themes/`) and
is selected with `theme = Theme Name` in `ghostty/config.ghostty`. Check for a
file with that name on the destination before copying. Reuse it if the contents
match. If they differ, save the incoming theme under an unused name and use
that name on the destination's `theme` line. Back up the destination Ghostty
config before editing it. Transfer the theme values you need and leave
source-specific paths and includes behind.

libghostty also reads legacy `ghostty/config` and the Ghostty configuration
under `~/Library/Application Support/com.mitchellh.ghostty/`. Check these
files for conflicting settings. Standalone Ghostty and awesoMux on the same
Mac can share these files. awesoMux applies its own terminal font and size
settings. For awesoMux's bundled Catppuccin or Selenized colors, choose
**Theme** in the same control. Use **Settings → Keys** for
[awesoMux app shortcuts](shortcuts.md).
Ghostty `keybind` entries for app and workspace commands do not migrate those
commands.
