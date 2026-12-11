#!/usr/bin/env python3
"""Build the awesoMux extension in a generated clone, preserving vendor/ghostty."""

import argparse
import hashlib
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tarfile
import time


ROOT = Path(__file__).resolve().parent.parent
INPUTS = (
    Path(__file__),
    ROOT / "native/ghostty/scrollback.zig",
    ROOT / "native/ghostty/embedded-scrollback.zig.inc",
    ROOT / "Sources/GhosttyKit/AwesoMuxGhostty.h",
    ROOT / "native/shell-integration/ssh-mouse-recovery.zsh",
    ROOT / "native/ghostty/link-paths.zig",
    ROOT / "native/shell-integration/ssh-compat.zsh",
    ROOT / "native/shell-integration/ssh-compat.fish",
    ROOT / "native/ghostty/remote-pwd.zig",
    ROOT / "native/ghostty/remote-pwd-tests.zig.inc",
    ROOT / "native/ghostty/remote-pwd-message.zig.inc",
    ROOT / "native/ghostty/remote-pwd-stream.zig.inc",
    ROOT / "native/ghostty/remote-pwd-surface.zig.inc",
    ROOT / "native/ghostty/remote-pwd-generation.zig.inc",
    ROOT / "native/ghostty/remote-pwd-capi.zig.inc",
    ROOT / "native/ghostty/command-status.zig",
    ROOT / "native/ghostty/command-status-tests.zig.inc",
    ROOT / "native/ghostty/kitty-clear-tests.zig.inc",
    ROOT / "native/libxev/kqueue.patch",
    ROOT / "native/libxev/batch-regression.zig.inc",
    ROOT / "native/libxev/machport.patch",
    ROOT / "native/libxev/machport-regressions.zig.inc",
    ROOT / "native/shell-integration/awesomux-ssh.sh",
)


REMOTE_PWD_INSERTIONS = (
    ("src/renderer/State.zig", "const renderer = @import(\"../renderer.zig\");\n",
     ROOT / "native/ghostty/remote-pwd-generation.zig.inc"),
    ("src/apprt/embedded.zig", "pub const CAPI = struct {\n",
     ROOT / "native/ghostty/remote-pwd-capi.zig.inc"),
    ("src/apprt/surface.zig", "    pwd_change: WriteReq,\n",
     ROOT / "native/ghostty/remote-pwd-message.zig.inc"),
    ("src/termio/stream_handler.zig", "    fn reportPwd(self: *StreamHandler, url: []const u8) !void {\n",
     ROOT / "native/ghostty/remote-pwd-stream.zig.inc"),
    ("src/Surface.zig", "        .close => self.close(),\n",
     ROOT / "native/ghostty/remote-pwd-surface.zig.inc"),
)


def inject_remote_pwd(staging):
    # Check every anchor before writing any generated source.
    for relative, marker, _ in REMOTE_PWD_INSERTIONS:
        if (staging / relative).read_text().count(marker) != 1:
            raise RuntimeError("Ghostty remote PWD insertion changed: " + relative)
    for relative, marker, fragment in REMOTE_PWD_INSERTIONS:
        path = staging / relative
        path.write_text(path.read_text().replace(marker, marker + fragment.read_text(), 1))
    module = staging / "src/terminal/awesomux_remote_pwd.zig"
    module.parent.mkdir(parents=True, exist_ok=True)
    module.write_text((ROOT / "native/ghostty/remote-pwd.zig").read_text()
                      + (ROOT / "native/ghostty/remote-pwd-tests.zig.inc").read_text())


COMMAND_STATUS_ANCHOR = """                // The specification seems to not specify the type but
                // other terminals accept 32-bits, but exit codes are really
                // bytes, so we just do our best here.
                const code: u8 = code: {
                    const raw: i32 = cmd.readOption(.exit_code) orelse 0;
                    break :code std.math.cast(u8, raw) orelse 1;
                };

                self.surfaceMessageWriter(.{ .stop_command = code });
"""
COMMAND_STATUS_REPLACEMENT = """                const code: ?u8 = @import("../terminal/awesomux_command_status.zig").exitCode(cmd);
                self.surfaceMessageWriter(.{ .stop_command = code });
"""


def inject_command_status(staging):
    handler = staging / "src/termio/stream_handler.zig"
    source = handler.read_text()
    if source.count(COMMAND_STATUS_ANCHOR) != 1:
        raise RuntimeError("Ghostty command status conversion changed; review unknown-status handling")
    handler.write_text(source.replace(COMMAND_STATUS_ANCHOR, COMMAND_STATUS_REPLACEMENT, 1))
    shutil.copyfile(
        ROOT / "native/ghostty/command-status.zig",
        staging / "src/terminal/awesomux_command_status.zig",
    )
    with (staging / "src/apprt/action.zig").open("a") as file:
        file.write((ROOT / "native/ghostty/command-status-tests.zig.inc").read_text())


KITTY_CLEAR_ANCHOR = "        self.kitty_images.eraseHistory(self.io, self, bl);\n"
KITTY_STORAGE_ANCHOR = """    pub fn eraseHistory(
        self: *ImageStorage,
        io: std.Io,
        s: *terminal.Screen,
        bl: ?point.Point,
    ) void {
"""
KITTY_RESIZE_ANCHOR = "    if (self.no_scrollback) self.pages.eraseHistory(null);\n"
KITTY_RESIZE_REPLACEMENT = "    if (self.no_scrollback) self.eraseHistory(null);\n"


def inject_kitty_clear(staging):
    """Retain the resize cleanup hook and regressions around upstream history cleanup."""
    screen = staging / "src/terminal/Screen.zig"
    storage = staging / "src/terminal/kitty/graphics_storage.zig"
    source = screen.read_text()
    storage_source = storage.read_text()
    if (source.count(KITTY_CLEAR_ANCHOR) != 1
            or source.count(KITTY_RESIZE_ANCHOR) != 1
            or storage_source.count(KITTY_STORAGE_ANCHOR) != 1):
        raise RuntimeError("Ghostty history image cleanup changed; review before building")
    screen.write_text(source.replace(KITTY_RESIZE_ANCHOR, KITTY_RESIZE_REPLACEMENT, 1))
    with (staging / "src/renderer/image.zig").open("a") as file:
        file.write((ROOT / "native/ghostty/kitty-clear-tests.zig.inc").read_text())


LIBXEV_URL = "https://deps.files.ghostty.org/libxev-819ffa180ca20e31c7eded74e2e1aceb1eab557f.tar.gz"
LIBXEV_HASH = "libxev-0.0.0-86vtc8QQFACz0sVc7U-VDiDIgH-XfBuEY5JpABLjHNpn"


def extract_libxev(archive, destination):
    destination.mkdir()
    for member in archive.getmembers():
        relative = Path(member.name)
        if relative.is_absolute() or ".." in relative.parts:
            raise RuntimeError("Unsafe libxev archive path: " + member.name)
        target = destination / relative
        if member.isdir():
            target.mkdir(parents=True, exist_ok=True)
        elif member.isfile():
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(member) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output)
            target.chmod(member.mode & 0o755)
        else:
            raise RuntimeError("Unsupported libxev archive entry: " + member.name)


def fetch_libxev(zig, cache, attempts=3):
    for attempt in range(1, attempts + 1):
        try:
            return subprocess.check_output(
                [zig, "fetch", LIBXEV_URL], text=True, timeout=120,
                env=dict(os.environ, ZIG_GLOBAL_CACHE_DIR=str(cache)),
            ).strip()
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError):
            if attempt == attempts:
                raise
            print(f"libxev fetch attempt {attempt} failed; retrying", file=sys.stderr, flush=True)
            time.sleep(15 * attempt)


def inject_libxev(staging, zig):
    manifest = staging / "build.zig.zon"
    source = manifest.read_text()
    declarations = list(re.finditer(r"        \.libxev = \.\{.*?\n        \},", source, re.DOTALL))
    if len(declarations) != 1:
        raise RuntimeError("Ghostty libxev declaration changed; review the kqueue patch")
    declaration = declarations[0].group()
    if (declaration.count(f'.url = "{LIBXEV_URL}"') != 1
            or declaration.count(f'.hash = "{LIBXEV_HASH}"') != 1):
        raise RuntimeError("Ghostty libxev pin changed; review the kqueue patch")
    cache = staging / ".awesomux-libxev-cache"
    package_hash = fetch_libxev(zig, cache)
    if package_hash != LIBXEV_HASH:
        raise RuntimeError("Fetched libxev package hash differs from the Ghostty pin")
    # Zig 0.17 stores fetched packages as archives rather than unpacked trees.
    unpacked = cache / "source"
    with tarfile.open(cache / "p" / (package_hash + ".tar.gz")) as file:
        extract_libxev(file, unpacked)
    manifests = list(unpacked.rglob("build.zig.zon"))
    if len(manifests) != 1:
        raise RuntimeError("Unexpected libxev source archive layout")
    package = staging / "pkg/awesomux-libxev"
    shutil.copytree(manifests[0].parent, package)
    command = ["git", "apply", "--directory=pkg/awesomux-libxev"]
    for name in ("kqueue.patch", "machport.patch"):
        patch = str(ROOT / "native/libxev" / name)
        subprocess.run(command + ["--check", patch], cwd=staging, check=True)
        subprocess.run(command + [patch], cwd=staging, check=True)
    with (package / "src/backend/kqueue.zig").open("a") as file:
        for name in ("batch-regression.zig.inc", "machport-regressions.zig.inc"):
            file.write("\n" + (ROOT / "native/libxev" / name).read_text())
    manifest.write_text(source.replace(declaration, '        .libxev = .{ .path = "./pkg/awesomux-libxev", .lazy = true },', 1))


def fingerprint():
    digest = hashlib.sha256()
    for path in INPUTS:
        digest.update(path.name.encode() + b"\0" + path.read_bytes() + b"\0")
    return digest.hexdigest()


def prepare(vendor, destination, zig="zig"):
    sha = subprocess.check_output(["git", "-C", str(vendor), "rev-parse", "HEAD"], text=True).strip()
    identity = sha + "-" + fingerprint()
    target = destination / identity
    if (target / ".awesomux-extension").is_file():
        return target
    destination.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".staging-", dir=destination))
    try:
        subprocess.run(["git", "clone", "--quiet", "--shared", "--no-checkout", str(vendor), str(staging)], check=True)
        subprocess.run(["git", "-C", str(staging), "checkout", "--quiet", "--detach", sha], check=True)
        inject_libxev(staging, zig)
        inject_remote_pwd(staging)
        inject_command_status(staging)
        inject_kitty_clear(staging)
        embedded = staging / "src/apprt/embedded.zig"
        source = embedded.read_text()
        marker = "pub const CAPI = struct {\n"
        if source.count(marker) != 1:
            raise RuntimeError("Ghostty CAPI changed; review the scrollback extension before building")
        source = source.replace(marker, marker + INPUTS[2].read_text(), 1)
        embedded.write_text(source)
        shutil.copyfile(INPUTS[1], staging / "src/terminal/awesomux_scrollback.zig")
        terminal = staging / "src/terminal/main.zig"
        with terminal.open("a") as file:
            file.write('\n// awesoMux native safety regression tests.\ntest { _ = @import("awesomux_scrollback.zig"); }\n')
        with terminal.open("a") as file:
            file.write('\ntest { _ = @import("awesomux_remote_pwd.zig"); }\n')
        config = staging / "src/config/Config.zig"
        source = config.read_text()
        marker = ".regex = url.regex,"
        if source.count(marker) != 1:
            raise RuntimeError("Ghostty link detector changed; review the path extension before building")
        config.write_text(source.replace(marker, '.regex = @import("awesomux_link_paths.zig").regex,', 1))
        shutil.copyfile(INPUTS[5], staging / "src/config/awesomux_link_paths.zig")
        integration = staging / "src/shell-integration/zsh"
        shutil.copyfile(INPUTS[4], integration / "awesomux-ssh-mouse-recovery")
        shutil.copyfile(INPUTS[6], integration / "awesomux-ssh-compat")
        shutil.copyfile(
            INPUTS[7],
            staging / "src/shell-integration/fish/vendor_conf.d/awesomux-ssh-compat.fish",
        )
        # Run as `/bin/sh <path>`: Ghostty installs resources without the executable bit.
        shutil.copyfile(ROOT / "native/shell-integration/awesomux-ssh.sh", staging / "src/shell-integration/awesomux-ssh")
        with (integration / ".zshenv").open("a") as file:
            file.write(
                '\nif [[ -o interactive ]]; then\n'
                "    'builtin' 'source' \"$GHOSTTY_RESOURCES_DIR/shell-integration/zsh/awesomux-ssh-compat\"\n"
                'fi\n'
                'if [[ ${AWESOMUX_SSH_MOUSE_RECOVERY:-} == 1 ]]; then\n'
                '    builtin unset AWESOMUX_SSH_MOUSE_RECOVERY\n'
                '    builtin source "$GHOSTTY_RESOURCES_DIR/shell-integration/zsh/awesomux-ssh-mouse-recovery"\n'
                'fi\n'
            )
        (staging / ".awesomux-extension").write_text(fingerprint() + "\n")
        staging.rename(target)
    finally:
        if staging.exists():
            shutil.rmtree(staging)
    return target


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fingerprint", action="store_true")
    parser.add_argument("--vendor", type=Path, default=ROOT / "vendor/ghostty")
    parser.add_argument("--destination", type=Path, default=ROOT / ".build/ghostty-sources")
    parser.add_argument("--zig", default="zig")
    args = parser.parse_args()
    print(fingerprint() if args.fingerprint else prepare(args.vendor, args.destination, args.zig))
