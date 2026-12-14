# Working with `amx` sessions

awesoMux uses `amx`, its bundled zmx fork, for the command bridge. Newly
started local daemons and local SSH carriers are managed, even with agent
control turned off. They refuse direct `amx send`, `run`, `history`, `tail`,
`capture`, and `watch` requests. Use the [opt-in agent helper](local-agent-api.md)
for pane automation. For local panes, use `paste` and `key` to send input,
`read` to inspect recent text, and `watch` to stream terminal output.

Keep working in retained sessions after upgrading. awesoMux identifies an older
unmanaged daemon when it reattaches and displays a restart notice in that pane.
Exit the shell when ready and open a fresh pane to apply managed mode. Quitting
and reopening awesoMux reattaches to live daemons and preserves their mode.
Standalone `amx` sessions keep their existing commands. For SSH, managed mode
applies to the carrier on the Mac. A far host's zmx daemon follows that host's
own configuration. See [ADR-0043](adr/0043-opt-in-agent-control.md).

## The binary: `$AWESOMUX_AMX`

`amx` ships beside the app's main executable
(`awesoMux.app/Contents/MacOS/amx`) and is **not on `PATH`** inside panes —
the same trap `AWESOMUX_AGENT_HOOK` exists to solve. awesoMux advertises the
absolute path in `AWESOMUX_AMX` in every pane's environment. When the bundled
binary is missing or not executable the variable is **unset** rather than
pointing at a dead path, so guard on it. This guard is a **script prologue**
— pasted into an interactive prompt, the `|| exit 0` kills your login shell:

```sh
[ -n "$AWESOMUX_AMX" ] && [ -x "$AWESOMUX_AMX" ] || exit 0
```

**Staleness caveat:** a pane's shell lives in the daemon, and the daemon only
inherits the environment of the attach that *spawned* it. Restored panes
(every pane after an app relaunch) keep their spawn-time snapshot of all
`AWESOMUX_*` variables until their daemon dies — so after an app update or
relocation, `AWESOMUX_AMX` can point at a path that no longer exists. The `-x`
check above is the guard. `AWESOMUX_AMX` is deliberately **not** part of the
runtime health check (`healthCheckRequiredKeys`): local-shell fallback panes
legitimately lack a daemon and must still pass.

## Addressing: which session is my pane?

The amx session name is awesoMux's per-**pane** `TerminalSessionID` — an
independently generated lowercase UUID. Use `$ZMX_SESSION`: the zmx daemon
`putenv`s it into every daemon-backed shell before exec
(`vendor/zmx/src/main.zig:727-733`), so it is always present in bridged panes
and — unlike the `AWESOMUX_*` snapshot — immune to reattach staleness (the
session name never changes for the life of the daemon).

Do **not** use `AWESOMUX_SESSION_ID` (per-tab UI UUID) or `AWESOMUX_PANE_ID`
(pane UI UUID) as amx names. They are different identifiers entirely, not a
case variation. Observed in a real pane:

```
ZMX_SESSION=efed3c35-b9e3-4edc-8f43-4dc07b00b767   <- amx session name
AWESOMUX_PANE_ID=F66098EB-24C3-4C38-8539-2875B588B8A7  <- UI UUID, NOT an amx name
ZMX_DIR=/var/folders/zm/.../T/amx                  <- socket dir, inherited
```

`ZMX_DIR` is likewise inherited by the pane's shell, so in-pane invocations of
`"$AWESOMUX_AMX"` already talk to the right socket directory with no extra
setup.

**Remote-owned panes:** a pane declaring `PersistenceOwner.remoteZmx` still
sets `$ZMX_SESSION`, but it names a session in the *far* host's `ZMX_DIR`,
owned by the remote zmx. When bundled amx is available, a local carrier
named by the pane's `terminalSessionID` holds SSH. Use the profile's socket
directory and the local session ID to identify the carrier. Direct-SSH fallback
has no local socket. See [Remote session persistence](remote-session-persistence.md)
for remote backend installation and recovery commands.

**`ZMX_SESSION_PREFIX` warning:** zmx prepends `$ZMX_SESSION_PREFIX` to
**every** session argument — including an explicit `"$ZMX_SESSION"`
(`vendor/zmx/src/socket.zig:12-17`). A stray `export ZMX_SESSION_PREFIX=…` in
a user rc re-addresses these commands. Use `env -u ZMX_SESSION_PREFIX` when
passing an explicit session name.

If `$ZMX_SESSION` is unset, you are not in a daemon-backed pane (see
[Session variants](#session-variants)).

## Session commands

| Command | Session argument | Purpose |
| --- | --- | --- |
| `amx list [--short]` | n/a | List sessions in `$ZMX_DIR` |
| `amx attach --existing <name>` | **required** | Attach only if the named daemon is already responsive; never create or replace it |
| `amx cwd <name>` | **required** | Print the active terminal job's cwd, falling back to the session root shell |
| `amx reported-cwd <name>` | **required** | Read the selected daemon’s last OSC 7 directory as raw UTF-8, without a trailing newline. Reports of 256 bytes or more fail because the daemon may have clipped them. |

Verbose `amx list` is also the Session Manager's recovery inventory. It emits
tab-separated fields including `name`, `cwd`, and app-owned `awesomux.*`
labels; `--short` remains ID-only. Label values are bounded, URL-safe encoded
metadata for workspace, pane, group, remote target, and agent presentation.
Use `amx get <name>` to inspect labels rather than decoding them in scripts.
The UUID remains the immutable attach identity and is always accepted on the
command line even when a label is unavailable.

The native Session Manager maps that inventory to three safe actions: **Open**
selects an owned pane, **Restore** reattaches an exact recently-closed layout,
and **Recover** creates a one-pane workspace around an abandoned daemon. Both
Restore and Recover use `attach --existing`; a daemon that vanishes or changes
ownership is refused and the provisional workspace is rolled back.

For `cwd`, the active terminal job is the foreground process group — the
shell while it owns the prompt, or an interactive program such as Pi, Claude
Code, or an editor while that program controls the terminal. `amx` reads the
group leader's directory while the leader is alive, falls back to a surviving
group member when the leader has exited (bash pipelines routinely leave the
job running under a dead leader), and only then to the durable root shell.
An agent's background tool subprocesses never take the terminal, so they are
not followed; a foreground child that does take it is reported while it holds
the terminal. This keeps every consumer on the same out-of-band cwd oracle.

## Standalone session automation

`amx send`, `history`, `run`, `tail`, `capture`, and the diagnostic `watch`
continue to work on standalone sessions. Pass the standalone session name
explicitly. `send` queues raw bytes and leaves size leadership alone. Pass a
trailing carriage return to submit a command. Use `history` to check the
actual output. `wait` tracks tasks started by `amx run -d`.

## From a second terminal

Outside a pane there is no inherited `ZMX_DIR`, and `amx list`/`kill` are
scoped to whatever `ZMX_DIR` resolves to — so pair the socket dir with the app
profile explicitly. awesoMux keeps its daemons in a dedicated per-user dir
under `$TMPDIR` (`AppRuntimeProfile.amxSocketDirectoryPath`):

| App | Socket dir |
| --- | --- |
| Production (`com.interactivebuffoonery.awesomux`) | `$TMPDIR/amx` |
| Primary dev bundle (`…awesomux.dev`, `swift run`) | `$TMPDIR/amx-dev` |
| Linked-worktree dev bundle (`…awesomux.dev.<id>`) | `$TMPDIR/<stable-7-character-namespace>` |
| Test process (`swift test`, Xcode) | `$TMPDIR/am<4-character-pid-namespace>` |

A test process is deliberately not the dev bundle: it gets its own pid-scoped
directory, cleared once at startup, so a run can never write into a live dev
build's session state or inherit a previous run's leftovers. Six characters,
never seven, so a test namespace cannot collide with a linked worktree's.

```sh
export ZMX_DIR="${TMPDIR:?}amx"  # or ${TMPDIR:?}amx-dev for a dev build
export ZMX_DIR_MODE=700          # every amx run mkdirs $ZMX_DIR, default 0750
                                 # (vendor/zmx/src/main.zig:495-553); the app's
                                 # own 700 pin hits PathAlreadyExists and can't
                                 # tighten a dir your invocation created first
AMX=/Applications/awesoMux.app/Contents/MacOS/amx   # wherever the .app lives
"$AMX" list                      # one UUID-named session per live pane
env -u ZMX_SESSION_PREFIX -u ZMX_SESSION "$AMX" attach --existing <pane-session-uuid>
```

`amx kill <id> --force --expect-pid P --expect-created E [--expect-daemon-pid D] [--expect-no-clients]`
kills only the daemon the app approved and exits 3 if the session changed.

Empty `list` output means no daemons are running **or** the app has never run
yet / you're pointed at the wrong `ZMX_DIR` — the cases are
indistinguishable, so check the dir pairing before concluding "no sessions".

Inside an awesoMux pane, `AWESOMUX_PROFILE` carries the exact active profile and
`script/amx-reap.sh` uses it automatically. Outside a pane, use `--prod`,
`--dev` for the primary dev profile, or
`--profile development:<worktree-id>` for a linked worktree.

Note `$TMPDIR` ends with a slash on macOS and is per-user; both sides of the
pairing must be the same user.

## Investigating launch-time cleanup

Launch-time garbage collection records daemon reap dispatches and successful
orphan attach-client signals at notice level in the macOS unified log under
subsystem `awesomux.daemon`, category `gc`. Query retained records after a
relaunch with:

```sh
/usr/bin/log show --last 1d --style compact \
  --predicate 'subsystem == "awesomux.daemon" AND category == "gc"'
```

Daemon dispatch records include the session ID, shell PID, creation epoch, and
reason (`unreachable idle unattached daemon`). Attach-client records include the
PID, session ID, and signal (`SIGTERM` or escalation to `SIGKILL`). These
records omit command lines, working directories, and terminal contents.
They are subject to macOS log retention; they are not a permanent audit archive.

A dispatch or successful signal does not prove that a process exited. The
daemon summary reports how many targeted session names are absent from the
final list; an unavailable or malformed final list reports an unknown outcome.
Attach-client summaries count successful TERM signals, not confirmed exits.
Errors include failed reap dispatches and failed signals.

Use native attach or the Session Manager to inspect a surviving session.
Retain relevant log records when reporting an unexpected session loss.

## Trust boundary

Managed mode enforces the supported opt-in automation path for cooperative
agents. The app owns agent grants and revokes live watches when access changes.
The daemon blocks direct automation for its lifetime. Same-user processes
can still access same-user files and use native attach, just as a person can.

## Session variants

- **Local-shell fallback pane** — bridge disabled, or `amx` missing at spawn:
  the pane runs a plain login shell, `ZMX_SESSION` is unset, and there is no
  daemon to address. `AWESOMUX_AMX` may still be set (the binary can exist
  while the bridge is off). `$ZMX_SESSION` identifies a bridged pane.
- **Reattached shells** — hold spawn-time snapshots of every `AWESOMUX_*`
  variable (see the staleness caveat above). `ZMX_SESSION` and `ZMX_DIR` remain
  valid because they describe the daemon, not the attach client.
- **Session-name length** — awesoMux pins its own ids at 46 UTF-8 bytes
  (`TerminalSessionID.maxAmxSessionNameUTF8Bytes`,
  `Sources/AwesoMuxCore/Models/TerminalSessionID.swift:11` — sized for the
  dev-dir worst case). zmx's actual limit is the **total socket path**:
  `$ZMX_DIR` + `/` + name must fit `sockaddr_un` (~103 usable bytes;
  `vendor/zmx/src/socket.zig:77-94,115-120`), so the name budget shrinks as
  `ZMX_DIR` grows. Bare UUIDs (36 bytes) always fit awesoMux's dirs — keep
  custom socket dirs short.
- **Remote-owned pane** (`PersistenceOwner.remoteZmx`) — a local amx carrier
  keeps the SSH process alive while persistence remains remote. Direct-SSH
  fallback has no local socket. Neither path has the agent status side channel
  or Path Bar `amx cwd` polling.

## Focus or split a pane

For layout changes, use the [opt-in agent helper](local-agent-api.md#focus-or-split-a-pane).
It targets awesoMux pane IDs or pinned titles within the registered agent's workspace scope.
