# Remote session persistence

awesoMux can reconnect to a named terminal session on a remote Mac or Linux
host. The remote host owns the session, so its shell and running commands can
keep going after awesoMux quits or the SSH connection closes.

SSH workspaces launch with `TERM=xterm-256color` for compatibility with hosts
that do not have Ghostty's terminfo installed. This applies to new SSH processes;
reattaching to a running session preserves its existing terminal environment.
In an existing remote shell, run `export TERM=xterm-256color` for the current
session, or start a new session to receive the launch fallback automatically.
Local shells keep `xterm-ghostty`. In fresh local zsh and fish shells with
awesoMux shell integration, ordinary `ssh <host>` also uses `xterm-256color`
when it inherits `xterm-ghostty`. Other terminal selections are preserved.
User-defined `ssh` aliases/functions take precedence; `command ssh` and absolute
SSH paths bypass the wrapper. For those paths, other shells, disabled integration,
or existing persistent local shells, use `TERM=xterm-256color ssh <host>`.
Normal fish startup still needs manual verification; its wrapper has been
verified independently.

### Use xterm-ghostty on a host

To keep Ghostty's full terminal definition on a host, run **Set Up Ghostty
Terminal on Remote Host…** from the command palette while an SSH pane is
active, or run `awesomux-ssh --setup-terminfo <host>` in a local zsh or fish
pane. awesoMux asks before it connects. With your approval it installs the
definition in `~/.terminfo` for your user on that host. It does not need admin
rights, and it writes nothing if the host already has the definition. It then
checks the definition with remote `infocmp`, and only then remembers the host.
If `infocmp` is unavailable, setup keeps the portable fallback without writing
a definition. Re-running setup clears the previous approval for that host;
declining or failing setup leaves it on the portable fallback.

New SSH connections to a remembered host keep `xterm-ghostty`. Every other host
still gets `xterm-256color`. Until you set up a host, awesoMux does no lookups
of its own and SSH behaves exactly as described above.

- `awesomux-ssh --forget <host>` puts a host back on `xterm-256color`. Use it
  if you remove `~/.terminfo` on that host or the host is rebuilt.
- `awesomux-ssh --setup-terminfo --force <host>` replaces an existing copy in
  `~/.terminfo`.
- Remembered hosts live in `~/Library/Application Support/awesoMux/ssh-terminfo-hosts`,
  keyed by the user, host name and port that `ssh -G` reports.
- Once any host is set up, each new `ssh` from an `xterm-ghostty` pane first
  runs `ssh -G` to look up the destination. That reruns `Match exec` in your
  SSH config and may look up DNS.
- Two machines that share a user, host name and port (for example the same
  private address behind different jump hosts) count as one host.
- Running persistent sessions keep the terminal they started with.
- Pass SSH options and a host to setup, but no remote command.

This setup uses `amx` or `zmx` on the remote host. It doesn't use the
[`awesomux-bridge-helper`](remote-linux-helper.md). The bridge helper provides
activity checks and file handoffs for regular managed SSH workspaces. It does
not provide session persistence.

## Before you connect

Install `amx` or `zmx` for the same user you use with SSH. awesoMux looks for a
backend in this order:

1. `amx` on the remote login shell's `PATH`
2. `zmx` on the remote login shell's `PATH`
3. `~/Applications/awesoMux.app/Contents/MacOS/amx`
4. `/Applications/awesoMux.app/Contents/MacOS/amx`

The first match wins. awesoMux does not upload or update this backend.

Check what the remote login shell can find:

```sh
remote_host=SSH_DESTINATION
ssh -t "$remote_host"
"$SHELL" -lc '
  command -v amx 2>/dev/null | grep "^/" && exit;
  command -v zmx 2>/dev/null | grep "^/" && exit;
  test -x "$HOME/Applications/awesoMux.app/Contents/MacOS/amx" &&
    printf "%s\n" "$HOME/Applications/awesoMux.app/Contents/MacOS/amx" && exit;
  test -x /Applications/awesoMux.app/Contents/MacOS/amx &&
    printf "%s\n" /Applications/awesoMux.app/Contents/MacOS/amx && exit;
  exit 1
'
```

Replace `SSH_DESTINATION` with the destination you pass to `ssh`. The command
must print an absolute path. Save that path for the recovery commands below. If
it prints nothing, install a backend or fix the `PATH` set by the remote user's
login shell.

## Install on macOS

You can install awesoMux in `/Applications` or `~/Applications` on the remote
Mac. awesoMux will find the `amx` binary inside the app.

You can also install upstream `zmx`:

```sh
brew install neurosnap/tap/zmx
```

See the [zmx installation options](https://github.com/neurosnap/zmx#install)
for Mise, Nix, release binaries, and source builds.

## Install on Linux

Upstream `zmx` provides static Linux binaries for `x86_64` and `aarch64`. See
the [zmx installation options](https://github.com/neurosnap/zmx#install) for
release binaries, Mise, Nix, distribution packages, and source builds. The
upstream binary is enough for remote session persistence. You do not need the
awesoMux fork.

Check the remote architecture first:

```sh
remote_host=SSH_DESTINATION
ssh "$remote_host" uname -m
```

Download the matching archive and `.sha256` file from the
[latest zmx release](https://github.com/neurosnap/zmx/releases/latest). Check
the download before extracting it:

```sh
version=RELEASE_VERSION
arch=REMOTE_ARCHITECTURE
archive="zmx-${version}-linux-${arch}.tar.gz"
expected="$(awk '{print $1}' "$archive.sha256")"
if command -v sha256sum >/dev/null 2>&1; then
  printf '%s  %s\n' "$expected" "$archive" | sha256sum -c -
else
  printf '%s  %s\n' "$expected" "$archive" | shasum -a 256 -c -
fi
tar -xzf "$archive"
```

Replace `RELEASE_VERSION` with the release version and `REMOTE_ARCHITECTURE`
with `x86_64` or `aarch64`.

Install the extracted binary on the remote host:

```sh
remote_host=SSH_DESTINATION
ssh "$remote_host" 'install -d -m 700 ~/.local/bin'
scp zmx "$remote_host":.local/bin/zmx.new
ssh "$remote_host" 'chmod 755 ~/.local/bin/zmx.new && mv ~/.local/bin/zmx.new ~/.local/bin/zmx'
```

Make sure `~/.local/bin` is on the remote login shell's `PATH`, then run the
[discovery check](#before-you-connect) again.

## Connect from awesoMux

1. Open **Connect via SSH**.
2. Enter the SSH destination.
3. Enter a **Remote session name**, or click **Find Sessions** and select one.
4. Connect.

The session name is its recovery name. awesoMux creates the session if it does
not exist and attaches to it if it does.

The finder runs when you click **Find Sessions**. It shows the age, working
folder when available and whether anything is connected. Sessions already open
in awesoMux and sessions whose shells have ended are labelled and can’t be
selected. Use **End Session** and confirm to stop a session and everything
running in it. awesoMux checks the session before sending the end request and
checks the list again afterward. If OpenSSH needs a password or host-key
approval, connect in a terminal first.

Session names can use up to 64 letters, numbers, dots, dashes, or underscores.
They cannot start with a dash or be `.` or `..`. Keep the name short because
the session name and socket directory must fit in a Unix socket path.

New remote tabs and splits start their own persistent shell on the same host.
Each gets a name based on the original, such as `pond-build-1a2b3c4d`. Run
`printf '%s\n' "$ZMX_SESSION"` in the terminal to see its name. Closing the tab
or pane leaves the remote shell running. Run `exit` in that shell to end the
session.

## Recover outside awesoMux

If the finder can’t open a session, connect as the same SSH user and check
the backend and its socket directory:

```sh
remote_host=SSH_DESTINATION
ssh -t "$remote_host"
backend=/absolute/path/from/the-discovery-check
"$backend" version
"$backend" list
```

Replace the `backend` value with the path printed by the
[discovery check](#before-you-connect). `version` prints the socket directory.
`list` only shows sessions in that directory.

Attach using the name from awesoMux. If the login shell sets
`ZMX_SESSION_PREFIX`, omit that prefix from the name printed by `list` because
the backend adds it when attaching:

```sh
session_name=SESSION_NAME
"$backend" attach "$session_name"
```

Closing the SSH connection detaches the client. It does not stop the session.

Kill a session only when you are done with it:

```sh
"$backend" list
session_name=SESSION_NAME
"$backend" kill "$session_name"
```

`kill` stops the shell and every command running in that session. Check the
session name and socket directory first.

### If the session is missing

`zmx` chooses its socket directory from the first available setting:

1. `ZMX_DIR`
2. `$XDG_RUNTIME_DIR/zmx`
3. `$TMPDIR/zmx-<uid>`
4. `/tmp/zmx-<uid>`

An empty `list` can mean there are no sessions, but it can also mean the shell
is using a different socket directory. Compare `"$backend" version` inside the
remote session and in the recovery shell.

If you set `ZMX_DIR`, use the same value for recovery:

```sh
ZMX_DIR=/path/from/zmx-version "$backend" list
ZMX_DIR=/path/from/zmx-version "$backend" attach "$session_name"
```

`ZMX_SESSION_PREFIX` changes every session name passed to the backend. If it is
set, `list` shows the full stored name while `attach` and `kill` add the prefix
again. To use the full name shown by `list`, unset the prefix for that command:

```sh
full_name=FULL_NAME_FROM_LIST
env -u ZMX_SESSION_PREFIX "$backend" attach "$full_name"
env -u ZMX_SESSION_PREFIX "$backend" kill "$full_name"
```

Inside an attached session, `$ZMX_SESSION` contains the full stored name:

```sh
printf '%s\n' "$ZMX_SESSION"
```

## What survives

A command running in the remote session survives:

- an ordinary SSH disconnection
- quitting awesoMux
- closing the MacBook lid or changing networks, once SSH disconnects

If the pane is still open, choose **Reconnect**. You can also reopen the
workspace later to attach to the same named session. awesoMux does not retry
automatically.

The session may not survive a remote host restart. An incompatible `zmx`
upgrade can also end existing sessions.

When bundled `amx` and a local status channel are available, a local carrier
keeps the SSH connection open after app quit. Reopening joins the live carrier; if it ended, a new carrier
runs SSH to reattach to the same remote session. New carriers use managed mode,
which blocks direct `amx` input and history requests on the Mac. The remote
session keeps its own history and follows the remote host’s zmx configuration.

Closing a pane, workspace, or group stops its local carrier and SSH connection,
while the remote session keeps running. App quit keeps live panes' carriers.
Launch GC removes unattached carrier-labeled sessions with no live pane, even
when SSH is busy or the workspace is in Reopen Closed Workspace. When workspace
restore is off or a recovery warning is unresolved, launch GC still removes these
orphan carriers, while leaving ordinary local daemons alone. Reopening a closed
remote workspace starts a fresh carrier for the same remote session. Session Manager
can kill an orphan carrier but cannot recover it as a local workspace.

Without bundled `amx` or a status channel, the pane uses direct SSH.
Neither path uses the Linux bridge helper, reads remote agent
state, polls path-bar cwd, or checks remote command liveness before closing.
A clean SSH exit closes the pane; failures show Reconnect without retrying.

If SSH fails or the backend cannot attach, awesoMux shows the disconnected
remote pane. It does not open a local shell instead.

## Login shell limits

awesoMux asks the remote user's login shell to find the backend. This does not
work with csh or tcsh. It also fails when `$SHELL` is unset or points to a
`nologin` program.

Text printed by the remote login profile appears before the session attaches.
Keep non-interactive login setup quiet where possible.

See [ADR-0023](adr/0023-remote-workspace-architecture.md) for the full remote
workspace design and its accepted limits.
