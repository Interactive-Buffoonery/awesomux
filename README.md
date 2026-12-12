# awesoMux

<p align="center">
  <img src="Resources/AppIcon.icon/Assets/awesoMux%20Logo%20Smoothest.png" alt="awesoMux app icon" width="160">
  <br />
  <br />
  <i>A very fancy macOS terminal for your AI coding agents.</i><br />
  <a href="https://awesomux.app/">awesomux.app</a>
</p>

<p align="center">
  <img src="https://github.com/user-attachments/assets/4a3b1167-54c2-4796-a1ba-47a2c33e76da" alt="Codex asks to download offline map tiles. The sidebar lists this session under Needs You while Claude Code works on the honk detector." width="900">
</p>

## Install

awesoMux requires macOS 15 or later on Apple Silicon. Releases are signed with
Developer ID and notarized.

```sh
brew install --cask interactive-buffoonery/tap/awesomux
```

Or download the DMG and its matching `.sha256` file from the
[latest release](https://github.com/Interactive-Buffoonery/awesomux/releases/latest).
In the folder with both files, run the following command, replacing `<version>`
with the version in the filename.

```sh
shasum -a 256 -c "awesoMux-<version>.dmg.sha256"
```

Once the check prints `OK`, open the DMG and drag awesoMux to Applications.

## Features

### Know which agent needs you

Run Claude Code, Codex, OpenCode, Pi, Grok, and Antigravity side by side.
The Agents sidebar puts questions and permission requests under **Needs You**.
Press `⌥⌘J` to jump to the next one.

Local and SSH workspaces sit side by side. Close the window and your local
sessions keep running through
`amx`, our [fork](https://github.com/Interactive-Buffoonery/zmx) of
[zmx](https://github.com/neurosnap/zmx).
[Named SSH sessions](docs/remote-session-persistence.md) can pick up where you
left off when the remote host has `amx` or `zmx` installed.

<p align="center">
  <img src="https://github.com/user-attachments/assets/7b042184-e187-4e75-ac0f-367cc9303e22" alt="Codex needs permission in offline tiles while Claude Code works on honk detector." width="41%">
  <img src="https://github.com/user-attachments/assets/882b7934-5f60-4678-8f29-ba53f24c6ba4" alt="The New Remote Workspace Group dialog shows Pond Map Staging with the SSH destination goose@staging.example.com." width="55%">
</p>

### Split a terminal or see every workspace

Keep a dev server, tests, and Git changes in view at the same time.
Press `⌃⌘M` for **Mission Control**, use the arrow keys to pick a pane,
then press Return to jump in.

<p align="center">
  <img src="https://github.com/user-attachments/assets/40b11532-94a3-4bce-bbff-61d44c2fe6ab" alt="Four panes show a development server, Git changes, test results and live bird sightings." width="49%">
  <img src="https://github.com/user-attachments/assets/520eb1c6-058a-432b-aa74-96b348d9518b" alt="Mission Control shows five workspaces, including the four-pane map preview and release notes beside a terminal." width="47%">
</p>

### Keep project notes beside your terminal

Group workspaces by project, give them names, and search the sidebar to find
them again. Press `⌘O` to open a Markdown file beside your terminal. Highlight a passage,
leave a comment, and click **Send to Agent**. Your comment lands in the
terminal prompt so you can review it before pressing Return.

<p align="center">
  <img src="https://github.com/user-attachments/assets/8e510577-7707-44d8-8606-d0ddb45345dc" alt="The sidebar groups four workspaces under Pond Map and three under Field Guide, with a status icon beside each name." width="27%">
  <img src="https://github.com/user-attachments/assets/b5c9a1b8-983d-4174-aad5-30efd279db3b" alt="An inline comment in NOTES.md suggests changing “Sort sightings by honk volume” to “Loudest honks first”." width="51%">
</p>

## Documentation

The [awesoMux field guide](https://awesomux.app/docs/) covers workspace layouts, agent
integrations, code review, SSH and automation.

- [Agent pane control](docs/local-agent-api.md#focus-or-split-a-pane)
- [Keyboard shortcuts](docs/shortcuts.md) · [Terminal and agent settings](docs/settings.md) · [Move your setup to another Mac](docs/portable-terminal-setup.md)
- [Markdown, annotations and code review](docs/markdown.md) · [Open remote Markdown over SSH](docs/markdown.md#open-remote-markdown-over-ssh)
- [Linux SSH helper](docs/remote-linux-helper.md) · [Open remote links on your Mac](docs/remote-browser-forwarding.md) · [Terminal Browser setup](docs/terminal-browser.md)
- [Architecture](docs/architecture.md) · [Ghostty integration](docs/ghostty-integration.md)

## Build from source

awesoMux uses Swift, SwiftPM, and [libghostty](https://github.com/ghostty-org/ghostty).
Check the [Xcode, Zig, and Metal requirements](CONTRIBUTING.md#build-from-source)
before building.

```sh
git clone --recursive https://github.com/Interactive-Buffoonery/awesomux.git
cd awesomux
./script/build_and_run.sh
```

## Contributing

Missing your favorite agent? [Open a request](https://github.com/Interactive-Buffoonery/awesomux/issues)
or send a pull request. We welcome AI-assisted contributions with a human in
the loop. Read the [contributing guide](CONTRIBUTING.md) and [project rules](AGENTS.md)
for setup, [local preflight](CONTRIBUTING.md#local-preflight), and AI disclosure.

[Code of Conduct](CODE_OF_CONDUCT.md) · [Security policy](SECURITY.md) · [Third-party notices](THIRD_PARTY_NOTICES.md)

## Artwork

All images for awesoMux are created by a real, human artist. Thank you to [Amanda Wood](https://nevernotamandawood.com) for creating our app icon!

## License

[MIT](LICENSE).
