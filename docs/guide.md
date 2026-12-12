# awesoMux field guide

awesoMux is a terminal for Mac.

## Your first workspace

A workspace is one row in the sidebar. It holds terminals and documents in panes. Start with two shells, one for a server and one for commands.

### Install awesoMux

You need an Apple Silicon Mac running macOS 15 or later. [Download the DMG](https://github.com/Interactive-Buffoonery/awesomux/releases/latest), open it and drag awesoMux to Applications. If you use Homebrew, run this instead.

```sh
brew install --cask interactive-buffoonery/tap/awesomux
```

### Open two shells side by side

![The welcome goose above the choices Keep my Ghostty background and Use an awesoMux theme.](https://awesomux.app/assets/img/first-workspace.png "If you already use Ghostty, you can keep its background. Otherwise setup starts with Appearance.")

1. Open awesoMux. Pick a theme and a sidebar. You can skip agent setup and come back to it in **Settings → Agents**.
2. Choose **Create first workspace**. If you’ve already finished setup, press `⌘N`.
3. Press `⇧⌘R` and name the workspace **Pond Map**.
4. In the terminal, change to your project directory. Press `⌘D` to open a second shell to the right.

You should see one workspace in the sidebar and two prompts. Run `pwd` in each pane to check the directory. To run setup again, click **?** at the bottom of the sidebar.

### Where to go next

- [Arrange four panes](#panes-and-splits) for a server, a diff, tests and logs.
- [Connect a coding agent](#coding-agents) and jump to a question.
- [Keep a process running](#sessions-and-recovery) when you quit awesoMux.

## Workspaces and groups

Use a workspace for one task. Use a group for related workspaces. In Pond Map, the map preview and release notes each get their own row.

![The Workspaces sidebar with four rows in Pond Map and three in Field Guide.](https://awesomux.app/assets/img/sidebar.webp "Select a row to open it. The map preview row holds four panes.")

### Group a project

1. Choose **Workspace → New Workspace Group…** (`⌃⌘N`). Name the group **Pond Map** and choose a color.
2. Drag related workspaces into the group. To add a workspace there, open the menu beside **+** and choose the group.
3. Use `⇧⌘R` to rename a workspace, or `⌥⌘P` to pin one you visit often.

Press `⌥⌘N` to open another workspace in the current directory. Press `⇧⌘[` or `⇧⌘]` to move between workspaces. The first nine also have numbered shortcuts, `⌘1` through `⌘9`.

### Find a workspace

Press `⌃⌘S` to search the sidebar. Clear the search to bring back previews. Press `⌘\` to collapse the sidebar to a narrow strip or `⇧⌘\` to hide it. Press the same shortcut again to bring it back.

In the sidebar footer, use **Show agent preview** to check on agents without leaving Workspaces. Select a preview row to jump to its pane. In Agents, **Show workspace preview** also lets you reach ordinary terminals.

Use the separate sidebar switch to change views. Set **Settings → Appearance → Sidebar → Default sidebar** to choose which opens next time.

### See every layout in Mission Control

Press `⌃⌘M`. Click a terminal once or use the arrow keys to inspect it. Press Return or Space to open that pane, or double-click it. Escape takes you back to where you started.

![Mission Control shows Pond Map and Field Guide with the offline tiles terminal selected and a four-pane map preview beside it.](https://awesomux.app/assets/img/mission.webp "Documents help you recognize a layout. Pick a terminal to jump into it.")

## Panes and splits

Each terminal pane has its own shell. Split a workspace when you want to watch one command while typing another.

![Four panes show a development server, a Git diff summary, passing tests and a live count of geese at Willow Pond.](https://awesomux.app/assets/img/splits.webp "Keep the server above the tests on the left. Use the right side for changes and live sightings.")

### Make a four-pane layout

1. Start with one terminal. Press `⌘D` to split right.
2. With the right pane active, press `⇧⌘D` to split down.
3. Click the left pane and press `⇧⌘D` again.
4. Drag a divider to make room for long lines. Press `⌥⌘B` to **Balance Splits** if you want even sizes again.

When you add or close a pane, awesoMux shares the space along that row or column. Dividers you’ve moved keep their proportions.

### Put the next pane where you want it

Choose **Pane → Split Relative to Pane**, pick a pane by number and title, then choose a side. The new pane takes focus. For the active pane, **Split Left** and **Split Up** are also in the Pane menu.

- Rename the active pane with `⌥⌘R`. This helps when several panes run the same command.
- Move focus with `⌥⌘[` and `⌥⌘]`, or jump to panes 1 through 6 with `⌥⌘1` through `⌥⌘6`.
- Press Option and Command with an arrow key to move a pane to that edge. Use `⌥⌘S` to swap it with the next pane.

If a pane needs more room, focus it and choose **Move Pane to New Workspace** in `⌘K`. To put it back, look for **Return Pane to Source Workspace**.

### Reuse the layout

Choose **Workspace → Save Layout as Preset…** in a local terminal workspace. The preset lives in `.awesomux/layouts/` in your project. You can check the JSON file into Git.

**Workspace → Apply Layout Preset…** creates a new workspace with that arrangement. You’ll get fresh shells. Commands, running processes, SSH connections and documents stay out of the preset.

### Keep a small terminal handy

Press `⌘'` for a **Floating Panel** that belongs to this workspace. To keep a small terminal with you as you switch workspaces, press `⇧⌘'`.

With the small terminal in front, `⌘W` hides the workspace panel or tucks the shared terminal into a corner tab. Its shell keeps running. Use the close button to end it.

## Commands and search

Press `⌘K` to open the command palette. Type a workspace name to switch to it, or search for an action by what you want to do.

### Look up a command

Type `>review` to see review actions only. Choose **Show Branch Changes**, **Open Pull Request** or **Open Agent Transcript**. [Review code and transcripts](#code-and-transcripts) explains what each one opens.

If a shell gets stuck, look for **Restart Shell**. It replaces the shell in that pane, so check what’s running before you restart it.

### Run a short command

Try `pwd` in the palette. When awesoMux finds an executable and no matching workspace or action, it offers **Quick Run**. Check the selected result before pressing Return.

| Shortcut | Where the command runs |
| --- | --- |
| `Return` | Show brief output in a notification |
| `⌘Return` | Run in the floating panel |
| `⇧⌘Return` | Run in a new tab |

### Find a line that scrolled past

Press `⌘F` to search the active terminal. If the output keeps moving, press `⇧⌘F` for **Show Scrollback**. This captures the available lines at that moment.

Press `⌘F` in the snapshot, type a word and step through matches. Select and copy the lines you need. Close and reopen the snapshot for newer output.

## Coding agents

Use the Agents sidebar to find the terminal waiting for an answer. Leave the honk detector running while you check on the map.

![The Agents sidebar puts offline tiles under Needs You with a permission request and honk detector under Working.](https://awesomux.app/assets/img/agents.webp "Codex is waiting for permission. Claude Code is still working.")

### Connect an agent

1. Install the command-line tool you use. awesoMux recognizes **Claude Code**, **Codex**, **OpenCode**, **Pi**, **Grok** and **Antigravity**.
2. In **Settings → Agents**, enable your provider. If you see **Install**, use it to add the status integration. Review the changes before confirming.
3. Open a new shell in your project and start the agent as usual. Switch to **Agents** in the sidebar footer.

The integration reports activity to awesoMux. If you can run the agent but its status is missing, check the installation for that provider in **Settings → Agents** and start a fresh session.

If several Codex panes show the wrong status, try `codex --no-daemon` for a more accurate view per pane. A session started this way may stop when its terminal closes. Use the normal shared server for `codex agents` and remote control.

### Answer the next question

Press `⌥⌘J` to jump to the next agent that needs you, even in another workspace. Read the request in its terminal and answer there. **Mark Workspace as Seen** clears notifications while leaving open questions and permission requests for you to answer.

![The offline tiles pane asks to download 36 map tiles for Willow Pond. The sidebar still shows the honk detector working.](https://awesomux.app/assets/img/hero.webp "Check the command and destination in the terminal before you decide.")

Click a status heading to fold that section. You can tuck away **Idle & Waiting** and leave **Needs You** open.

### Start another agent

In **Agents**, click **+** and choose a group under **New Agent in**. This opens a new shell in that group. Start the agent you want there.

For a command you use often, save a named setup in **Settings → Agents**. Enter the absolute path to the executable and add each argument separately. Keep credentials out of the arguments. Choose the enabled setup from `⌘K` to open a new tab in the active local directory.

## Markdown review

Open the plan beside the terminal that’s doing the work. Leave feedback on a sentence and the agent can find the exact passage in the file.

### Open a local document

Press `⌘O` and choose a `.md` or `.markdown` file up to 2 MiB. You can also click a Markdown link in terminal output or press `⌘K` and choose **View Files**.

Use `⌃⌘[` and `⌃⌘]` to switch document tabs. Close just the document with `⌃⌘W`. To read remote files, see [SSH workspaces](#ssh-workspaces).

### Suggest a change

![The Comment editor on the sentence Sort sightings by honk volume suggests Loudest honks first.](https://awesomux.app/assets/img/notes.webp "Ask a question with Comment or propose exact wording with Replace.")

1. Select the text you want to discuss.
2. Choose **Comment**, **Replace** or **Delete**. For a replacement, type the wording you want.
3. Save with `⌘Return`. For feedback about the whole file, use **Add Document Note**.

**Saving feedback changes the Markdown file.** awesoMux writes markers around the passage so the comments travel with the file. Check the diff before committing it.

### Hand the review to an agent

Choose **Send to Agent** and check the prompt. Send puts the prompt in the adjacent agent’s terminal. Press Return there when you’re ready. The bundled Claude Code plugin includes a skill for reading and resolving these notes.

For **Codex**, choose **Copy for Codex**, review the prompt and click **Copy**. Paste it into Codex yourself, then submit it.

## Code and transcripts

Press `⌘K` and type `>review`. Choose the branch diff to see what changed, the pull request to check its status or the transcript to see how the agent got there.

### Choose a worktree

From a local Git project, choose **Workspace → Manage Worktrees…**. Use **New Worktree** to work on another branch alongside the current one. **Open** puts an existing checkout in a new workspace. **Focus** takes you to one that’s already open.

The branch name in the path bar follows changes in that checkout. Right-click it for **Copy Branch**. To open the project in an editor, turn on **Settings → Workspaces → Show Open in IDE** and choose **Open in IDE…** from the palette.

### Check a branch

In a local Git checkout, choose **Show Branch Changes**. Check the comparison branch at the top of the document. The diff starts at the common ancestor and includes committed changes and edits to tracked files. Look at `git status` separately for untracked files.

The diff is a snapshot. Open the command again after further edits.

### Open a pull request

Sign in to the GitHub CLI (`gh`) on your Mac. In the local repository, choose **Open Pull Request**. If you have linked worktrees, select the branch and path the agent used. Your shell stays in its current directory.

Checks show their state when the snapshot opened. If the pull request is missing, check the repository and branch in the message and try the other worktree.

### Read or resume a conversation

With the agent’s pane active, press `⌥⌘T` to open its transcript as a read-only document. An ordinary shell may have no conversation to open.

For earlier work, choose **Browse Project Transcripts** in the command palette. It finds recent Claude Code and Codex conversations for the current project, even after the agent has stopped.

To continue a supported conversation, select its transcript and press `⌃⌘R`. Review the resume command in the terminal and press Return to run it.

## Sessions and recovery

A restored layout can look exactly as you left it, even if the server in it stopped. Two settings control what comes back.

| Setting | Default | What it does |
| --- | --- | --- |
| General → Restore workspaces | On | Reopens your workspaces and their layouts at launch. |
| Terminal → Keep sessions running in the background | Off | Lets new local terminal sessions keep running when you quit. |

### Leave a command running

1. Turn on **Settings → Terminal → Keep sessions running in the background**.
2. Open a **new** local pane or workspace. Existing shells keep the behavior they started with.
3. Start your server there. Leave **Restore workspaces** on so awesoMux can reconnect when you return.

awesoMux includes `amx` for this. You don’t need tmux. Restarting your Mac ends local processes. For a job that should survive losing your SSH connection, use a [named remote session](#keep-a-remote-job-running).

### Reopen a workspace

Press `⇧⌘T` to reopen the last closed workspace, or choose **Workspace → Recently Closed** to pick one from the last 24 hours. A process can reattach only if it’s still running.

`⌘W` closes the active pane. On the last pane it closes the workspace. `⇧⌘W` closes a whole workspace at once. **Clear Workspace** is permanent and ends its sessions.

### Find a background session

Press `⇧⌘S` for **Session Manager**. Open a live workspace, restore a closed one or recover a session that’s still running without its workspace. Check the session name and directory before using **Clean up**.

If you want idle sessions removed automatically, set **Auto-clean up at launch** and the idle time in **Settings → Terminal**.

## SSH workspaces

For a one-off connection, run `ssh` in a terminal as usual. For a workspace that remembers its destination, choose **Workspace → Connect via SSH…**. Enter your SSH host or alias. OpenSSH handles sign-in.

### Group work on a remote machine

Choose **Workspace → New Remote Workspace Group…**. Give it a name and enter the host. New workspaces in this group connect there. Managed SSH needs background sessions, so **Enable and Create** turns that setting on if needed.

![New Remote Workspace Group with Pond Map Staging as the name and goose@staging.example.com as the host.](https://awesomux.app/assets/img/ssh.webp "Use your own SSH destination in Host. The group name only appears in awesoMux.")

To move an existing connection into a managed workspace, choose **Workspace → Make This Workspace Managed…**. This reconnects, so finish any work that depends on the current connection first.

### Open a remote link on your Mac

Leave **Remote session name** empty and approve the helper installation when offered. Check **Settings → Workspaces → Managed SSH → Open remote web links on your Mac**.

Programs that use `BROWSER` can now ask to open a page on your Mac. Check the destination and URL before choosing **Open Link**. **Copy Link** lets you inspect it first. A link to `localhost` opens on your Mac.

### Keep a remote job running

Install `amx` or `zmx` on the remote host for your SSH user. In **Connect via SSH…**, enter a short **Remote session name** such as `pond-build`. Connect again with the same host, user and name to reattach after a dropped connection.

The remote machine owns this session. A restart there can end it. Named sessions skip the helper, so they lack remote agent status and browser forwarding.

### Read a file over ordinary SSH

Choose **File → Set Remote File Context…**. Select a host alias from your SSH config and set the remote project directory. Click a Markdown filename in the terminal and confirm the host and path to read a snapshot.

The directory stays fixed. Update it if you change directories or hosts. **Refresh** asks before fetching another copy.

### Fix missing terminal features

New managed connections use `xterm-256color` for compatibility. For full Ghostty support on a host, open `⌘K` in an SSH pane and choose **Set Up Ghostty Terminal on Remote Host…**. Review the destination, approve setup and start a new connection.

## Appearance and settings

Press `⌘,` to open Settings. Use **Appearance** to change the theme, accent, font and sidebar. The default terminal font is **Hack Nerd Font Mono**. **OpenMono Nerd** is also included.

### Use your Ghostty colors

1. Set **Appearance → Terminal background** to **Ghostty**.
2. Choose the theme in your Ghostty configuration.
3. Press `⇧⌘,` for **Reload Ghostty Configuration**. This keeps your running commands and scrollback.

Choose **Theme** in the same control to go back to awesoMux colors. To stop the spinning activity circles, turn off **Animate activity indicators**. You’ll still see the status icons and counts.

### Change a shortcut

Open **Settings → Keys** and find the action you want. Set app commands here, including workspace and pane shortcuts. Press `⌘/` to check your current bindings.

### Open executable files from Finder

Move awesoMux to its permanent location. Choose **Settings → General → Default terminal → Make awesoMux the default terminal**. macOS may ask you to confirm the change.

When you open a Unix executable or executable `.command` file from Finder, awesoMux asks before running it in a new local workspace. This leaves ordinary `.sh` source files and other apps’ terminal preferences alone.

### Move preferences to another Mac

Find the active `config.toml` in **Settings → Advanced**. The installed app uses `~/.config/awesomux/config.toml`. Back up both files, quit awesoMux on the destination Mac and merge just the keys you need under `[appearance]` and `[keyboard.shortcuts.<id>]`.

Move custom fonts and Ghostty themes separately. Leave host details, trust settings, credentials and session data on the original Mac.

## Automation

From a local terminal, you can address a specific pane by its ID. This is useful when a script needs to put logs next to the shell you’re using.

### Open a split from a script

Run this inside a local awesoMux pane. The example assumes the release app is in Applications. macOS may ask you to allow Automation.

```sh
cli=/Applications/awesoMux.app/Contents/Resources/awesomux-pane
"$cli" --profile production split "$AWESOMUX_PANE_ID" right --preserve-focus
```

The command opens a pane on the right and leaves focus where it was. The result is JSON. Save the returned `paneID` if you want to select that new pane later.

- For the other directions, use `left`, `up` or `down`. Omit `--preserve-focus` to focus the new pane.
- To focus the original pane, run `"$cli" --profile production select "$AWESOMUX_PANE_ID"` from the original shell.
- Use the UI identifier in `AWESOMUX_PANE_ID`. `ZMX_SESSION` names a background session.
- If you get `outcome_unknown`, inspect the layout before retrying. The split may already exist.

### Read output from a background session

In a local pane with background sessions enabled, the shell has a path to the bundled `amx` executable and a session name. Use them together to read the last 50 lines.

```sh
env -u ZMX_SESSION_PREFIX "$AWESOMUX_AMX" history "$ZMX_SESSION" | tail -n 50
```

If the output is empty, check the pane. A session that doesn’t respond in time can return no text even when the command succeeds.

### Open Terminal Browser on the right

Install [Terminal Browser](https://terminal-browser.com/) separately. Add its executable path to the existing `[terminal]` section of `~/.config/awesomux/config.toml`. For the default installation, the section looks like this.

```toml
[terminal]
terminal_browser_executable = "~/.local/share/terminal-browser/app/bin/terminal-browser"
```

Relaunch awesoMux. With **Keep sessions running in the background** off, open a new local workspace in a directory you own and run this command.

```sh
terminal-browser open https://example.com --split right
```

This allows processes in that pane to request a browser split with the configured executable. Remove the setting and relaunch to turn it off.

## Keyboard shortcuts

These are the defaults. Press `⌘/` to search the shortcuts in your app, including any changes you’ve made in **Settings → Keys**.

**⌘** Command · **⌥** Option · **⇧** Shift · **⌃** Control

### Workspaces

| Action | Shortcut |
| --- | --- |
| New workspace | `⌘N` |
| New workspace in this directory | `⌥⌘N` |
| New group | `⌃⌘N` |
| Rename workspace | `⇧⌘R` |
| Pin or unpin | `⌥⌘P` |
| Jump to a workspace | `⌘1` to `⌘9` |
| Previous or next workspace | `⇧⌘[` or `⇧⌘]` |
| Close workspace | `⇧⌘W` |
| Reopen closed workspace | `⇧⌘T` |
| Session Manager | `⇧⌘S` |
| Mission Control | `⌃⌘M` |

### Terminal panes

| Action | Shortcut |
| --- | --- |
| Split right or down | `⌘D` or `⇧⌘D` |
| Balance splits | `⌥⌘B` |
| Rename pane | `⌥⌘R` |
| Grow or shrink | `⌥⌘=` or `⌥⌘-` |
| Previous or next pane | `⌥⌘[` or `⌥⌘]` |
| Swap with next pane | `⌥⌘S` |
| Find in pane | `⌘F` |
| Show scrollback | `⇧⌘F` |
| Close pane or last workspace | `⌘W` |
| Floating Panel | `⌘'` |
| Small terminal across workspaces | `⇧⌘'` |

### Agents and documents

| Action | Shortcut |
| --- | --- |
| Next agent needing me | `⌥⌘J` |
| Mark workspace as seen | `⇧⌘K` |
| Open agent transcript | `⌥⌘T` |
| Resume agent session | `⌃⌘R` |
| Open Markdown file | `⌘O` |
| Previous or next document | `⌃⌘[` or `⌃⌘]` |
| Close document tab | `⌃⌘W` |

### App and sidebar

| Action | Shortcut |
| --- | --- |
| Command palette | `⌘K` |
| Search the sidebar | `⌃⌘S` |
| Collapse or expand sidebar | `⌘\` |
| Hide or show sidebar | `⇧⌘\` |
| Settings | `⌘,` |
| Reload Ghostty configuration | `⇧⌘,` |
| Keyboard shortcuts | `⌘/` |
