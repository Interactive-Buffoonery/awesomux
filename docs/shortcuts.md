# Keyboard shortcuts

Menu shortcuts below match **[`KeyboardShortcutCatalog`](../Sources/awesoMux/Services/KeyboardShortcutCatalog.swift)** and the **File**, **View**, **Workspace**, and **Pane** commands in [`AwesoMuxApp`](../Sources/awesoMux/App/AwesoMuxApp.swift) — the menu bar reads File · Edit · View · Workspace · Pane · Window · Help. If something drifts, the catalog wins. Users can override menu bindings in **Settings → Keys**; those overrides are stored in `config.toml` under `[keyboard.shortcuts.<id>]` and feed the menu shortcuts plus command-palette catalog.

**Mental model:** one app window; a **workspace** is a sidebar session (tab idiom); a **pane** is a split inside that session. **⌘W** closes the **pane**; on a workspace's last pane it closes the **workspace** instead (soft close, ⇧⌘T reopens)—see [ADR 0002 — Window-close keybinding model](adr/0002-window-close-keybinding-model.md) and its 2026-07-14 amendment. In the empty welcome state (nothing selected), the same shortcut is titled **Close Window** and dismisses the window. By default, awesoMux asks before ⌘W interrupts active agent or terminal activity, whether that closes a pane or the last-pane workspace. To restart a pane's shell in place without closing anything, use the **Restart Shell** command (command palette).

## awesoMux application menu

| Shortcut | Action |
| --- | --- |
| ⌘, | Settings… |
| ⇧⌘, | **Reload Ghostty Configuration** |

Reload re-reads Ghostty configuration and reapplies awesoMux's terminal and
appearance overrides to existing panes without restarting their processes or
clearing scrollback. It also works with no workspace selected and is available
in the command palette. Valid settings apply even when other entries have
parsing problems; a warning shows those diagnostics. If a required awesoMux
override cannot be rebuilt, the running configuration stays in place.

## File

| Shortcut | Action |
| --- | --- |
| ⌘N | **New Workspace** |
| ⌘W | Routes to a compact terminal first: hides the Floating Panel or minimizes the expanded Terminal Companion without ending its process (a minimized Companion corner tab yields ⌘W back to the pane). When both compact surfaces are open and neither is focused, ⌘W acts on the frontmost. Otherwise, closes the focused terminal tab or pane. On a workspace's last pane it closes the workspace (soft close, ⇧⌘T reopens). With no workspace selected it closes the window. May ask before interrupting running work. |

## Workspace menu

Workspace lifecycle, navigation, and notifications. Layout presets live here too: they capture a whole workspace's split arrangement, not one pane (see [ADR 0027](adr/0027-named-checked-in-layout-presets.md)).

| Shortcut | Menu item | Notes |
| --- | --- | --- |
| ⌥⌘N | New Workspace in Current Directory | Disabled if no session selected |
| ⌃⌘N | New Workspace Group… | Disabled while a sheet is open |
| ⇧⌘R | Rename Workspace… | Disabled if no session selected or sheet open |
| ⌥⌘P | **Pin Workspace** / **Unpin Workspace** | Pins the selected workspace to the top of the sidebar, or removes it from the pinned section |
| ⇧⌘W | Close Workspace | Closes the selected session (sidebar row); recoverable via Reopen |
| ⇧⌘T | Reopen Closed Workspace | Restores the most recent eligible closed workspace; the **Recently Closed** submenu reaches older entries |
| ⌥⇧⌘W | Clear Workspace | **Permanent** close: always confirms, no reopen entry, terminates the workspace's sessions |
| ⇧⌘K | Mark Workspace as Seen | Clears notification bookkeeping in the selected workspace while preserving explicit permission/input requests; grants no permission |
| ⌥⌘J | Next Agent Needing Me | Cycles actionable agent panes across workspaces in observed arrival order; leaves focus unchanged when none remain |
| ⌘1…⌘9 | Jump to Workspace 1…9 | Jumps to the corresponding workspace in flattened sidebar order. All nine rows are always present; out-of-range ones are disabled, because SwiftUI claims a chord even when the command is disabled |
| ⇧⌘[ | Previous Workspace | |
| ⇧⌘] | Next Workspace | |

**New Workspace** (⌘N) is in the **File** menu, not here — it replaces the standard New item. **Clear All Notifications** in the Workspace menu has **no shortcut** today. **New Remote Workspace Group…**, **Connect via SSH…**, **Make This Workspace Managed…**, **Manage Worktrees…**, **Save Layout as Preset…**, and **Apply Layout Preset…** are unbound.

## Pane menu

Everything scoped to a pane inside the selected workspace: splits, close/rename, find, resize, focus, movement, and the tab strip.

Choose **Pane → Split Relative to Pane** in a multi-pane workspace to select an existing pane by number and title, then choose where its new neighbor opens. The new pane takes focus and inherits the selected pane’s local launch directory and execution plan. For SSH panes, the remote shell chooses its starting directory. The Pane menu and command palette also offer **Split Left** and **Split Up** for the active pane.

Splitting or closing a terminal pane redistributes space along the affected row or column. Dividers you have resized keep their proportions. A group of panes split in the other direction shares one space in the parent row or column. Use Balance Splits to even out the existing layout explicitly.

| Shortcut | Menu item | Notes |
| --- | --- | --- |
| ⌘D | Split Right | Disabled if no session selected |
| ⇧⌘D | Split Down | Disabled if no session selected |
| ⌘⌥B | Balance Splits | Requires a visible workspace with splits and no active divider drag |
| ⌥⌘R | Rename Pane… | Requires multiple panes |
| ⌘F | Find in Pane | Searches the focused terminal or rendered document. Transcripts include only loaded text. Return / Shift-Return move to the next / previous match. |
| ⇧⌘F | Show Scrollback | Opens the active pane's scrollback dump sheet |
| ⌥⌘T | Open Agent Transcript | Opens the active pane's exact Claude Code, Codex, OpenCode, or Pi session as a read-only document |
| ⌥⌘= | Grow Active Pane | Requires multiple panes |
| ⌥⌘- | Shrink Active Pane | Requires multiple panes |
| ⌥⌘[ | Previous Pane | Requires multiple panes |
| ⌥⌘] | Next Pane | Requires multiple panes |
| ⌥⌘1…⌥⌘6 | Focus Pane 1…6 | All six rows are always present, each disabled past the live pane count. Same reasoning as the ⌘1…⌘9 jump rows — an unrendered row would release its chord. Stops at six because that is already past comfortable pane density; splits themselves are unbounded, and **Previous / Next Pane** reach anything beyond six. Targeting a live pane that is already active still moves keyboard focus into its terminal. A pane covered by its reconnect screen becomes active without focusing the unavailable terminal beneath it. |
| ⌥⌘↑ ⌥⌘↓ ⌥⌘← ⌥⌘→ | Move Pane Up / Down / Left / Right | Moves the active pane to that workspace edge; disabled when the move would be a no-op |
| ⌥⌘S | Swap Pane With Next | Keyboard parity for the center-zone drag-swap |
| ⌃Tab / ⌃⇧Tab | *(no menu item)* | From a terminal with tabs open, leaves terminal input and follows the window's key-view loop. Tab selection controls and document text participate, while plain Tab still belongs to the shell. These non-menu shortcuts cannot be rebound in Settings → Keys. |
| ⌘T | New Shell Tab | Opens another shell in the workspace's tab group. Creates the group beside the active pane when needed. |
| ⌃⌘[ | Previous Tab | Requires multiple tabs |
| ⌃⌘] | Next Tab | Requires multiple tabs |
| ⌃⌘W | Close Tab | Requires at least one tab; the strip's per-tab close control refuses first responder, so this is the keyboard route |
| ⌃⌘R | Resume Agent Session | Stages the selected transcript's exact provider resume command without submitting it. The row stays enabled when a workspace is selected so its chord cannot leak into the terminal; invoking it without a transcript explains what is missing |

*(**Close Pane** is under Pane; its chord is ⌘W via the File-slot binding described in ADR 0002, so the menu row itself carries no key equivalent.)*

### Reading terminal output with VoiceOver

Read All and text navigation cover the visible terminal page. Use the VoiceOver
Actions menu on the terminal to **Read previous page**, **Read next page**, or
**Follow terminal output**. The default Ghostty bindings are Command–Page Up,
Command–Page Down, and Command–End. Find in Pane also brings older matches into
view. Show Scrollback opens a separate snapshot of recent output.

Scrolling back pauses following by default. Scroll to the bottom or use Follow
terminal output to resume. By default, typing into the terminal also returns
to the bottom. Ghostty's `scroll-to-bottom` setting can change that behavior.
Selections are reported when they fit on the visible page as one continuous
range. Copy still uses the full terminal selection.

## View menu

The sidebar trio, the compact terminal surfaces, the command palette, and Session Manager. AppKit appends its own **Enter Full Screen** below these items.

| Shortcut | Menu item | Notes |
| --- | --- | --- |
| ⌃⌘M | Mission Control | Browse workspace layouts, including document splits. Click a terminal pane or use the arrow keys to inspect it. Double-click, Return, or Space opens the selected pane. Escape dismisses the overview. |
| ⌃⌘S | Focus Sidebar | Focuses the shared search field in Workspaces or Agents mode |
| ⌘\\ | Collapse/Expand Sidebar | Collapses to the rail or restores the last non-collapsed width |
| ⇧⌘\\ | Hide/Show Sidebar | Hides the sidebar or restores it persistently |
| ⌘' | **Show Floating Panel** / **Hide Floating Panel** | Per-workspace temporary shell; disabled while a sheet is open. Appends " (running)" when the target workspace's floating slot has work backgrounded |
| ⇧⌘' | **Show Terminal Companion** / **Minimize Terminal Companion** | One terminal companion that keeps its process and directory across workspace switches. ⌘W or the minimize control collapses it to the corner tab; Escape stays available to terminal software. The explicit close control ends it |
| ⌘K | **Show Command Palette** / **Hide Command Palette** | Searches workspaces and actions; disabled while a sheet is open. |
| ⇧⌘S | Session Manager | Shows or hides the Session Manager over the main window; disabled while a sheet is open |

## Keyboard cheatsheet

| Shortcut | Menu item | Notes |
| --- | --- | --- |
| ⌘/ | **Keyboard Shortcuts** | Native Help-menu key equivalent; opens the searchable shortcuts overlay and is disabled while a sheet is open |

The cheatsheet is also reachable from **Settings → Keys → Show cheatsheet**. Its entries are grouped from `KeyboardShortcutCatalog.settingsSections`, so the Settings pane and overlay share the same shortcut source of truth.

## Ghostty config keybinds

awesoMux loads Ghostty config for terminal behavior and appearance, but Ghostty `keybind` entries are not a second awesoMux app-command surface. Use the shortcuts above, the menus, or the command palette for awesoMux app, workspace, and pane actions.

- If a Ghostty `keybind` uses a chord that awesoMux already claims as a menu shortcut, the awesoMux shortcut wins first.
- If a non-colliding Ghostty `keybind` reaches libghostty and emits an app/window/workspace action such as `new_tab`, `new_split`, `toggle_fullscreen`, `open_config`, or `reload_config`, awesoMux claims and ignores it by design. See [ADR 0020](adr/0020-ghostty-app-actions-are-not-an-awesomux-command-surface.md).

## Modifier legend

| Symbol | Key |
| --- | --- |
| ⌘ | Command |
| ⌥ | Option |
| ⇧ | Shift |
| ⌃ | Control |

## Reading documents by keyboard

Use Control-Tab to leave terminal input and reach the tab strip. Tab
through the titles to enumerate documents, then press Return or Space to select one.
Selecting a tab yourself, including with Control-Command-[ or
Control-Command-], moves keyboard and VoiceOver focus to its text. Documents
opened by an agent preserve terminal focus. Use normal text navigation and
selection keys to read and copy; Tab and Shift-Tab leave the text viewer.

In branch changes, scroll the document to pin a file heading. The pinned heading
is also a keyboard stop: Return or Space scrolls its original heading into view
and toggles its fold, then returns focus to the text.
