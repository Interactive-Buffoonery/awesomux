# awesoMux release checklist

This document sketches the release process awesoMux needs as part of open
sourcing. Release work should happen in this priority order:

1. Public GitHub Releases with signed, notarized downloadable artifacts.
2. Homebrew cask distribution of the public GitHub Release artifact.
3. Later, we may look at a TestFlight release path for beta testers through
   App Store Connect.

ADR-0019 is the source of truth for macOS distribution, signing, Hardened
Runtime, notarization, and App Sandbox posture. This file is the implementation
checklist. If the policy and this checklist disagree, update this checklist to
match the ADR.

The GitHub Releases path is the primary public distribution path. Homebrew
should consume the GitHub Release artifact rather than build or upload a
separate artifact. TestFlight is not a launch blocker for open sourcing; treat
it as a later App Store Connect-compatible beta path until a sandbox
compatibility spike proves otherwise.

## Current constraints

- awesoMux is a macOS 15+ SwiftPM app with no checked-in Xcode project.
- `Package.swift` remains the canonical build graph.
- `script/build_and_run.sh` stages `dist/awesoMux.app`, copies Ghostty
  resources, and ad-hoc signs for local development only.
- GitHub/Homebrew release builds need real signing, version metadata,
  packaging, notarization, and clean install smoke tests.
- Release signing and entitlement policy is governed by
  [ADR-0019](adr/0019-macos-distribution-signing-and-sandbox-posture.md):
  Developer ID Application signing, Hardened Runtime, notarization, stapling,
  no App Sandbox for direct releases, and no hardened-runtime exception
  entitlements unless a concrete signed-release failure proves they are needed.
- Stable release bundles explicitly enable Sparkle with a public EdDSA key.
  Automatic update checks default to every hour (`SUScheduledCheckInterval =
  3600`), including existing installs without a saved interval override.
  Discovery shows the sidebar reminder; installation remains user initiated.
  Nightly, development, test, and local-install bundles omit the stable feed
  configuration.
- A later TestFlight path needs App Store Connect upload, provisioning, and beta
  review setup.
- `vendor/ghostty` stays a submodule. Do not copy `vendor/ghostty` contents into
  a release commit.
- `vendor/zmx` stays a submodule too. The app bundles the Zig-built `amx`
  persistent-session binary from it (ADR 0011), produced by
  `script/build_amx.sh`, so release builds must build, stage, and sign `amx`
  alongside the app and `awesoMuxAgentHook`.

## Release lanes

| Lane | Audience | Artifact | Signing | Distribution |
| --- | --- | --- | --- | --- |
| GitHub Release | Public stable and public prerelease users | `.dmg`, checksum, and stable-only signed `appcast.xml` | Developer ID Application, hardened runtime, notarized and stapled | GitHub Releases |
| Nightly | Testers tracking `main` | Rolling `awesoMux-nightly.dmg` plus checksum | Same Developer ID signed/notarized artifact | Rolling `nightly` GitHub prerelease |
| Homebrew cask | Users who install apps from the terminal | Same public GitHub Release `.dmg` | Same Developer ID signed/notarized artifact | org tap first; optional `Homebrew/homebrew-cask` later |
| TestFlight | Internal and external beta testers | App Store Connect macOS build | App Store distribution signing and provisioning profile | TestFlight |

## Versioning policy

awesoMux uses Semantic Versioning (`MAJOR.MINOR.PATCH`). While the project is
pre-1.0:

- increment `PATCH` for fixes, documentation, release work, and small polish
  that does not add a meaningful user capability
- increment `MINOR` for a new user-facing feature or workflow
- release `1.0.0` when the core product is stable enough to make compatibility
  promises; after 1.0, increment `MAJOR` for incompatible changes

`CFBundleShortVersionString` uses the numeric version, and Git tags add a `v`
prefix, for example `0.2.0` and `v0.2.0`. `CFBundleVersion` is a separate,
monotonically increasing build number.

The release workflow accepts numeric `X.Y.Z` versions only. For a release
candidate, create the normal numeric release as a GitHub prerelease. Promote
that same release if it is accepted, or cut the next numeric version if the
artifact changes. Do not use tags such as `v0.2.0-rc.1` unless the workflow and
bundle-version handling are changed to support them first.

## Create required certificates and credentials

- [ ] Developer ID Application certificate for GitHub releases.
- [ ] Notary credentials for `xcrun notarytool`.
- [ ] Generate one Sparkle EdDSA key pair with Sparkle's `generate_keys` and
      place it directly into the protected release environment; do not add
      either key to the repository or release scripts.
- [ ] Decide where secrets live:
  - [ ] GitHub Actions environment secrets for automated GitHub releases.
  - [ ] Local maintainer keychain for manual first releases.
- [ ] Protect release workflows so signing secrets only run on trusted refs.
- [ ] Store `SPARKLE_PUBLIC_ED_KEY` as a protected `release` environment
      variable and `SPARKLE_PRIVATE_ED_KEY` as a protected environment secret.
- [ ] Assign a backup custodian for the Sparkle private key. Losing it prevents
      existing updater-enabled installs from accepting future updates; replacing
      either key without a multi-release transition requires users to install a
      new bootstrap release manually.

## Pre-release freeze checklist

- [ ] Confirm the release branch is based on the intended public branch.
- [ ] Confirm the worktree is clean.
- [ ] Confirm submodules are initialized and at the intended pins.
- [ ] Confirm no release-blocking GitHub issues remain.
- [ ] Confirm bundled license and notice material is current:
  - [ ] Ghostty
  - [ ] zmx (bundled `amx` binary; upstream `neurosnap/zmx`, MIT)
  - [ ] Hack Nerd Font
  - [ ] swift-toml
  - [ ] swift-markdown (Apache-2.0 — include its NOTICE)
  - [ ] swift-cmark (transitive via swift-markdown)
- [ ] Run local verification:
  - [ ] `./script/test.sh all`
  - [ ] `./script/preflight.sh`
  - [ ] `./script/build_and_run.sh --verify`
- [ ] Run manual smoke in the app:
  - [ ] fresh launch
  - [ ] create session
  - [ ] split pane
  - [ ] close pane/session
  - [ ] quit/relaunch restore
  - [ ] `amx` persistent-session reattach across relaunch, when enabled
  - [ ] notification permission behavior
  - [ ] agent hook event file behavior
  - [ ] bundled Ghostty resources and fonts load
- [ ] Draft release notes:
  - [ ] highlights
  - [ ] fixes
  - [ ] known issues
  - [ ] upgrade notes
  - [ ] verification summary

## GitHub Releases path

Goal: publish a public artifact that macOS opens without unidentified-developer
warnings and that users can verify.

The DMG is the outermost distributed container: sign the app and DMG, submit
only the DMG to Apple's notary service, then staple and validate the DMG. After
changing packaging or notarization, run the workflow manually without creating
a draft and verify its downloaded DMG on another Mac before the next tag.

### Maintainer release operations

Release ownership follows access to the protected `release` environment. Before
a release, confirm that both the primary and backup maintainer have access.

Install the Developer ID Application certificate in the maintainer keychain and
confirm it is visible without printing private material:

```sh
security find-identity -v -p codesigning
```

Store local notary credentials in the `awesomux-notary` keychain profile. Do not
commit certificates, passwords, API keys, or their paths.

```sh
xcrun notarytool store-credentials awesomux-notary \
  --key <AuthKey.p8> --key-id <KEY_ID> --issuer <ISSUER_ID>
```

From a clean checkout with initialized submodules, run:

```sh
SPARKLE_PUBLIC_ED_KEY='<public-key>' ./script/build_release.sh \
  --version X.Y.Z \
  --enable-sparkle \
  --identity "Developer ID Application: Name (TEAMID)" \
  --notary-profile awesomux-notary
```

The output directory contains the DMG, checksum, and verification JSON. The
`--unsigned` mode is a local packaging check and is never distributable.

If notarization is interrupted, use the retained submission ID instead of
creating another submission:

```sh
submission_id="$(tr -d '[:space:]' < dist/release/notarytool-submission-id-X.Y.Z.txt)"
xcrun notarytool wait "$submission_id" --keychain-profile awesomux-notary --timeout 45m
xcrun notarytool log "$submission_id" --keychain-profile awesomux-notary notarization-log.json
xcrun stapler staple dist/release/awesoMux-X.Y.Z.dmg
```

Before publication, download the exact DMG and checksum through the same public
path users will use, then verify the container and mounted app:

```sh
shasum -a 256 -c awesoMux-X.Y.Z.dmg.sha256
hdiutil verify awesoMux-X.Y.Z.dmg
xcrun stapler validate awesoMux-X.Y.Z.dmg
hdiutil attach awesoMux-X.Y.Z.dmg -readonly -nobrowse -noautoopen
codesign --verify --deep --strict "/Volumes/awesoMux/awesoMux.app"
spctl --assess --type execute --verbose "/Volumes/awesoMux/awesoMux.app"
```

When rotating certificates, install and verify the replacement, update the
protected environment, and complete a signed release validation before revoking
the old certificate. Do not treat Sparkle keys the same way: the public key is
embedded in installed apps. Preserve the EdDSA private key, and design and test
a multi-release transition before changing the embedded public key.

### Withdrawal and rollback

Do not retag or silently replace an artifact. Mark an unsafe release as
withdrawn, remove its downloads after maintainer approval, and publish the fix
as a new version. Preserve its verification record for the audit trail.

Releases also include static Linux bridge-helper binaries for x86_64 and
aarch64, built by the `linux-helper` job (`script/build_linux_helper.sh`) and
attached alongside their `.sha256` checksums. Verification and manual-install
instructions live in `docs/remote-linux-helper.md`.

**Environment/secret names contract:** the workflow runs under the GitHub
Environment named `release`, which must hold five secrets:
`RELEASE_P12_BASE64`, `RELEASE_P12_PASSWORD`, `NOTARY_KEY_P8`, `NOTARY_KEY_ID`,
`NOTARY_ISSUER_ID`. These names are load-bearing — the workflow reads them
verbatim via `secrets.<NAME>` — so renaming any of them in the GitHub
Environment without a matching workflow change breaks the run at the
signing/notarization step, not at dispatch time.

Stable publication additionally requires the environment variable
`SPARKLE_PUBLIC_ED_KEY` and secret `SPARKLE_PRIVATE_ED_KEY`. The shared build
step passes the public key and `--enable-sparkle` only outside the scheduled
nightly lane. The private key is exposed only to the appcast generation step,
only for a tag or dispatch that creates a draft GitHub Release, and is piped to
Sparkle's resolved 2.9.6 `generate_appcast` tool through `--ed-key-file -`.
Never print, inspect, persist, or pass that private key in arguments.
The workflow then pipes the same key to Sparkle's `sign_update --verify` to
cryptographically verify the signed feed in place. Stable bundles set
`SUSignedFeedFailureExpirationInterval = 0`, so a prolonged feed failure never
relaxes EdDSA enforcement to same-team Developer ID verification.

The generated `appcast.xml` disables deltas and points its enclosure at the
versioned GitHub download URL for the exact notarized and stapled DMG already
used by GitHub and Homebrew. It is attached in the same `gh release create`
call as that DMG. Do not create a second archive or a GitHub Pages feed.

**The `release` environment's protection rules are load-bearing, not just its
secrets.** Two separate policy rows matter: required reviewers (a human
approval gate, distinct from who merely has write access to the repo) and
deployment branch/tag rules that must permit both branch `main` and tag
pattern `v*`, because manual dispatches run from `main` and releases from tags.

**Every dispatch run distributes the built artifact, regardless of the
`create_draft_release` toggle.** The signed, notarized DMG is always uploaded
as a workflow artifact, downloadable by any authenticated GitHub user for its
7-day retention window. The toggle only gates whether a GitHub Release page
gets created — it does not gate distribution.

**Concurrency:** only one release run queues behind an in-progress one; a
newer concurrent dispatch replaces the queued (not running) run rather than
lining up behind it. Coordinate with other maintainers before dispatching so
a queued run isn't silently dropped.

**Cancelled/timed-out runs orphan Apple notarization submissions.** This is
harmless — Apple just holds an unresolved submission — but the CI run itself
has no resume path; re-dispatch from scratch. Checking an orphaned
submission's status requires a local `xcrun notarytool store-credentials`
run with the same three notary secrets (`NOTARY_KEY_P8`, `NOTARY_KEY_ID`,
`NOTARY_ISSUER_ID`).

### Nightly lane

`release.yml` also runs on a daily `schedule` (09:00 UTC) to publish a rolling
`nightly` GitHub **prerelease**. It reuses the exact release job — same
environment, cache, keychain lifecycle, and fail-closed validation — and only
differs in three places: version resolution, a pre-flight gate, and how the
artifact is published.

- **Gate (`nightly-gate`).** Runs first, on Ubuntu, and decides `should_build`
  fail-safe (default: skip). It builds only when main *changed* since the last
  complete nightly **and** the exact commit passed Cheap guards:
  - *Skip-if-unchanged* compares `github.sha` to the commit the `nightly` tag
    ref points at (not `target_commitish`, which reads back as `main` once the
    tag exists), and also requires the `awesoMux-nightly.dmg` asset to be
    present so a half-published channel is rebuilt rather than skipped forever.
  - *Skip-if-main-red* requires a completed, successful push-triggered
    `Cheap guards` run for that exact SHA. Native CI does not run on main
    pushes (see `docs/ci.md`), so Cheap guards is the real per-main-push gate.
  - Any transient `gh` error leaves `should_build` false; the next cron
    recovers. The gate never signs on uncertainty.
- **Test gate (`release-tests`).** Once the gate opts in, the complete Swift
  and zmx suites run on the exact nightly commit before signing. A red suite
  blocks the nightly publish entirely — nightlies ship only on green tests.
- **Version.** `CFBundleShortVersionString` is `0.0.<YYYYMMDD>` (numeric X.Y.Z;
  the string rejects suffixes). `CFBundleVersion` stays the commit count, which
  is monotonic along main. Because nightlies replace the stable app in place
  (single bundle id), the build number is monotonic *within* the nightly
  channel but is not globally ordered against a stable release cut from an older
  commit.
- **Publish.** A rolling `nightly` prerelease carries stable-named assets
  `awesoMux-nightly.dmg` + `.sha256`. Each run deletes the prior release and its
  tag, then recreates both at the new commit, so the tag always points at the
  built commit. The Linux bridge helpers are release/tag scope and are not
  attached to nightlies.
- **Updater isolation.** Nightlies execute `build_release.sh` without
  `--enable-sparkle`, receive neither Sparkle key, and never generate or publish
  an appcast. They remain disconnected from the stable update feed.
- **Unattended operation.** By default the nightly reuses the reviewer-gated
  `release` environment, so each cron waits for the same manual approval a real
  release does. To run nightlies hands-off, create a dedicated environment
  holding the same five secrets with a main-only deployment rule and **no**
  required reviewers, then set the repo variable `NIGHTLY_ENVIRONMENT` to its
  name. That is a deliberate trust-boundary choice: every merged main commit can
  then reach the signing/notary secrets automatically.

### Publish the field guide

The website builds the [field guide](guide.md) from the latest stable GitHub
release with a matching DMG. The launch copy says **Next release** while
`v0.29.1` is current. Drafts, nightlies, prereleases and merges to `main`
do not change the public guide. Check the guide at the release commit
before tagging.

Once per repository, configure the `release` environment with the variable
`GUIDE_WEBSITE_REPOSITORY` (owner/repository) and secret `GUIDE_WORKFLOW_TOKEN`.
Use a fine-grained token with Actions write access to the website repository
only. Its `refresh-guide.yml` workflow must already be on the website's main
branch and configured for the production Space. Website credentials stay there.

On publication **Publish field guide** waits for the existing `release`
environment review. After approval it requests the website workflow. It
does not wait for deployment. The website independently reads the latest
release, rebuilds and compares the live Markdown with the tag. If the request fails,
fix its configuration and rerun the job. If the site build fails or you
withdraw a release, run **Refresh field guide** on the website's main branch
after checking which release is latest. Never substitute the app's main branch
for a missing tagged guide.

### Per-release checklist

- [ ] Create release branch or use the protected release commit.
- [ ] Confirm version and build number.
- [ ] Run pre-release freeze checklist. (Manual belt-and-braces: the tag push
      itself is gated — `release.yml`'s `release-tests` job runs the complete
      suite before any signing step and blocks the release on failure. The
      freeze checklist still catches breakage earlier, without a tag.)
- [ ] Produce the draft GitHub Release:
  - [ ] Alternative (ad-hoc/pipeline testing): manually dispatch the Release
        workflow (Actions → Release → `version`, optionally
        `create_draft_release: true`) and approve the environment gate.
  - [ ] Emergency only: dispatch with `skip_tests: true` to bypass the
        `release-tests` gate. Tag pushes and nightlies cannot skip it; keep
        skipping exceptional and record why in the release notes.
  - [ ] Maintainer bypass (a tagged release without the suite): dispatch with
        `version`, `create_draft_release: true`, and `skip_tests: true`, then
        publish the draft. GitHub creates the `v*` tag at publish time, so the
        result is a normal tagged release with assets and appcast — nothing in
        the publish path depends on how the tag came to exist. Publishing also
        re-triggers `release.yml` on the tag lane (tests cannot be skipped
        there): expect a second run that waits on the `release` environment
        gate and then fails at the published-release collision check. Dismiss
        it — the dispatch run already shipped the assets.
  - [ ] Normal path: create and push the annotated tag
        (`git tag -a v0.2.0 -m "v0.2.0" && git push origin v0.2.0`); the
        workflow builds, signs, notarizes, and drafts the release
        automatically. Approve the `release` environment gate when prompted,
        then review and publish the draft.
- [ ] Wait for the release workflow to produce the draft GitHub Release.
- [ ] Download the draft artifact on a clean Mac.
- [ ] Install/open from the downloaded artifact.
- [ ] Confirm Gatekeeper accepts the app.
- [ ] Confirm the app shows the expected version/build.
- [ ] Confirm session smoke still works from the installed app.
- [ ] Review generated checksums.
- [ ] Inspect `appcast.xml`: signed feed, no deltas, and one enclosure URL for
      `awesoMux-X.Y.Z.dmg` under the versioned GitHub Release.
- [ ] Review release notes.
- [ ] Compare the [guide](guide.md) at the release commit with the release notes.
- [ ] Publish GitHub Release.
- [ ] Check **Publish field guide** and the website's **Refresh field guide**.
      Confirm [the guide](https://awesomux.app/docs/) shows the download version.
- [ ] Announce release in the chosen channels.
- [ ] Watch early feedback/crashes/issues.
- [ ] If broken:
  - [ ] mark the release as withdrawn or prerelease as appropriate
  - [ ] publish a known issue
  - [ ] cut a patch tag

## Homebrew cask path

Goal: let users install the public release with:

```sh
brew tap interactive-buffoonery/tap
brew install --cask awesomux
```

Longer term, if the project meets Homebrew's public acceptance expectations, the
same cask can be submitted to `Homebrew/homebrew-cask` so users can run:

```sh
brew install --cask awesomux
```

Use a cask, not a formula. awesoMux ships a native `.app` bundle and bundled
helper executables; Homebrew formulae are for source-built packages, while casks
install precompiled, upstream-signed app artifacts.

The cask always consumes the signed, notarized, stapled GitHub Release artifact.
Publishing a stable release triggers `.github/workflows/homebrew-cask.yml`, which
verifies that artifact and its checksum before opening a pull request in the
organization tap. Cask updates never push directly to the tap's `main` branch.
It declares `auto_updates true` exactly once because Sparkle updates the same
installed app independently of `brew upgrade`.

### Automated tap pull requests

Store `HOMEBREW_TAP_TOKEN` in the awesoMux repository's protected `release`
environment. Use a fine-grained credential limited to
`Interactive-Buffoonery/homebrew-tap` with repository metadata read access plus
contents and pull requests read/write access. Do not use a broad personal token.

The automation checks out its helper from awesoMux's default branch rather than
from release assets or pull-request code. It receives the tap credential only
after validating the published release metadata and DMG checksum. Drafts,
prereleases, workflow dispatches, tag pushes, and pull requests cannot trigger
the tap update workflow.

The generated `chore/awesomux-<version>` branch must pass the tap's ARM64 macOS
and Ubuntu checks before merge. The tap does not run an Intel lane while the
cask declares `depends_on arch: :arm64`.

### Per-Homebrew-release checklist

- [ ] Publish the stable GitHub Release artifact first.
- [ ] Confirm the `Update Homebrew cask` workflow verifies the public DMG and
      opens `chore/awesomux-<version>` in the organization tap.
- [ ] Review the generated cask diff (`version` and `sha256`; also review `url`
      or `depends_on` whenever packaging or platform support changes).
- [ ] Require the tap's ARM64 macOS and Ubuntu checks to pass before merge.
- [ ] Install from the local tap:
  - [ ] `brew install --cask awesomux`
- [ ] Confirm install location and launch behavior:
  - [ ] `/Applications/awesoMux.app` exists
  - [ ] app launches from Finder/open
  - [ ] app shows the expected version/build
  - [ ] app can create a terminal session
- [ ] Confirm upgrade behavior from the previous cask version.
- [ ] From a Cask-installed N build, complete the Sparkle update to N+1 and
      confirm `brew upgrade` cannot replace it with an older stable artifact.
- [ ] Confirm uninstall leaves expected user data in place.
- [ ] Confirm `brew zap --cask awesomux` removes only intended user data.
- [ ] Run `brew audit --cask awesomux`.
- [ ] Run `brew style awesomux`.
- [ ] Merge the tap pull request; never bypass its checks with a direct push.
- [ ] Add Homebrew install instructions to the GitHub Release notes:

```sh
brew tap interactive-buffoonery/tap
brew install --cask awesomux
```

## Security checklist

- [ ] Signing secrets never run on `pull_request` from forks.
- [ ] Release workflows use protected environments.
- [ ] Release workflows check out trusted refs only.
- [ ] Any artifact uploaded to GitHub is built from the tagged commit.
- [ ] Generated artifacts include checksums.
- [ ] Release scripts do not read or print private signing credentials.
- [ ] Temporary keychains are deleted after CI signing.
- [ ] App Store Connect API keys are scoped as narrowly as practical.
- [ ] Homebrew cask updates point only to signed, notarized public release
      artifacts.
- [ ] Homebrew cask `sha256` matches the exact published artifact.
- [x] Homebrew tap automation cannot be triggered from untrusted PR code.
- [ ] Notarization logs are reviewed when notarization fails.
- [ ] Public release notes avoid internal reviewer/persona names.

## External references

- [Distributing software on macOS](https://developer.apple.com/macos/distribution/)
- [Signing Mac Software with Developer ID](https://developer.apple.com/developer-id/)
- [Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
- [Upload builds to App Store Connect](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/)
- [TestFlight overview](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/)
- [Invite external testers](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/)
- [Upcoming requirements](https://developer.apple.com/news/upcoming-requirements/)
- [Homebrew: How to Create and Maintain a Tap](https://docs.brew.sh/How-to-Create-and-Maintain-a-Tap)
- [Homebrew: Cask Cookbook](https://docs.brew.sh/Cask-Cookbook)
- [Homebrew: Adding Software to Homebrew](https://docs.brew.sh/Adding-Software-to-Homebrew)
- [Homebrew: Acceptable Casks](https://docs.brew.sh/Acceptable-Casks)
- [Homebrew: How to Open a Pull Request](https://docs.brew.sh/How-To-Open-a-Homebrew-Pull-Request)
