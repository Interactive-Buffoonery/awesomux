# awesoMux field guide

awesoMux is a macOS terminal built on libghostty. This guide covers local and SSH workspaces, coding agents, code review and automation.

## Quick start

Install with Homebrew or [download the DMG](https://github.com/Interactive-Buffoonery/awesomux/releases/latest). Requires macOS 15 or later on Apple Silicon.

```sh
brew install --cask interactive-buffoonery/tap/awesomux
```

### First launch

Choose whether to open the sidebar on **Workspaces** or **Agents**. You can configure [agent integrations](#coding-agents) during setup or later in **Settings → Agents**. Select **Create first workspace** to open a terminal.

![The welcome goose above the choices Keep my Ghostty background and Use an awesoMux theme.](https://awesomux.app/assets/img/first-workspace.png "If awesoMux finds a Ghostty config, it offers to keep your terminal background. Otherwise setup starts with Appearance.")

### Work in an existing checkout

| Task | Action |
| --- | --- |
| Run tests beside the code you’re editing | [Split right](#panes-and-splits) with `⌘D` or down with `⇧⌘D`. |
| Open a separate layout in the same directory | Press `⌥⌘N` for **New Workspace in Current Directory**. |
| [Check out a second branch](#choose-a-worktree) | Press `⌘K`, type `>create worktree` and press `Return`. |
| Review a plan beside an agent | Open the [Markdown file](#markdown-review) with `⌘O`. |

To keep local processes running **after you quit awesoMux**, enable [background sessions](#leave-a-command-running) before starting them.

## Workspaces and groups

Workspace groups are the collapsible sections in the **Workspaces** sidebar. In the screenshot, **Pond Map** groups four workspaces that share a checkout. Selecting **map preview** brings all four of its panes into view.

![Pond Map contains offline tiles, map preview, release notes and pin clustering. The selected map preview workspace shows a pane count beside its path.](https://awesomux.app/assets/img/sidebar.webp "The number beside Pond Map counts workspaces. The number beside the path in map preview counts panes.")

### Group a project

Create a group with `⌃⌘N` (**Workspace → New Workspace Group…**). Drag existing workspaces into it or right-click a workspace and choose **Move to Group…**. To create a workspace in a specific group, choose the group from the menu beside **+**.

`⌘N` creates a workspace. `⌥⌘N` uses the active terminal’s directory. Rename the workspace with `⇧⌘R` or pin it to the top of the sidebar with `⌥⌘P`.

### Find a workspace

Press `⌃⌘S` to search the sidebar. Switch workspaces with `⇧⌘[` and `⇧⌘]`, or jump directly to the first nine with `⌘1` through `⌘9`. Hover over a workspace with multiple panes to select a specific pane from its preview.

In the sidebar footer, **Show agent preview** adds agent activity below your workspaces. **Show workspace preview** does the reverse in the Agents sidebar. Search temporarily hides these previews.

Use the footer switch to change views, or set **Settings → Appearance → Sidebar → Default sidebar** for the next launch. `⌘\` collapses the sidebar to a strip of icons. `⇧⌘\` hides it.

### See every layout in Mission Control

Press `⌃⌘M`. Click a terminal once or use the arrow keys to inspect it. Press Return or Space to open that pane, or double-click it. Escape takes you back to where you started.

![Mission Control shows Pond Map and Field Guide with the offline tiles terminal selected and a four-pane map preview beside it.](https://awesomux.app/assets/img/mission.webp)

## Panes and splits

Split the active pane to the right with `⌘D` or down with `⇧⌘D`. A local split inherits the source pane’s launch directory. For an SSH split, the remote shell determines the starting directory. Splitting a named remote session starts a separate session on the same host.

![Four panes show a development server, a Git diff summary, passing tests and a live count of geese at Willow Pond.](https://awesomux.app/assets/img/splits.webp "The map preview workspace in Pond Map. Each side has its own horizontal divider.")

### Make a four-pane layout

To reproduce the layout above, split right (`⌘D`), then split down (`⇧⌘D`). Focus the left pane and split down again.

Adding or closing a pane redistributes space along that row or column. Dividers you’ve dragged keep their proportions. Press `⌥⌘B` to **Balance Splits** across the layout.

### Target a specific pane

**Pane → Split Relative to Pane** lists existing panes by number and title. Choose the source pane and a direction. Focus moves to the new pane. **Split Left** and **Split Up** also work directly on the active pane.

- In a split layout, rename the active pane with `⌥⌘R`.
- Move focus with `⌥⌘[` and `⌥⌘]`, or jump to panes 1 through 6 with `⌥⌘1` through `⌥⌘6`.
- Use `⌥⌘` with an arrow key to move the active pane to that edge, or `⌥⌘S` to swap it with the next pane.

To isolate a running pane, open the command palette (`⌘K`) and choose **Move Pane to New Workspace**. **Return Pane to Source Workspace** moves it back.

### Terminal and document tabs

Press **⌘T**, choose **Pane → New Shell Tab**, or find **New Shell Tab** in the command palette. The first tab opens beside the active pane. Use **+** in the tab strip to open another shell, a Markdown file, branch changes or a pull request. With an SSH pane active, choose **New Remote Terminal** to open a shell on that host. It uses the same ⌘T shortcut. Choose **New Local Terminal** to open a tab in your Mac’s home directory. In a [named remote session](#keep-a-remote-job-running), each new tab gets its own persistent shell.

Use `⌃⌘[` and `⌃⌘]` to switch tabs, and `⌃⌘W` to close the selected tab. `⌘W` also closes a focused terminal tab and warns about running activity. Hidden tabs keep their shells and scrollback. Attention appears on the tab and in the sidebar. Pane focus shortcuts skip hidden tabs.

With at least two tabs, choose **Show Side by Side** from the tab strip’s **+** menu, the **Pane** menu, or the command palette to show the selected tab below the terminal. **Move Back to Tabs** returns it to its original position. Previous Tab, Next Tab, and Close Tab operate on the strip while the moved tab is visible.

Splitting from a terminal tab creates a pane beside the tab group. In a narrow window the group can stack above or below the other pane. The saved split stays as you set it.

### Reuse the layout

**Workspace → Save Layout as Preset…** writes `.awesomux/layouts/<name>.json` at the Git root, or in the working directory outside a repository. Check **Destination** before saving. If the name is taken, press `Return` or `Esc` to edit it, or `⌘Return` to replace the saved layout. Choose **Reveal in Finder** in the save notice to locate the file. Commit the file to share the layout.

**Workspace → Apply Layout Preset…** opens the saved splits in a new workspace in the current group. Each pane starts a fresh local shell. Presets exclude commands, SSH connections and documents.

### End a session

In **View → Session Manager**, choose **End session** to review the session and what will be lost. For a live or detached session, press `Return` or `Esc` to cancel. Choose **End Session** or press `⌘Return` or Command–keypad Enter to stop the shell and discard its scrollback.

### Floating panel

`⌘'` toggles a terminal over the current workspace without changing the split layout. With the **Floating Panel** in front, `⌘W` hides it and leaves its process running. The close button ends the session.

## Commands and search

`⌘K` searches workspaces and app commands. Prefix a query with `>` to restrict results to commands and exclude shell executables.

### Look up a command

For example, `>review` lists **Show Branch Changes**, **Open Pull Request** and **Open Agent Transcript**. A plain `review` can match an executable on your path. See [Code and transcripts](#code-and-transcripts) for the three review views.

**Restart Shell** replaces the active shell in place. This can interrupt a running command but preserves the pane’s position.

### Run a short command

Enter a command such as `git status --short` in the palette. **Quick Run** appears when awesoMux can resolve the executable, no workspace matches and no enabled app command starts with the query.

| Shortcut | Quick Run behavior |
| --- | --- |
| `Return` | Show brief output in a notification |
| `⌘Return` | Run in the floating panel |
| `⇧⌘Return` | Run in a new tab |

### Search live output or a scrollback snapshot

`⌘F` searches the active terminal. For fast-moving logs, `⇧⌘F` (**Show Scrollback**) freezes a copy of the current scrollback while the process continues.

In the VoiceOver Actions menu, choose **Read previous page** or **Read next page** to review terminal output. Choose **Follow terminal output** to return to the bottom.

Press `⌘F` in the snapshot to step through matches and copy lines. Reopen the snapshot to include newer output.

## Coding agents

The **Agents** sidebar groups sessions by status across workspaces. Press `⌥⌘J` to focus the next pane waiting for input or permission.

![The Agents sidebar puts offline tiles under Needs You with a permission request and honk detector under Working.](https://awesomux.app/assets/img/agents.webp "Codex is waiting for permission. Claude Code is still working.")

### Connect an agent

awesoMux recognizes Claude Code, Codex, OpenCode, Pi, Grok and Antigravity CLIs.

In **Settings → Agents → Agent integrations**, turn on the provider. Choose **Enable** or **Install** for its status integration. If you use multiple config directories, choose **Add folder…** where available and enable each one separately. Start a new session and switch to **Agents** in the sidebar footer.

### Update a status plugin

When a status plugin update is available, choose **Plugin update available** in the sidebar to open **Settings → Agents**. Choose **Update** next to the plugin or **Update…** to review the provider’s installation steps. **Repair** is for a broken installation.

**Automatically update status plugins** is off by default. Turn it on to update verified OpenCode and Pi installations and Claude Code plugins loaded directly from awesoMux. Automatic updates require one config folder and an unchanged installation. Restart open OpenCode and Pi sessions after updating. For Codex, Grok and Antigravity, choose **Update…** and review the provider’s steps. Approve changed hooks in Codex. After a Claude Code update, run `/reload-plugins` in open sessions or restart them.

If awesoMux can’t verify the files, it leaves them in place. If Claude loads the plugin from another folder, manage that copy in Claude. To reinstall the awesoMux copy, back up local changes and remove the plugin. Once no other profile uses the folder shown under **Plugin source**, move it to a safe location. Choose **Check status**, then **Enable**.

Pi 0.80.4 or later reports when a run has settled. The sidebar stays active during automatic retries and queued follow-ups. Earlier versions still report each turn at `agent_end`.

### Diagnose missing status updates

Run this in the affected local pane to check whether it can write to its event file.

```sh
"${AWESOMUX_AGENT_HOOK:-awesoMuxAgentHook}" --health-check
```

If the check passes but the sidebar still isn’t updating, check that the agent’s hooks are enabled for the config folder you’re using.

**Codex with multiple panes.** A shared `codex app-server` can run hooks with another pane’s environment. awesoMux falls back to reading status from visible output in that case. Run `codex --no-daemon` for per-pane hooks. The session may end when the terminal closes. Use the shared server for `codex agents` and remote control.

### Handle permission requests

When awesoMux offers to notify you about background work, **Continue** opens the macOS permission prompt. **Not Now** pauses automatic requests for this launch. You can still request permission in setup.

**Needs You** lists pending questions and approvals. Press `⌥⌘J` repeatedly to cycle through them in arrival order. **Mark Workspace as Seen** (`⇧⌘K`) clears notifications. Pending requests stay open until you respond.

![The offline tiles pane asks to download 36 map tiles for Willow Pond. The sidebar still shows the honk detector working.](https://awesomux.app/assets/img/hero.webp "Selecting offline tiles opens the Codex prompt in its original workspace.")

Click a status heading to collapse it. For example, collapse **Idle & Waiting** to keep outstanding requests in view.

### Launch agents with saved arguments

In **Agents**, **+ → New Agent in** opens a terminal in the selected group. Start the CLI there, or save a launch configuration for commands you use repeatedly.

1. Choose **Settings → Agents → Launch setups → Add Agent Setup…**.
2. Name the setup, choose a provider, enter the absolute executable path and add each argument separately. Use a wrapper script for environment variables. Keep credentials out of saved arguments.
3. Press `⌘K` and choose the setup by name. It opens a new tab in the current directory. Launch setups work only in local workspaces.

awesoMux waits for a shell prompt before starting the agent. This requires shell integration and Ghostty’s default `confirm-close-surface = true`.

## Markdown review

Review a Markdown file alongside the agent that wrote it. awesoMux saves annotations in the file itself, so the agent can read the exact passage and the proposed change from the checkout.

### Open a local document

`⌘O` opens a `.md` or `.markdown` file up to 2 MiB. The file picker starts in the active pane’s working directory when available. Markdown links in terminal output open in awesoMux. To browse the project alongside the terminal, choose **View Files** in `⌘K`.

Switch document tabs with `⌃⌘[` and `⌃⌘]`. `⌃⌘W` closes the current document tab. [Remote files](#read-a-file-over-ordinary-ssh) open as read-only snapshots.

### Suggest a change

![The Comment editor on the sentence Sort sightings by honk volume suggests Loudest honks first.](https://awesomux.app/assets/img/notes.webp "Ask a question with Comment or propose exact wording with Replace.")

Select a passage, choose **Comment**, **Replace** or **Delete**, and save with `⌘Return` or Command–keypad Enter. **Replace** and **Delete** record proposed edits. The original passage remains in the file. Use **Add Document Note** for feedback on the whole plan.

In the Git diff, `<mark>` identifies the selected passage and an adjacent `<!-- AMX … -->` comment stores the annotation. Resolving it adds `status=resolved`. Remove the annotation if you want the markers out of the commit.

### Hand the review to an agent

**Send to Agent** opens an editable prompt. **Send** places it in the associated terminal, where you press Return to submit it. The bundled Claude Code plugin includes a skill for reading and resolving annotations.

With Codex, the action is **Copy for Codex**. Review the prompt, click **Copy** and paste it into the intended Codex session.

## Code and transcripts

Type `>review` in the command palette (`⌘K`) to inspect a branch diff, GitHub pull request or agent transcript alongside the terminal.

### Choose a worktree

From a local Git repository, press `⌘K`, type one of these commands and press `Return`.

| Command | Action |
| --- | --- |
| `>create worktree` | Open the **New Worktree** form for an existing branch or a new branch from `origin/main`. |
| `>open worktree` | Choose an existing checkout. |
| `>manage worktrees` | Open the worktree manager, also available under **Workspace → Manage Worktrees…**. |

Use **Open in** to choose **New Workspace**, **Split Right** or **Split Down**. **Focus** jumps to a checkout that’s already open.

The branch name in the path bar follows changes in that checkout. In a narrow window, click the ellipsis (**More repository details**) to see the branch, change count, pull request or CI status when they no longer fit. Right-click the branch for **Copy Branch**. To open the project in an editor, turn on **Settings → Workspaces → Show Open in IDE** and choose **Open in IDE…** from the palette.

### Check a branch

**Show Branch Changes** opens a **Local** diff. Choose **Branch + edits** to see commits on this branch plus staged and unstaged edits to tracked files. The comparison starts at the merge base of `HEAD` and the displayed ref. awesoMux looks for `origin/HEAD`, then tries `origin/main`, `origin/master`, `main` and `master` in order.

Choose **Working tree** to compare staged and unstaged edits with `HEAD`. Open **Untracked Files** to preview an individual text file. Local comparisons work offline and leave the index alone.

Use **Show file browser** to jump between files or **Find** to search the patch. Click a file header to fold it. While this pane is active, awesoMux watches HEAD, the index and up to 12 files in the diff. If you switch branches, the old comparison stays visible until you choose **Refresh** to follow the terminal. Use **Refresh** for newly changed files or a larger patch, too.

### Connect GitHub accounts

In **Settings → Source Control**, select the GitHub.com profile or choose **Add Profile** for another account or GitHub Enterprise host. To change an existing profile, select it and choose **Edit**. Sign in with GitHub CLI first. Choose **Test Connection**, check the host and login, then choose **Use** for that account.

If you use separate GitHub CLI configurations, set the executable, configuration folder and proxy under **Advanced**. For proxied connections, enter a DNS name for the GitHub host. The proxy itself can use a local IP address. Choose the native GitHub CLI executable on this Mac. For a shell alias, enter the underlying executable and its settings separately. HTTP, HTTPS and SOCKS5 proxies are supported. To get help with an unverified connection, choose **Copy Setup Prompt** and paste it into an agent on this Mac, outside SSH. Credentials stay in GitHub CLI's store.

**Downgrading with SOCKS5** — awesoMux 0.32.0 cannot load any connections if one uses SOCKS5. Before downgrading, open **Settings → Source Control** in the newer version. Select each SOCKS5 profile and choose **Remove**. Leave the other profiles in place. If you already downgraded, quit the older version and reopen the newer version to do this. Reopen the older version and check **Match a remote** before using a repository that required the proxy. Keep using the newer version for repositories that still need SOCKS5.

Use **Match a remote** to check which connection a Git URL selects. If two profiles share a host, add a repository mapping to the intended profile. You can also map an SSH nickname to the repository's actual host and owner. An ambiguous match stops the lookup.

**Manual only** is the default. Right-click the branch and choose **Refresh Pull Request and Workflow** to check the pull request and the latest workflow run for that branch. **Automatic** permits lookups when you work in a visible repository. Views share requests. Each app launch starts a fresh rolling limit of 90 automatic HTTP attempts per hour for each host and account. Provider pauses survive a restart. You can still review local changes offline.

### Open a pull request

Open a pull request link in terminal output to choose **Open in awesoMux** or **Open in Browser**. You can remember the choice for that host and change it in **Settings → Source Control → Issue and pull request links**. A right-click on a recognized link offers both destinations when the terminal app lets awesoMux handle the click.

In an ordinary SSH session, choose **Pane → Open Pull Request** to paste a full HTTPS pull request URL. The Mac uses its verified Source Control account. You don't need a local checkout or managed SSH. Links to specific comments or files still open in your browser.

For a host you haven't connected, choose **Link PR** to save the link on the agent card without signing in, or **Set Up Connection…** to link it and open Source Control settings. For a new host, check the prefilled host and enter your connection details. Choose **Save**, **Test Connection**, then **Use** for the expected account. Click the linked PR to open it.

In **Agents**, choose **Link PR** beside a detected pull request, or right-click the card and choose **Link PR…** to paste a URL. Right-click the card and choose **Link another PR…** to add a PR from any repository or host. Detecting or linking a URL doesn't fetch the PR.

With one linked PR, click the badge to show or close its tab. With several, click the badge to choose a repository and PR number or **Link another PR…**. A checkmark shows which PR is visible. Choose it again to close its tab. Right-click the card or press Control-Return with the card focused to open a PR in the browser, copy its URL or unlink it. Unlinking leaves an open tab alone. Links belong to the current terminal pane. Only open PR tabs are restored after a restart.

Click the PR number in the path bar or choose **Pane → Open Pull Request** in a local terminal. The description opens beside your terminal and you can keep typing in the shell. With linked worktrees, start in the checkout the agent used. If the branch has no clear match, enter the PR URL for that repository or its upstream. A number also works when there's only one possible repository.

Expand **Checks** or **Discussion** to see details. Use **Refresh** for an update. With **Automatic** enabled in Source Control settings, updates pause while the pane is hidden or the app is inactive or idle.

The tab stays with that PR when you switch branches. Opening the same PR again selects its existing tab. awesoMux saves the PR reference and your place in the tab without saving a copy of the description or discussion. After a restart, use **Load Pull Request** to reload a tab in manual mode.

### Read a GitHub issue

Choose **GitHub Issue…** from the **+** tab menu, the **Pane** menu or the command palette. Paste a full HTTPS issue URL, or enter its number when the active checkout is on a branch with one target repository. Issue links in the terminal share the per-host **Issue and pull request links** setting. For a GitHub Enterprise repository, configure its host in **Source Control**.

The tab shows the issue, its read-only task list, and a **Discussion** section that loads comments in pages. Use **Refresh**, **Copy Link**, or **Open on GitHub** at the top of the tab. An issue number that belongs to a pull request opens the pull request tab instead. If an issue moved, use **Open Destination**.

Choose **Show Side by Side** to read an issue below the terminal. Reopen the same issue to select its existing tab. After a restart, awesoMux restores the tab and your reading position. With **Automatic** refresh it reloads the issue with its saved connection. With **Manual only**, choose **Load Issue**. If you change accounts, reopen the issue to use the new connection.

### Review published changes

Select **Changes** on the PR tab. **Published** shows the commits under review, even while you edit the same files locally. When both commits are available, awesoMux can compare them locally. Otherwise it asks the provider for the patch. A restored Changes tab waits for you to choose **Load Changes**. After a push, use **Load Latest** to switch to the new commits.

**Mark Reviewed Locally** saves a checkpoint on this Mac. It leaves the PR and its approval state unchanged. Open **Since last look** and choose **Since review** for the changes since that checkpoint, **First seen** to revisit the original comparison, or **Compare pushes** to compare the first head you saw with the current head. If the base or history changed, check the notice above the patch.

### Edit a PR and answer comments

Use **Edit Description** to change the Markdown. Choose **Preview** to check it, then **Save Changes** to send it to GitHub. If the description changed while you were writing, compare the versions before saving again.

Expand **Discussion** to quote a comment or **Reply** in a code thread. Use **Resolve Thread** or **Reopen Thread** to change its status. You can also open a thread from the corresponding line in **Changes**. **Draft for Agent** prepares a quote you can edit and copy. Paste it into the agent yourself when you're ready.

Check the account and repository before posting. Drafts stay in memory, so copy unfinished work before quitting. If a submission has an unknown result, check GitHub before allowing another attempt.

### Submit a review

Choose **Review** in the PR tab to open the review sheet. Use **Close** to keep your draft while you read more of the PR, then **Resume review** to continue. To include a line comment, select the old line number for a deletion or the new line number for an addition or unchanged line in a complete published diff. Each draft stays with the commit it describes. After a push, **Earlier Draft** lets you return to unfinished feedback.

Choose **Comment**, **Approve** or **Request changes** as your permissions allow. Select **Preview review**, check the account, PR number, commit and comments, then choose **Submit Review**. If the result is uncertain, use **Check Status** before trying again.

### Merge a pull request

Choose **Merge…** in the PR tab to see GitHub's current checks and merge options. Check the account, target branch and commit. Select an available method and confirm, or choose **Join queue** if the repository requires it. A queued PR still has to finish on GitHub.

Turn off **Customize commit message** to use GitHub’s default. Turn it back on to recover your edits for the same method and revision while the PR stays open in awesoMux and the connection stays unchanged.

If the branch changes, review the new revision before confirming again. If GitHub doesn't confirm the outcome, select the merge status in the footer and choose **Check status**. While the result is unknown and the commit is unchanged, awesoMux blocks another request for this PR for the rest of the session. Check the PR on GitHub before trying again.

### Read or resume a conversation

`⌥⌘T` opens a read-only transcript for the active Claude Code, Codex, OpenCode or Pi session when awesoMux can identify it.

Press `⌘F` in a Markdown document or transcript to search its displayed text. Return moves to the next match and Shift-Return moves to the previous one. Transcript search covers only loaded turns.

For earlier work, choose **Browse Project Transcripts** in the command palette. It finds recent Claude Code and Codex conversations for the current project, even after the agent has stopped.

Select a supported transcript and press `⌃⌘R` to stage the provider’s resume command in the terminal. Press Return to run it.

## Sessions and recovery

Layout restoration and process persistence are independent. By default, awesoMux reopens your workspaces on launch. To reconnect to the same running processes after quitting, enable background sessions before you start them.

| Setting | Default | What it does |
| --- | --- | --- |
| General → Restore workspaces | On | Reopens your workspaces and their layouts at launch. |
| Terminal → Keep sessions running in the background | Off | Lets new local terminal sessions keep running when you quit. |

### Leave a command running

Enable **Settings → Terminal → Keep sessions running in the background**, then start the command in a new local pane. Existing panes keep their current mode. Leave **Restore workspaces** on for automatic reattachment at launch.

The bundled `amx` process keeps the session alive while awesoMux is closed. Restarting the Mac ends local sessions. To survive an SSH disconnect, use a [named remote session](#keep-a-remote-job-running).

### Reopen a workspace

Press `⇧⌘T` to reopen the last closed workspace, or choose **Workspace → Recently Closed** to pick one from the last 24 hours. A process can reattach only if it’s still running.

`⌘W` closes the active pane. On the last pane it closes the workspace. `⇧⌘W` closes a whole workspace at once. **Clear Workspace** is permanent and ends its sessions. If awesoMux can’t confirm a session ended, it tells you, so you can check Session Manager.

### Find a background session

Press `⇧⌘S` for **Session Manager**. The available action depends on whether awesoMux can match a running session to a workspace.

- **Open** focuses a pane in an existing workspace.
- **Restore** reattaches to a recently closed layout.
- **Recover** opens a surviving session in a new single-pane workspace.

Use **Clean up** to end a session. **Pin** keeps a session safe from automatic cleanup.

Automatic cleanup is off by default. To enable it, turn on **Auto-clean up at launch** and set **Minimum session age** in **Settings → Terminal**. Age starts when the session starts. At launch, awesoMux removes only idle, disconnected, unpinned sessions that have reached that age and are outside your workspaces and reopen history. Cleanup pauses when workspace restore is off, a recovery warning is unresolved, or awesoMux can’t read your pins. If you see a pin warning, check `~/Library/Application Support/awesoMux/daemon-pins.json` and restore it from a backup if needed.

## SSH workspaces

Run `ssh` directly for an ad hoc connection. **Workspace → Connect via SSH…** saves the destination with the workspace and uses your OpenSSH config, keys and host aliases.

| Connection | Use it for |
| --- | --- |
| Plain `ssh` | Existing shell scripts, custom flags and [remote Markdown snapshots](#read-a-file-over-ordinary-ssh). |
| Managed SSH with the helper | Activity status, file transfers and [opening web links on your Mac](#open-a-remote-link-on-your-mac). |
| Named remote session | [Reattaching to a running process](#keep-a-remote-job-running) after a disconnect. |

Over plain `ssh`, awesoMux estimates Claude Code and Codex activity from their on-screen controls. If the controls are hidden or change, the sidebar can show the previous status.

### Group work on a remote machine

Set the destination in **Workspace → New Remote Workspace Group…**. New workspaces in the group connect to that host. If background sessions are off, **Enable and Create** turns them on for managed SSH.

![New Remote Workspace Group with Pond Map Staging as the name and goose@staging.example.com as the host.](https://awesomux.app/assets/img/ssh.webp "Pond Map Staging is the sidebar label. Host accepts an SSH alias or a user and hostname.")

**Workspace → Make This Workspace Managed…** converts an ordinary SSH workspace by reconnecting. Finish or detach jobs that depend on the current connection first.

### Open a remote link on your Mac

Leave **Remote session name** empty and approve the helper installation on the host. Enable **Settings → Workspaces → Managed SSH → Open remote web links on your Mac** and reconnect if you changed the setting.

Programs that honor `BROWSER` can request a URL in your Mac’s default browser. The confirmation shows the SSH destination and URL. Choose **Open Link** or **Copy Link**.

Browser forwarding opens a URL. It doesn’t create an SSH tunnel. A URL pointing at `localhost` reaches your Mac, so a remote dev server or OAuth callback may need separate port forwarding.

### Keep a remote job running

Install `amx` or `zmx` on the remote host for your SSH user. awesoMux checks the remote login shell’s `PATH` for `amx` first, then `zmx`. On a Mac it also checks the awesoMux app bundle in `~/Applications` and `/Applications`.

In **Connect via SSH…**, set **Remote session name** to a name such as `pond-build`. Reconnect with the same host, user and name to reattach. The process lives on the remote host and ends if that host restarts. Named sessions bypass the helper, so remote agent status and browser forwarding are unavailable.

A new tab or split gets its own name based on the first, such as `pond-build-1a2b3c4d`. Run `printf '%s\n' "$ZMX_SESSION"` in the terminal to see its name. Closing the tab or pane leaves its remote shell running. Run `exit` in that shell to end the session.

To find a session after closing its tab, open `⌘K` and choose **Connect via SSH**. Enter the same SSH destination and click **Find Sessions**. Select a session to fill its name, then click **Connect**. Sessions marked **Open in awesoMux** already have a pane. To stop a session and everything running in it, use its **End Session** button and confirm.

### Read a file over ordinary SSH

Choose **File → Set Remote File Context…**. Select a host alias from `~/.ssh/config` and set an absolute or `~/` project directory on that host. Click a Markdown filename in the terminal and confirm the destination and resolved path to fetch a snapshot.

The file context stays fixed across `cd` and nested SSH connections. Use **Edit** in the path bar when the base directory or host changes. **Refresh** asks before fetching a new snapshot.

### Install Ghostty terminfo

New SSH workspaces default to `TERM=xterm-256color`. To use `xterm-ghostty`, open `⌘K` in an SSH pane and choose **Set Up Ghostty Terminal on Remote Host…**. With your approval, awesoMux installs the definition in `~/.terminfo` for your remote user if needed and verifies it with `infocmp`.

Reconnect for the new `TERM` value. Reattaching to a running session preserves its original environment.

## Appearance and settings

`⌘,` opens Settings. **Appearance** controls the app theme, accent, terminal font and sidebar. The default terminal font is **Hack Nerd Font Mono**. **OpenMono Nerd** is also bundled.

### Use your Ghostty colors

Set **Appearance → Terminal background** to **Ghostty**. Choose a theme in your Ghostty config, usually `~/.config/ghostty/config.ghostty`. Press `⇧⌘,` (**Reload Ghostty Configuration**) to apply changes without restarting processes or clearing scrollback.

Select **Theme** to return to awesoMux colors. The app uses its own font and size in either mode. Turn off **Animate activity indicators** to keep the status icons and counts without the spinning indicators.

### Change a shortcut

Configure workspace, pane and app shortcuts in **Settings → Keys**. Ghostty `keybind` entries for app actions such as `new_split` don’t control awesoMux. Press `⌘/` to search the active bindings.

### Open executable files from Finder

Move awesoMux to its permanent location. Choose **Settings → General → Default terminal → Make awesoMux the default terminal**. macOS may ask you to confirm the change.

Opening a Unix executable or executable `.command` file from Finder prompts for confirmation before running it in a new local workspace. This requires shell integration and Ghostty’s default `confirm-close-surface = true`. Ordinary `.sh` source files and other apps’ terminal preferences are unaffected.

### Move preferences to another Mac

Find the active `config.toml` in **Settings → Advanced**. The installed app uses `~/.config/awesomux/config.toml`. Back up both files, quit awesoMux on the destination Mac and merge just the keys you need under `[appearance]` and `[keyboard.shortcuts.<id>]`.

Move custom fonts and Ghostty themes separately. Leave host details, trust settings, credentials and session data on the original Mac.

## Automation

Outside app access is off by default. To try it with one workspace, open **Settings → Agents → Outside app access** and choose **Add App…**. Select the workspace and choose **Observe** to let the agent read terminal output. Choose **Control** if you also want it to change panes and send input.

Turn on **Allow outside apps** and choose **Copy Setup Command** next to the agent’s name. Ask the agent to run that command on your Mac. It ends in `list` and shows which panes the agent can see. Replace `list` with `get_capabilities` to check its permissions. Creating a workspace requires **Control** over all workspaces.

If you see `app_unavailable`, check that the copy of awesoMux you used for setup is open and **Allow outside apps** is on.

**ChatGPT Dot on Mac** could run the command in our test, but macOS blocked its connection to awesoMux (`socket_access_denied`). Giving the agent **Control** won’t fix that error.

### Open a split from a script

Run the copied command to list the panes the agent can access. In a local pane with **Control**, use the helper path and registered agent name from that command.

```sh
cli='/path/to/awesoMux.app/Contents/MacOS/awesomux-agent'
agent='My agent'
"$cli" --profile "$AWESOMUX_PROFILE" --agent "$agent" split --pane "$AWESOMUX_PANE_ID" --direction right --name Worker
```

The new pane opens on the right without taking focus. The JSON response includes its pane ID. To switch to it, use the same command prefix followed by `focus --name Worker`. A pane that runs a named remote session returns `unsupported_target` for a split.

### Read output from a background session

Use the same helper path and agent name with **Observe** or **Control**. From a local pane, read up to 24 KiB of recent output with this command.

```sh
"$cli" --profile "$AWESOMUX_PROFILE" --agent "$agent" read --pane "$AWESOMUX_PANE_ID"
```

New local background sessions managed by awesoMux refuse direct `amx history` and `amx send` requests. Older sessions keep running under their previous rules until you restart them. For a named remote session, close and reopen the pane to replace the local connection without ending the remote shell.

### Watch terminal output

Enable [background sessions](#leave-a-command-running) and open a new local pane. The agent needs **Observe** or **Control** for that workspace.

Run the copied command to list available panes. Replace the final `list` with `watch --pane` followed by a pane ID from the list. The helper prints a snapshot and then streams live output as JSON lines with Base64 data. Press Control-C to stop watching. Revoking access also ends the stream. If a stalled reader leaves more than 8 MiB of live output queued at the daemon, the daemon disconnects that reader. Run the command again for a fresh snapshot.

### Open local links from a terminal

Click an HTTP or HTTPS link to `localhost`, `127.0.0.1`, or `[::1]` in a local terminal to choose where it opens. You can remember your choice or change it under **Settings → Browser → Local links**. Right-click a link to choose a browser for that click or copy the URL.

Terminal Browser opens a new page if it is running. If it needs setup, finishing setup opens the link. Cancelling leaves it unopened. Links in remote workspaces and the floating panel open in your Mac’s default browser.

### Open Terminal Browser beside your terminal

Choose **Pane → Open Terminal Browser** from a local workspace. You can also search for **Open Terminal Browser** in the command palette, choose **Open Browser Beside** from a terminal’s context menu, or choose **Terminal Browser** from the tab strip’s **+** menu. The browser starts on its own start page. You can assign a shortcut in **Settings → Browser → Set Shortcut…**.

If setup opens, review the disclosure. Choose an existing executable or copy this Homebrew command and run it yourself.

```sh
brew install --cask terminal-browser
```

Return to awesoMux and select **Enable**. In the setup sheet, ⌘Return enables Terminal Browser. Return or Escape cancels. The browser closes when you quit awesoMux, even with **Keep sessions running in the background** enabled. If Terminal Browser stops or you reopen the workspace, select **Reopen** in its pane to start it again. For local links, the stopped pane shows the saved server address when available. **Reopen** uses that address without the original path or query.

To open a specific page in a separate right split, turn off **Keep sessions running in the background**. Then use a new local terminal in a directory you own.

```sh
terminal-browser open https://example.com --split right
```

Local HTML files also work. **Disable** refuses new split requests and leaves existing browser panes open. See [Terminal Browser](https://github.com/Interactive-Buffoonery/awesomux/blob/main/docs/terminal-browser.md) for recovery and manual configuration.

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
| New Shell Tab | `⌘T` |
| Previous or next tab | `⌃⌘[` or `⌃⌘]` |
| Close selected tab | `⌃⌘W` |
| Split right or down | `⌘D` or `⇧⌘D` |
| Balance splits | `⌥⌘B` |
| Rename pane | `⌥⌘R` |
| Grow or shrink | `⌥⌘=` or `⌥⌘-` |
| Previous or next pane | `⌥⌘[` or `⌥⌘]` |
| Swap with next pane | `⌥⌘S` |
| Find in pane | `⌘F` |
| Show scrollback | `⇧⌘F` |
| Close pane, or workspace on the last pane | `⌘W` |
| Floating Panel | `⌘'` |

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
