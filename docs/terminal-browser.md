# Terminal Browser

Choose **Pane → Open Terminal Browser** to open a tab beside your terminal.
The same command is available in the command palette. The terminal’s context
menu offers **Open Browser Beside** and the tab strip’s **+** menu offers
**Terminal Browser**. The command selects the existing browser tab if present.
Assign a keyboard shortcut under **Settings → Browser**.

## Open local links

Click an HTTP or HTTPS link to `localhost`, `127.0.0.1`, or `[::1]` from
a local terminal. Any port counts. By default, awesoMux asks where to open it.
Change the preference under **Settings → Browser → Local links** or remember
your choice when opening a link. Right-click to choose a destination once or
copy the URL. Links from remote workspaces and the floating panel open in your
Mac’s default browser.

The link opens in a new Terminal Browser tab, relaunches a stopped tab, or
opens a new page in the running browser. If setup is required, finishing it
opens the link once. Cancelling setup discards the link. When a running browser
cannot confirm the open, awesoMux offers the default browser.

## Setup and use

If the integration needs setup, awesoMux opens the setup sheet. You can also
start setup from the welcome tour or **Settings → Browser**.
If you need to install it, review the disclosure and copy the Homebrew command
from Settings. Run it yourself in a terminal.

```sh
brew install --cask terminal-browser
```

See the [installation guide](https://github.com/zenbu-labs/terminal-browser#installation)
for other options. Return to awesoMux to refresh detection. If your installation
is in another location, use **Choose Executable…** and select its executable.
Review the disclosure and select **Enable** to connect it. Choose a replacement
and enable it again if the executable becomes unavailable.

Browser launches require a local workspace. The browser closes when you quit
awesoMux, even with **Keep sessions running in the background** enabled. A
restored browser pane stays stopped until you select **Reopen**. If it opened
at a loopback address, awesoMux retains only
its origin, including its port. Elsewhere it reopens at the browser’s start
page. Saved layouts omit page titles, paths and query strings.

To open a specific page in a separate split, open a new terminal in a local
workspace, change to a directory you own and run:

```sh
terminal-browser open https://example.com --split right
```

Local HTML files work too. Terminals opened before you enabled the integration
need a new terminal to use this command. For command-line splits, turn off
**Keep sessions running in the background** and start a new local terminal.
awesoMux supports right splits at its default size. The split closes when
the browser exits if there is another terminal in the workspace.

Select **Disable** to refuse new requests immediately. Browser panes that are
already open keep running. awesoMux remembers the executable for next time.
Installation, updates, removal, usage reporting and browsing data belong to
Terminal Browser or its package manager.

Hand-written configuration still works. In the existing `[terminal]` section
of your `config.toml`, set `terminal_browser_executable` to an absolute path or
a path starting with `~/`. To disable while keeping the path, move it to
`terminal_browser_saved_executable`. The enabled key takes precedence if both
are present. Set `local_link_destination` to `ask`, `terminal_browser`, or
`default_browser`. Unknown values use Ask Each Time. awesoMux applies these
edits without a relaunch.

While enabled, a process in the active local pane can request an allowed
right split over the private socket. See
[ADR 0046](adr/0046-terminal-browser-trust.md) for the trust boundary.
