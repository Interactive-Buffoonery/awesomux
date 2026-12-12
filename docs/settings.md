# Terminal and agent settings

## Default terminal

In **Settings > General > Default terminal**, choose **Make awesoMux the default
terminal** to open Unix executables and executable `.command` scripts in awesoMux
from Finder. macOS may ask for confirmation. The setting shows the exact app
bundle being registered; move awesoMux to its permanent location first.

Opening a terminal file asks before running it in a new local workspace. Launches
wait for the shell prompt and require shell integration with Ghostty's default
`confirm-close-surface = true` setting. Files must be regular and executable, and
paths containing terminal control characters are rejected. Markdown files keep
their document-pane behavior.

This registers `public.unix-executable` and `com.apple.terminal.shell-script`.
It does not take over `.sh` source files, SSH/telnet URLs, or applications' own
terminal preferences. To choose another terminal later, use that app's default
terminal setting or Finder's **Get Info > Open with > Change All** for each type.

From the repository root, run `./script/default-terminal-e2e/run.sh` for a non-destructive integration check
of file validation, shell quoting, registration outcomes, and bundle declarations.
It uses a fake registrar; it changes no macOS defaults and executes no fixture files.

## Activity indicators

To stop the spinning activity circles, turn off **Settings > Appearance >
Animate activity indicators**. Status icons and counts stay visible. The setting
applies immediately, is remembered after relaunch, and still respects macOS
Reduce Motion when enabled.

## Named agent setups

Settings > Agents lets you save multiple named launch setups for each provider.
Choose an absolute executable path and add each literal argument separately;
use a wrapper executable for environment variables or credentials, and keep
secrets out of the saved arguments. Enabled setups appear in the command palette
and open a new tab in the active local pane's directory. Reorder, disable, or
remove setups without changing the provider's shared local status hook.

Setup launches support sh, bash, zsh, dash, ksh, and fish. Remote panes and remote
default workspace groups are rejected because these paths refer to local files.
The current directory must pass the existing startup directory checks, including
user ownership. Launches require shell integration and the default Ghostty
`confirm-close-surface = true` setting to detect when the prompt is ready.
Wrappers should launch the real provider executable so its existing runtime
recognition and status hooks continue to identify the provider.
