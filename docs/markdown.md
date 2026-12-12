# Markdown document panes

awesoMux can open local Markdown files right next to your terminal, so you can
read, review, and mark up notes without losing sight of the agent doing the
work.

Each workspace keeps at least one terminal pane open. You can open `.md` and
`.markdown` files up to 2 MiB.

## Open a file

- **File > Open Markdown File…** (`⌘O`) opens a file panel seeded from
  the active pane's working directory when available.
- The command palette exposes the same **Open Markdown File…** command.
- **View Files** in the command palette opens the Markdown browser in the
  existing document panel, or creates that right-hand panel from a local terminal.
- Local Markdown links from terminal output, and Markdown links clicked inside
  another document pane, route back into awesoMux as document panes.

## Review changes, transcripts and pull requests

Search `>review` in the command palette for these separate actions. A plain
`review` search can show Quick Run when a matching executable is available.

- **Show Branch Changes** opens a snapshot of committed and uncommitted tracked
  changes since the merge base of `HEAD` and the selected comparison ref. It uses
  a valid target of `origin/HEAD`, otherwise the first available `origin/main`,
  `origin/master`, `main`, or `master`. Check the comparison ref shown in the
  document. Untracked files are excluded.
- **Open Agent Transcript** opens the conversation for the active pane when its
  agent session can be identified. An ordinary shell may have no transcript.
- **Open Pull Request** opens a snapshot of the current branch's connected GitHub
  pull request, including checks as they stood when opened. It requires a local
  GitHub repository and authenticated GitHub CLI.

## Annotate a document

awesoMux saves annotations in the Markdown file. A document can carry one whole-document note
plus any number of inline annotations. Selecting rendered text and adding an
inline annotation writes a `<mark>...</mark><!-- AMX id=... by=... -->` marker
pair into the Markdown file; the whole-document note is one own-line AMX marker.
awesoMux renders the highlight and comment in the pane and live reloads when the
file changes. **Send to Agent** stages a plain-English nudge in the adjacent
terminal prompt without pressing Return for you; the user reviews and sends it.
An agent resolves an annotation by setting `status=resolved`, which keeps the
marker in the file so the change stays verifiable. Legacy `USER COMMENT` markers
are still readable and keep their original remove-on-complete lifecycle. See
[the annotation guide](plan-annotations.md) for the full marker
grammar, intents, and threaded replies.

## Open remote Markdown over SSH

Remote Markdown links open read-only snapshots over OpenSSH. Declared SSH panes use their declared destination and managed connection. A relative terminal link asks you to choose a remote base directory or enter a full `/…` or `~/…` path; the app does not infer a trustworthy remote directory from the local daemon.

### Read a file in an ordinary SSH session

In an ordinary terminal running SSH, choose an independent file-read alias from `~/.ssh/config` and confirm the exact destination and resolved path. This reads one file without converting the terminal into a managed workspace. Terminal SSH flags, nested connections, and wrappers are not recreated. OpenSSH owns credentials; the app does not request or store them. Every later **Refresh**, Markdown link, or new file read requires another confirmation.

### Set a remote file context

For filenames in ordinary SSH output, use **File → Set Remote File Context…** (also in the command palette). Choose an OpenSSH config alias, an optional user, and a fixed `/…` or `~/…` project directory. The path bar displays **Remote files: destination · directory**, with **Edit** and **Clear** controls. Setting it makes no connection.

Click a Markdown filename to read a snapshot after confirming the exact destination and resolved path. Bare filenames do not gain a hover underline. The directory stays fixed. Edit the context after a remote `cd` or a nested SSH connection. Context is runtime-only and is not inherited by restored, reopened, duplicated, or split panes.

### Refresh a saved snapshot

Restored remote Markdown shows the saved copy until you click **Refresh**. To fetch declared snapshots automatically over SSH at launch, enable **Settings → General → Refresh remote Markdown on launch** (off by default). Automatic refresh reuses snapshots written less than a minute ago; **Refresh** always fetches. Snapshots requiring confirmation always restore from cache, even when launch refresh is enabled.
