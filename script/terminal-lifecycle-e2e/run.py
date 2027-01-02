#!/usr/bin/env python3
"""Deterministic, manual native terminal lifecycle gate. No app build step."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import selectors
import shlex
import shutil
import signal
import socket as unix_socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
PRODUCTION = [
    "docs/shortcuts.md", "docs/amx-automation.md", "script/runtime-profile.sh", "script/native-ui.sh",
    "Sources/awesoMux/Views/AgentProjectTranscriptBrowser.swift",
    "Sources/AwesoMuxCore/Services/AgentProjectTranscripts.swift",
    "Sources/awesoMux/Services/AgentTranscriptPaneInputs.swift",
    "Sources/awesoMux/Services/AgentTranscriptOpener.swift",
    "Sources/awesoMux/App/AwesoMuxApp.swift",
    "Sources/awesoMux/App/AppDelegate.swift",
    "Sources/AwesoMuxCore/Services/QuitRiskPolicy.swift",
    "Sources/awesoMux/Services/QuitTerminationPolicy.swift",
    "Sources/AwesoMuxCore/QuitAlertPresentationPolicy.swift",
    "Sources/awesoMux/Services/ProcessLivenessProbe.swift",
    "Sources/awesoMux/Views/GhosttySurface/GhosttySurfaceTerminalEvents.swift",
    "Sources/AwesoMuxCore/Models/TerminalPane.swift",
    "Sources/awesoMux/Services/BridgeGenerationRegistry.swift",
    "Sources/awesoMux/Services/SessionPersistence.swift",
    "Sources/AwesoMuxCore/Models/WorkingDirectoryValidator.swift",
    "Sources/AwesoMuxCore/Stores/SessionRestoreReducer.swift",
    "Sources/AwesoMuxConfig/AppRuntimeProfile.swift",
    "Sources/awesoMux/Services/AmxBackend.swift",
    "Sources/awesoMux/Services/AmxWatchKey.swift",
    "Sources/AwesoMuxLocalAPI/LocalAmxConnection.swift",
    "Sources/awesoMux/Services/KeyboardShortcutCatalog.swift",
    "Sources/awesoMux/Services/DestructivePaneActionConfirmationPolicy.swift",
    "Sources/awesoMux/Views/TerminalSplitLayoutView.swift",
    "Sources/awesoMux/Views/GhosttySurface/GhosttySurfaceNSView.swift",
    "Sources/awesoMux/Views/GhosttySurface/GhosttySurfaceAccessibility.swift",
    "Sources/awesoMux/Views/GhosttySurface/GhosttySurfaceAccessibilityScreenContentsCache.swift",
    "Sources/awesoMux/Views/GhosttySurface/GhosttySurfaceProcessExitHandler.swift",
    "Sources/awesoMux/Views/GhosttySurface/GhosttySurfaceInputBridge.swift",
    "Sources/AwesoMuxCore/Stores/SessionStore.swift",
    "Sources/AwesoMuxCore/Models/SessionSnapshot.swift",
    "Sources/AwesoMuxCore/Stores/RecentlyClosedWorkspaceReducer.swift",
    "Sources/awesoMux/App/NSAlert+KeyboardAccept.swift",
    "Sources/awesoMux/Services/GhosttyConfigManager.swift",
    "Sources/awesoMux/Services/FirstRunTourController.swift",
    "Sources/awesoMux/Services/NotificationPrimePolicy.swift",
    "Sources/awesoMux/Services/WorkspaceNotificationBridge.swift",
    "Sources/AwesoMuxConfig/NotificationConfig.swift",
    "Sources/AwesoMuxConfig/NotificationPreferences.swift",
    "Sources/AwesoMuxConfig/ConfigPathResolver.swift",
    "docs/adr/0002-window-close-keybinding-model.md",
    "vendor/ghostty", "vendor/zmx",
]

class Blocked(Exception):
    pass


def output_batches_match(text, batches):
    """Reject missing, duplicated, malformed or reordered lines across all emitted batches."""
    if not batches or any(not batch["prefix"] or not batch["lines"]
                          or any(not line.startswith(batch["prefix"] + "_") for line in batch["lines"])
                          for batch in batches):
        return False
    expected = [line for batch in batches for line in batch["lines"]]
    observed = [line for line in text.replace("\r", "").split("\n") if "TL_OUTPUT_" in line]
    return observed == expected


# Used only with fresh, owned fixture profiles. The Local API cannot supply a
# snapshot while the app is stopped, and native attach could claim leadership.
def managed_history(path, key_path, identity):
    def receive(stream):
        header = stream.read(8)
        if len(header) != 8:
            raise RuntimeError("Incomplete managed Watch header")
        tag, length = struct.unpack("<BI3x", header)
        if length > 8 * 1024 * 1024:
            raise RuntimeError("Oversized managed Watch response")
        body = stream.read(length)
        if len(body) != length:
            raise RuntimeError("Incomplete managed Watch response")
        return tag, body

    with unix_socket.socket(unix_socket.AF_UNIX, unix_socket.SOCK_STREAM) as connection:
        connection.settimeout(2)
        connection.connect(str(path))
        with connection.makefile("rb") as stream:
            connection.sendall(struct.pack("<BI3x", 6, 0))
            tag, info = receive(stream)
            if tag != 6 or len(info) != 552 or info[545] != 1:
                raise RuntimeError("Expected managed Info from the owned lifecycle daemon")
            pid = int(identity["daemon_pid"])
            # Darwin SOL_LOCAL / LOCAL_PEERPID, after the daemon has accepted.
            if pid <= 0 or connection.getsockopt(0, 2) != pid \
                    or struct.unpack_from("=i", info, 548)[0] != pid \
                    or struct.unpack_from("=Q", info, 528)[0] != int(identity["created"]):
                raise RuntimeError("Lifecycle daemon identity changed before Watch")
            with os.fdopen(os.open(key_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as key_file:
                metadata = os.fstat(key_file.fileno())
                if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.getuid() \
                        or stat.S_IMODE(metadata.st_mode) != 0o600 or metadata.st_size != 32:
                    raise RuntimeError("Invalid lifecycle Watch key file")
                key = key_file.read(33)
            if len(key) != 32:
                raise RuntimeError("Incomplete lifecycle Watch key")
            connection.sendall(struct.pack("<BI3xBBHH", 26, 38, 2, 1, 24, 80) + key)
            for expected_tag, expected_length in ((27, 16), (28, 20)):
                tag, body = receive(stream)
                if tag != expected_tag or len(body) != expected_length:
                    raise RuntimeError("Lifecycle Watch handshake failed")
            tag, snapshot = receive(stream)
            if tag != 1:
                raise RuntimeError("Lifecycle Watch snapshot missing")
    # Strip VT formatting from the serialized snapshot. The fixture emits short
    # ASCII markers separated by line breaks and asserts their exact lines.
    formatting = rb"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[ -/]*[@-~])"
    return re.sub(formatting, b"", snapshot).decode("utf-8", "replace").replace("\r", "")


def run(argv, **kwargs):
    result = subprocess.run([str(x) for x in argv], capture_output=True, text=True,
                            timeout=kwargs.pop("timeout", 15), **kwargs)
    if result.returncode:
        raise RuntimeError(f"{argv[0]} exited {result.returncode}: {result.stderr.strip()}")
    return result.stdout.strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def open_fixture_root(value, temporary_directory):
    """Open an owned mode-0700 fixture directory below macOS user temp without following symlinks."""
    root = Path(value)
    if not root.is_absolute() or ".." in root.parts:
        raise Blocked("Fixture root must be an absolute path without parent traversal")
    temporary = temporary_directory.resolve(strict=True)
    # getconf may use the system /var alias; only that trusted prefix is canonicalized.
    relative = None
    for base in (temporary_directory, temporary):
        try:
            relative = root.relative_to(base)
            break
        except ValueError:
            pass
    if relative is None or not relative.parts:
        raise Blocked("Fixture root must be inside DARWIN_USER_TEMP_DIR")
    descriptor = os.open(temporary, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for component in relative.parts:
            child = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                            dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        metadata = os.fstat(descriptor)
        if metadata.st_uid != os.getuid() or stat.S_IMODE(metadata.st_mode) != 0o700:
            raise Blocked("Fixture root must be owned by the runner UID with mode 0700")
        return temporary / relative, descriptor
    except BaseException:
        os.close(descriptor)
        raise


def submodule_source(path):
    def git(*arguments):
        return subprocess.check_output(["git", *arguments], cwd=path)

    if any(entry.startswith(b"160000 ") for entry in git("ls-files", "--stage", "-z").split(b"\0")):
        raise RuntimeError("Nested submodules need explicit freshness capture: " + str(path))
    untracked = []
    for name in sorted(filter(None, git("ls-files", "--others", "--exclude-standard", "-z").split(b"\0"))):
        relative = Path(os.fsdecode(name))
        if any((path / parent).is_symlink() for parent in relative.parents):
            raise RuntimeError("Untracked path has a symlink parent: " + str(relative))
        file = path / relative
        if file.is_symlink():
            kind, content = "symlink", os.fsencode(os.readlink(file))
        else:
            with os.fdopen(os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
                if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                    raise RuntimeError("Unsupported untracked file: " + str(relative))
                kind, content = "file", stream.read()
        untracked.append([os.fsdecode(name), kind, hashlib.sha256(content).hexdigest()])
    return {"head": git("rev-parse", "HEAD").decode().strip(),
            "stagedDiffSHA256": hashlib.sha256(git("diff", "--cached", "--binary", "--no-ext-diff",
                                                   "--no-textconv", "--ignore-submodules=none", "HEAD")).hexdigest(),
            "unstagedDiffSHA256": hashlib.sha256(git("diff", "--binary", "--no-ext-diff",
                                                     "--no-textconv", "--ignore-submodules=none")).hexdigest(),
            "untrackedSHA256": hashlib.sha256(json.dumps(untracked, ensure_ascii=True).encode()).hexdigest()}


def source():
    paths = set(PRODUCTION)
    for name in PRODUCTION:
        path = ROOT / name
        if path.suffix == ".swift":
            paths.update(str(p.relative_to(ROOT)) for p in path.parent.glob(path.stem + "+*.swift"))
    paths.update(str(p.relative_to(ROOT)) for p in HERE.iterdir() if p.is_file())
    paths = sorted(paths)
    return {"head": run(["git", "rev-parse", "HEAD"], cwd=ROOT),
            "dirtyDiffSHA256": hashlib.sha256(subprocess.check_output(
                ["git", "diff", "HEAD", "--binary"], cwd=ROOT)).hexdigest(),
            "submodules": {p: submodule_source(ROOT / p) for p in paths if not (ROOT / p).is_file()},
            "files": {p: (digest(ROOT / p) if (ROOT / p).is_file() else
                          run(["git", "rev-parse", "HEAD"], cwd=ROOT / p)) for p in paths}}


def poll(label, predicate, seconds=15):
    deadline = time.monotonic() + seconds
    while True:
        value = predicate()
        if value and time.monotonic() <= deadline:
            return value
        if time.monotonic() >= deadline:
            raise RuntimeError("Deadline: " + label)
        time.sleep(0.1)


def observe_process(pid):
    result = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "stat=,lstart=,comm="],
                            capture_output=True, text=True, timeout=5,
                            env=dict(os.environ, TZ="UTC", LC_ALL="C"))
    raw = result.stdout.strip()
    if result.returncode == 1 and not raw:
        return {"running": False, "state": "absent", "raw": raw}
    if result.returncode:
        raise RuntimeError("Process observation failed: " + result.stderr.strip())
    if not raw:
        return {"running": False, "state": "absent", "raw": raw}
    fields = raw.split(None, 6)
    if fields[0].startswith("Z"):
        return {"running": False, "state": fields[0], "raw": raw}
    if len(fields) != 7:
        raise RuntimeError("Malformed process observation: " + raw)
    return {"running": True, "state": fields[0], "raw": raw,
            "processStart": " ".join(fields[1:6]), "executableRaw": fields[6],
            "executableCanonical": str(Path(fields[6]).resolve())}


def alive(pid):
    return observe_process(pid)["running"]


def diagnostic_command(argv, path, seconds=8, limit=1024 * 1024):
    """Bound tool lifetime and retained bytes; always reap our diagnostic child."""
    evidence = {"command": [str(arg) for arg in argv], "path": str(path),
                "timeoutSeconds": seconds, "byteLimit": limit}
    with path.open("wb") as stream, selectors.DefaultSelector() as selector:
        process = subprocess.Popen(evidence["command"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            selector.register(process.stdout, selectors.EVENT_READ)
            deadline = time.monotonic() + seconds
            retained = 0
            while selector.get_map():
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    evidence["timedOut"] = True
                    break
                for key, _ in selector.select(min(remaining, 0.1)):
                    chunk = os.read(key.fd, min(65536, limit - retained + 1))
                    if not chunk:
                        selector.unregister(key.fileobj)
                        continue
                    stream.write(chunk[:limit - retained])
                    retained += len(chunk)
                    if retained > limit:
                        evidence["truncated"] = True
                        break
                if evidence.get("truncated"):
                    break
            evidence["retainedBytes"] = min(retained, limit)
        finally:
            if process.poll() is None:
                process.terminate()
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=1)
            process.stdout.close()
            evidence["returncode"] = process.returncode
    return evidence


def main():
    """Run the selected native journey and retain its result, diagnostics, and scoped cleanup."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--bundle", type=Path, default=ROOT / "dist/awesoMux.app")
    parser.add_argument("--check-prerequisites", action="store_true")
    journeys = parser.add_mutually_exclusive_group()
    journeys.add_argument("--terminal-tabs", action="store_true")
    journeys.add_argument("--scrollback", action="store_true")
    journeys.add_argument("--sidebar", action="store_true")
    journeys.add_argument("--pathbar", action="store_true")
    journeys.add_argument("--project-transcripts", action="store_true")
    parser.add_argument("--pull-request-fixture", type=Path,
                        help="Owned JSON fixture with profiles, remote, branch and number for the terminal tabs journey")
    parser.add_argument("--issue-fixture", type=Path,
                        help="Owned JSON fixture with an awesoMux issue URL, optional isolated profiles and expected title")
    parser.add_argument("--document-find", action="store_true")
    parser.add_argument("--diagnose-startup", action="store_true",
                        help="Run one real isolated setup, then stop before the journey")
    parser.add_argument("--check-freshness", type=Path)
    args = parser.parse_args()
    pr_fixture = None
    if args.pull_request_fixture:
        if not args.terminal_tabs:
            parser.error("--pull-request-fixture requires --terminal-tabs")
        pr_fixture = json.loads(args.pull_request_fixture.read_text())
        if not re.fullmatch(r"https://github[.]com/[\w.-]+/[\w.-]+", pr_fixture["remote"]):
            parser.error("Pull request fixture remote must identify a GitHub.com repository")
        if not re.fullmatch(r"[\w][\w./-]*", pr_fixture["branch"]) or not int(pr_fixture["number"]) > 0:
            parser.error("Pull request fixture requires a branch and positive PR number")
    issue_fixture = None
    if args.issue_fixture:
        if not args.terminal_tabs:
            parser.error("--issue-fixture requires --terminal-tabs")
        issue_fixture = json.loads(args.issue_fixture.read_text())
        if not re.fullmatch(r"https://github[.]com/Interactive-Buffoonery/awesomux/issues/[1-9][0-9]*",
                            issue_fixture["url"], re.IGNORECASE):
            parser.error("Issue fixture must use a public awesoMux issue URL")
        if issue_fixture.get("profiles") and not issue_fixture.get("title"):
            parser.error("Issue fixture with isolated profiles requires an expected title")
        if issue_fixture.get("title") and not (issue_fixture.get("profiles") or pr_fixture):
            parser.error("Issue fixture with an expected title requires isolated profiles")
        if pr_fixture and issue_fixture.get("profiles"):
            parser.error("Provide isolated profiles through one fixture")
    if args.document_find and (not args.project_transcripts or args.diagnose_startup):
        parser.error("--document-find requires the project transcript journey")
    if args.diagnose_startup and (args.check_prerequisites or args.check_freshness):
        parser.error("--diagnose-startup requires a real setup")
    if args.check_freshness:
        fresh = json.loads(args.check_freshness.read_text())["source"] == source()
        print("fresh" if fresh else "stale: source/harness identity differs; rerun E2E")
        return 0 if fresh else 1
    if not args.output:
        parser.error("--output is required")
    output = args.output.resolve()
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    report = {"status": "blocked", "mode": "prerequisites" if args.check_prerequisites else ("startup" if args.diagnose_startup else ("project-transcripts" if args.project_transcripts else "lifecycle")),
              "steps": [], "screenshots": [], "cleanup": {"status": "not-needed"},
              "runnerContext": {"sshSessionPresent": any(key in os.environ for key in ("SSH_CONNECTION", "SSH_TTY"))}}
    helper = output / "native"
    app_pid = None
    launch_attempted = False
    launch_receipt = output / "launch-receipt.json"
    window_id = None
    profile = None
    owned_paths = []
    fixtures = None
    fixture_root = None
    fixture_identity = None
    fixture_helper = HERE / "fixture.py"
    launched = False
    env = None
    bundle = output / "run/awesoMux.app"
    binary = bundle / "Contents/MacOS/awesoMux"
    started = time.monotonic()

    def log(scenario, outcome, **evidence):
        entry = dict(scenario=scenario, outcome=outcome, elapsed=round(time.monotonic() - started, 3), **evidence)
        report["steps"].append(entry)
        with (output / "steps.jsonl").open("a") as stream:
            stream.write(json.dumps(entry) + "\n")
        save()

    def save():
        temporary = output / "report.next.json"
        temporary.write_text(json.dumps(report, indent=2) + "\n")
        temporary.replace(output / "report.json")

    def owned_running():
        if app_pid is None:
            return False
        expected_start = " ".join(report["appProcessStart"].split())
        exit_deadline = None
        while True:
            observation = observe_process(app_pid)
            report["lastAppProcessObservation"] = observation
            if not observation["running"]:
                return False
            exiting = "E" in observation["state"]
            removed_comm = observation["executableRaw"] == "(" + binary.name + ")"
            if observation["processStart"] != expected_start or (
                    observation["executableCanonical"] != str(binary.resolve()) and not (exiting and removed_comm)):
                raise RuntimeError("Owned app executable/process-start identity changed: " + json.dumps(observation))
            if not exiting and exit_deadline is None:
                return True
            if exit_deadline is None:
                exit_deadline = time.monotonic() + 5
                report.setdefault("appExitingObservations", []).append(observation)
                save()
            if time.monotonic() >= exit_deadline:
                raise RuntimeError("Exiting owned app did not become absent/zombie: " + json.dumps(observation))
            time.sleep(0.1)

    def signal_owned(signum):
        if owned_running():
            event = {"signal": signum, "observation": report["lastAppProcessObservation"]}
            report.setdefault("signals", []).append(event)
            save()
            try:
                os.kill(app_pid, signum)
                event["outcome"] = "sent"
                save()
                return True
            except ProcessLookupError:
                event["outcome"] = "already-exited"
                save()
        return False

    def check_console():
        state = json.loads(run([helper, "session"]))
        report["consoleState"] = state
        save()
        if state.get("ready") is not True:
            raise Blocked("Interactive console unavailable: " + "; ".join(state.get("errors", ["Unknown console state"])))

    def helper_result(arguments, **kwargs):
        nonlocal launch_attempted
        try:
            return json.loads(run([helper, *arguments], **kwargs))
        except RuntimeError as error:
            marker = "Interactive console unavailable: "
            if marker in str(error):
                report["consoleState"] = json.loads(str(error).split(marker, 1)[1])
                if arguments[0] == "launch":
                    # The helper's only launch console guard precedes LaunchServices dispatch.
                    launch_attempted = False
                    report["launch"]["consoleBlockedBeforeDispatch"] = True
                save()
                raise Blocked(str(error)) from error
            raise

    def native(command, *extra):
        check_console()
        if not owned_running():
            raise RuntimeError("Owned app exited before native operation")
        return helper_result([command, app_pid, *extra])

    def snapshot():
        state = native("snapshot")
        if window_id is not None and state["windowID"] != window_id:
            raise RuntimeError("Owned window changed")
        return state

    def require_foreground(state):
        if not state["frontmost"]:
            raise Blocked(f"Test app lost foreground focus to PID {state['frontmostPID']}")

    def menu(group, title):
        require_foreground(snapshot())
        require_foreground(native("menu", window_id, group, title))
        log("dispatch", "sent", menu=group, item=title)

    def capture(name):
        snapshot()
        try:
            evidence = native("screenshot", window_id, output / (name + ".png"))
        except Exception as error:
            raise Blocked("Required window PNG unavailable: " + str(error)) from error
        evidence["sha256"] = digest(Path(evidence["path"]))
        report["screenshots"].append(evidence)
        save()
        return evidence

    def retain_startup_diagnostics():
        """Collect bounded sample and log evidence after verifying the owned process identity."""
        if app_pid is None or "startupDiagnostics" in report:
            return
        evidence = {"pid": app_pid, "commands": []}
        report["startupDiagnostics"] = evidence
        try:
            # Sample before AX calls or cleanup can obscure the startup stall.
            if not owned_running():
                evidence["sampleSkipped"] = "Owned process already exited"
            else:
                evidence["sampleObservation"] = report["lastAppProcessObservation"]
                try:
                    evidence["commands"].append(diagnostic_command(
                        ["/usr/bin/sample", app_pid, "2", "10", "-file", "/dev/stdout"],
                        output / "startup-sample.txt"))
                except Exception as error:
                    evidence["sampleError"] = str(error)
            # Revalidate birth/executable before querying logs for this PID.
            owned_running()
            evidence["logObservation"] = report["lastAppProcessObservation"]
            start = report.get("launch", {}).get("requestedAtUTC")
            if start:
                end = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S+0000")
                evidence["commands"].append(diagnostic_command(
                    ["/usr/bin/log", "show", "--style", "compact", "--info", "--debug",
                     "--start", start, "--end", end, "--predicate", f"processIdentifier == {app_pid}"],
                    output / "startup-unified.log"))
            else:
                evidence["logSkipped"] = "Launch timestamp unavailable"
        except Exception as error:
            evidence["error"] = str(error)
        finally:
            (output / "startup-diagnostics.json").write_text(json.dumps(evidence, indent=2) + "\n")
            save()

    def retain_failure():
        """Retain startup diagnostics and any available owned-window failure evidence."""
        retain_startup_diagnostics()
        if app_pid:
            diagnostic_path = output / "failure-diagnostic.json"
            try:
                diagnostic = native("diagnose")
            except Exception as diagnostic_error:
                diagnostic = {"error": str(diagnostic_error), "pid": app_pid}
            diagnostic_path.write_text(json.dumps(diagnostic, indent=2) + "\n")
            report["failureDiagnostic"] = str(diagnostic_path)
        if app_pid and window_id:
            try:
                capture("last-failure")
            except Exception as capture_error:
                report["failureCaptureError"] = str(capture_error)

    def amx(*arguments):
        return run([bundle / "Contents/MacOS/amx", *arguments], env=env)

    def backend_rows():
        rows = [dict(field.strip().split("=", 1) for field in row.split("\t"))
                for row in amx("list").splitlines()]
        by_name = {row["name"]: row for row in rows}
        if any(not re.fullmatch(r"[0-9a-f-]{36}", name) for name in by_name):
            raise RuntimeError("Unexpected session inventory")
        if len(by_name) != len(rows):
            raise RuntimeError("Duplicate lifecycle daemon name")
        return by_name

    def history(session, identity):
        if not re.fullmatch(r"[0-9a-f-]{36}", session):
            raise RuntimeError("Unexpected lifecycle session ID")
        return managed_history(socket / session, support / "ManagedSessions/watch-key", identity)

    def sessions():
        listing = amx("list", "--short").splitlines()
        if any(not re.fullmatch(r"[0-9a-f-]{36}", item) for item in listing):
            raise RuntimeError("Unexpected session inventory")
        return set(listing)

    def receipt(path):
        return json.loads(path.read_text()) if path.exists() else None

    def title(session):
        return str(fixture_home / "panes" / session)

    def terminal_matches(description, session):
        prefix = "Terminal output, "
        return description.startswith(prefix + "/") and str(Path(description[len(prefix):]).resolve()) == title(session)

    def same_identity(data, session):
        return data and all(data.get(key) == value for key, value in identities[session].items())

    def type_into(session, text):
        readiness = {"session": session, "pollCount": 0, "lastObservation": None}
        def ready():
            state = native("input-ready", window_id, title(session))
            readiness["pollCount"] += 1
            readiness["lastObservation"] = state
            require_foreground(state)
            return state["ready"]
        try:
            poll("exact focused terminal", ready)
            result = native("type", window_id, title(session), "TL_PROMPT_" + report["runID"], text)
            readiness["delivery"] = result
            require_foreground(result)
            if not result["submitted"]:
                raise RuntimeError(result["reason"])
        finally:
            report.setdefault("inputReadiness", []).append(readiness)
            save()

    def response_for(nonce, session):
        return "TL_RESPONSE_" + hashlib.sha256((secret + nonce + session).encode()).hexdigest()[:20]

    def audit_challenges(read_history=True):
        ledger = report.get("challenges", [])
        if not ledger:
            return
        inventory = backend_rows() if read_history else {}
        histories = {session: history(session, row) for session, row in inventory.items()}
        for item in ledger:
            prefix = "response-" + item["nonce"] + "-"
            intended = prefix + item["session"] + ".json"
            for path in fixtures.glob(prefix + "*"):
                if path.name not in (intended, intended + ".next"):
                    raise RuntimeError("Challenge executed in sibling: " + path.name)
            for sibling in (set(item["siblings"]) | inventory.keys()) - {item["session"]}:
                if sibling in histories and any(marker in histories[sibling] for marker in (
                        response_for(item["nonce"], sibling), response_for(item["nonce"], item["session"]))):
                    raise RuntimeError("Challenge response in sibling history: " + sibling)

        return histories

    def challenge(session, scenario):
        """Verify and return a session-specific response; reject execution in any sibling."""
        nonce = secrets.token_hex(12)
        report.setdefault("challenges", []).append({"scenario": scenario, "nonce": nonce,
                                                   "session": session, "siblings": sorted(sessions() - {session})})
        save()
        type_into(session, f"{shlex.quote(sys.executable)} {shlex.quote(str(fixture_helper))} respond $$ {nonce}")
        response = response_for(nonce, session)
        def received():
            histories = audit_challenges()
            data = receipt(fixtures / ("response-" + nonce + "-" + session + ".json"))
            text = histories.get(session, "")
            return data if same_identity(data, session) \
                and data["response"] == response and response in text.splitlines() else None
        data = poll("challenge response " + scenario, received)
        poll("synthetic shell prompt ready", lambda: snapshot()["focusedValue"].rstrip().endswith(
            "TL_PROMPT_" + report["runID"]))
        histories = audit_challenges()
        (output / (scenario + "-history.txt")).write_text(histories[session])
        log(scenario, "pass", nonce=nonce, response=response, receipt=data)
        return response

    def launch_app(label):
        nonlocal app_pid, launched, launch_attempted, launch_receipt, window_id
        app_pid = None
        window_id = None
        launch_attempted = False
        launch_receipt = output / (label + "-launch-receipt.json")
        request_path = output / (label + "-launch-request.json")
        request_path.write_text(json.dumps({"bundle": str(bundle), "bundleID": profile["bundle"],
                                           "environment": env,
                                           "arguments": ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]}, indent=2))
        report["launch"] = {"method": "NSWorkspace.OpenConfiguration", "request": str(request_path),
                            "receipt": str(launch_receipt), "stdoutStderr": "not redirected by LaunchServices",
                            "requestedAtUTC": datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S+0000")}
        check_console()
        launch_attempted = True
        save()
        launch = helper_result(["launch", request_path, launch_receipt], env=env, timeout=20)
        app_pid = launch["pid"]
        launched = True
        report["appPID"] = app_pid
        report["appProcessStart"] = launch["processStart"]
        report["launch"]["identity"] = launch
        if not owned_running():
            raise RuntimeError("LaunchServices app exited before identity verification")
        save()
        report.setdefault("launches", []).append(dict(report["launch"]))
        save()

    def interrupted(signum, _frame):
        raise RuntimeError("Cancelled by signal " + str(signum))

    signal.signal(signal.SIGINT, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    code = 2
    try:
        report["source"] = source()
        save()
        if sys.platform != "darwin":
            raise Blocked("macOS GUI session required")
        for executable in ("swiftc", "trash", "codesign"):
            if not shutil.which(executable):
                raise Blocked("Missing executable: " + executable)
        if not (args.bundle / "Contents/MacOS/awesoMux").is_file() or not (args.bundle / "Contents/MacOS/amx").is_file():
            raise Blocked("Stage first: ./script/build_and_run.sh --stage-local-api-e2e")
        run(["swiftc", HERE / "native.swift", "-o", helper], timeout=120)
        prerequisites = json.loads(run([helper, "probe"]))
        report["prerequisites"] = prerequisites
        report["consoleState"] = prerequisites["consoleState"]
        if prerequisites["console"] is not True:
            raise Blocked("Interactive console unavailable: " + "; ".join(prerequisites["consoleState"]["errors"]))
        if not all(prerequisites[key] is True for key in ("accessibility", "screenCapture")):
            raise Blocked("GUI/Accessibility/Screen Recording prerequisite unavailable")
        socket_base = Path(run(["getconf", "DARWIN_USER_TEMP_DIR"]))
        fixture_override = os.environ.get("HEAVY_GATE_UI_FIXTURE_ROOT")
        if fixture_override is not None:
            fixture_root, descriptor = open_fixture_root(fixture_override, socket_base)
            try:
                fixtures = Path(tempfile.mkdtemp(prefix="native-ui-", dir=fixture_root))
                fixture_identity = os.stat(fixtures.name, dir_fd=descriptor, follow_symlinks=False)
            finally:
                os.close(descriptor)
        else:
            fixtures = output / "fixtures"
            fixtures.mkdir(mode=0o700)
        if fixture_root is not None:
            fixture_helper = fixtures / "fixture.py"
            shutil.copy2(HERE / "fixture.py", fixture_helper)
            if digest(fixture_helper) != digest(HERE / "fixture.py"):
                raise Blocked("Copied fixture helper differs from committed source")
        report["fixtures"] = {"path": str(fixtures), "temporary": fixture_root is not None,
                              "helper": str(fixture_helper), "helperSHA256": digest(fixture_helper)}
        save()
        fixture_home = fixtures / "home"
        fixture_home.mkdir(mode=0o700)
        # Pane directories stay inside the synthetic HOME: an outside-home CWD trips
        # WorkingDirectoryValidator.sanitizedRestoredDirectory's recovery warning on relaunch.
        (fixture_home / "panes").mkdir(mode=0o700)
        # These overrides belong only to isolated child processes, never this runner.
        env = {key: os.environ[key] for key in ("PATH", "USER", "LOGNAME", "__CF_USER_TEXT_ENCODING") if key in os.environ}
        env.update(HOME=str(fixture_home), CFFIXED_USER_HOME=str(fixture_home),
                   SHELL="/bin/zsh", ZDOTDIR=str(fixtures), XDG_CONFIG_HOME=str(fixture_home / ".config"),
                   TL_FIXTURES=str(fixtures), TMPDIR=str(socket_base) + "/", LANG="en_US.UTF-8", TZ="UTC", LC_ALL="C")
        resolved_paths = json.loads(run([helper, "paths"], env=env))
        expected_paths = {"home": str(fixture_home), "nsHome": str(fixture_home),
                          "support": str(fixture_home / "Library/Application Support"),
                          "environmentHome": str(fixture_home), "fixedHome": str(fixture_home)}
        canonical_paths = {key: str(Path(value).resolve()) for key, value in resolved_paths.items()}
        report["pathIsolation"] = {"expected": expected_paths, "resolved": resolved_paths,
                                   "canonicalResolved": canonical_paths}
        if canonical_paths != expected_paths:
            raise Blocked("Disposable HOME/Foundation path isolation probe mismatch")
        if args.check_prerequisites:
            report["ready"] = True
            report["reason"] = "Prerequisites ready; lifecycle not executed"
            log("prerequisites", "ready")
            code = 0
        else:
            run_dir = (fixtures if fixture_root is not None else output) / "run"
            bundle = run_dir / "awesoMux.app"
            binary = bundle / "Contents/MacOS/awesoMux"
            run_dir.mkdir(mode=0o700)
            profile_text = run(["/bin/bash", "-c", 'source "$1"; awesomux_resolve_profile "development:$(awesomux_worktree_id "$2")"; awesomux_print_profile',
                                "lifecycle", ROOT / "script/runtime-profile.sh", run_dir])
            profile = dict(line.split("=", 1) for line in profile_text.splitlines())
            socket = socket_base / profile["socket"]
            support = Path(canonical_paths["support"]) / profile["support"]
            config = fixture_home / ".config" / profile["config"]
            defaults_file = fixture_home / "Library/Preferences" / (profile["bundle"] + ".plist")
            for path in (socket, support, config, defaults_file):
                if path.exists() or path.is_symlink():
                    raise Blocked("Preexisting profile collision: " + str(path))
            for defaults_env in (None, env):
                defaults = subprocess.run(["defaults", "read", profile["bundle"]], capture_output=True,
                                          env=defaults_env, timeout=15)
                if defaults.returncode == 0:
                    raise Blocked("Preexisting defaults domain collision")
            report["profile"] = dict(profile, namespace=str(socket), supportPath=str(support), configPath=str(config))
            # Reserve collision-sensitive directories before copying or launching.
            for path in (socket, support, config):
                path.mkdir(mode=0o700, parents=True)
                owned_paths.append(path)
            (config / "config.toml").write_text(
                "[terminal]\ncommand_bridge_enabled = true\n"
                "[workspaces]\nconfirm_close_with_running_agent = true\n"
                "[notifications]\nmuted = true\n"
                + ("[appearance]\nui_text_scale = 1.35\nui_font = \"Georgia\"\n" if args.sidebar else "")
                + ("[appearance]\nui_text_scale = 1.35\ntheme = \"dark\"\n" if args.terminal_tabs else "")
                + (("[appearance]\nui_text_scale = " + os.environ.get("PR775_SCALE", "1.0") + "\nui_font = \"Georgia\"\n") if args.project_transcripts else ""))
            if pr_fixture:
                shutil.copyfile(pr_fixture["profiles"], support / "source-control-profiles.json")
            if issue_fixture and issue_fixture.get("profiles"):
                shutil.copyfile(issue_fixture["profiles"], support / "source-control-profiles.json")
            secret = secrets.token_hex(32)
            (fixtures / "secret").write_text(secret)
            report["runID"] = secrets.token_hex(6)
            shutil.copytree(args.bundle, bundle, symlinks=True)
            if fixture_root is not None:
                for path in bundle.rglob("*"):
                    if path.is_symlink() and not path.resolve().is_relative_to(bundle.resolve()):
                        raise Blocked("Copied app symlink escapes its bundle: " + str(path))
                if not (bundle / "Contents/Resources/awesoMux_DesignSystem.bundle").is_dir():
                    raise Blocked("Copied app lacks bundled design-system fonts")
            info = bundle / "Contents/Info.plist"
            metadata = plistlib.loads(info.read_bytes())
            metadata["CFBundleIdentifier"] = profile["bundle"]
            metadata["CFBundleDisplayName"] = profile["display"]
            metadata["CFBundleName"] = profile["display"]
            info.write_bytes(plistlib.dumps(metadata))
            run(["codesign", "--force", "--deep", "--sign", "-", bundle], timeout=60)
            run(["codesign", "--verify", "--deep", "--strict", bundle], timeout=60)
            report["signatureVerification"] = "codesign --verify --deep --strict: passed"
            report["binary"] = {"sourceBundle": str(args.bundle.resolve()), "path": str(binary),
                                "sha256": digest(binary), "amxSHA256": digest(bundle / "Contents/MacOS/amx")}
            branch = "feature/resize-the-path-bar-with-a-long-branch-name"
            setup_repo = f"git init -q -b {branch} && touch change-{{1..12}} || exit 92" if args.pathbar else ""
            if pr_fixture:
                pr_branch = shlex.quote(pr_fixture["branch"])
                pr_remote = shlex.quote(pr_fixture["remote"])
                setup_repo = f"git init -q -b {pr_branch} && git remote add origin {pr_remote} || exit 92"
            startup = f'''PS1='TL_PROMPT_{report["runID"]} '
[[ "$ZMX_SESSION" =~ '^[0-9a-f-]{{36}}$' ]] || exit 91
mkdir -m 700 -- "$HOME/panes/$ZMX_SESSION" && cd -P -- "$HOME/panes/$ZMX_SESSION" || exit 91
{setup_repo}
{shlex.quote(sys.executable)} {shlex.quote(str(fixture_helper))} register $$
printf '\\033]7;file://%s%s\\007\\033]2;%s\\007' "$HOST" "$PWD" "$PWD"
'''
            # libghostty launches shells via `/usr/bin/login -flp`, which resets HOME to the
            # account home before zmx inherits it, so .zshenv restores the synthetic HOME.
            (fixtures / ".zshenv").write_text(f'''if [[ "$CFFIXED_USER_HOME" != {shlex.quote(str(fixture_home))} || "$TL_FIXTURES" != {shlex.quote(str(fixtures))} || "$ZDOTDIR" != {shlex.quote(str(fixtures))} ]]; then
    print -u2 'Terminal lifecycle fixture startup isolation mismatch'
    exit 90
fi
export TL_HOME_BEFORE_FIXTURE="$HOME"
export TL_ZDOTDIR_AT_FIXTURE="$ZDOTDIR"
export HOME={shlex.quote(str(fixture_home))}
export GHOSTTY_SHELL_FEATURES=""
''')
            (fixtures / ".zshrc").write_text(startup)
            env.update(ZMX_DIR=str(socket), ZMX_DIR_MODE="700")
            if args.sidebar or args.terminal_tabs:
                run(["defaults", "write", profile["bundle"], "awesomux.sidebar.width", "-float", "250"], env=env)
            launch_app("initial")
            def initial_window():
                """Wait for one unambiguous owned content window and retain failed observations."""
                if not owned_running():
                    raise RuntimeError("Owned app exited before window readiness")
                try:
                    return native("snapshot")
                except RuntimeError as error:
                    if not any(message in str(error) for message in (
                            "Expected one owned standard AX/CG window",
                            "Exact owned AX/CG window correspondence unavailable")):
                        raise
                    return False
            try:
                state = poll("owned content window", initial_window)
            except BaseException as error:
                retain_startup_diagnostics()
                diagnostic_path = output / "window-readiness-diagnostic.json"
                try:
                    diagnostic = native("diagnose")
                except Exception as diagnostic_error:
                    diagnostic = {"error": str(diagnostic_error), "pid": app_pid}
                diagnostic["readinessFailure"] = str(error)
                diagnostic_path.write_text(json.dumps(diagnostic, indent=2) + "\n")
                report["windowReadinessDiagnostic"] = str(diagnostic_path)
                raise
            window_id = state["windowID"]
            report["windowID"] = window_id
            report["initialWindow"] = state
            activation = native("activate", window_id)
            report["activation"] = activation
            save()
            if not activation["activationRequested"]:
                raise RuntimeError("Cannot activate owned window: " + json.dumps(activation))
            def activated_window():
                """Return the owned window only after both app activation and window focus succeed."""
                observed = snapshot()
                report["lastActivationObservation"] = observed
                return observed if observed["frontmost"] and observed["ownedWindowFocused"] else None
            report["activatedWindow"] = poll("owned app/window focused after activation", activated_window)
            if state["terminals"] or sessions():
                raise RuntimeError("Fresh profile unexpectedly has an existing terminal")
            report["activeScenario"] = "TL01"
            menu("File", "New Workspace")
            def first_backend():
                state = snapshot()
                require_foreground(state)
                if state["modalCount"]:
                    raise Blocked("Unexpected owned modal before first backend; inspect retained diagnostic; no dialog action taken")
                return len(sessions()) == 1
            poll("first backend", first_backend)
            first = next(iter(sessions()))
            if args.terminal_tabs or args.project_transcripts or args.diagnose_startup or args.scrollback or args.pathbar or args.sidebar:
                data = poll("shell identity", lambda: receipt(fixtures / (first + ".json")))
                if data["session"] != first or data["profile"] != profile["profile"] \
                        or Path(data["namespace"]).resolve() != socket.resolve() or not alive(data["shellPID"]) \
                        or data["home"] != str(fixture_home) or data["fixedHome"] != str(fixture_home) \
                        or data["startupZDOTDIR"] != str(fixtures) or data["zdotdir"] != str(fixtures) \
                        or str(Path(data["cwd"]).resolve()) != title(first):
                    raise RuntimeError("Fixture shell/profile identity mismatch")
                identities = {first: data}
                report["identities"] = identities
            if args.diagnose_startup:
                poll("terminal ready", lambda: any(terminal_matches(t, first) for t in snapshot()["terminals"]))
                report["reason"] = "Startup ready; lifecycle and transcript journeys not executed"
                log("startup", "pass")
            elif args.terminal_tabs:
                report["mode"] = report["activeScenario"] = "terminal-tabs"
                def issue_journey(appearance):
                    nonlocal window_id
                    if not issue_fixture:
                        return
                    number = issue_fixture["url"].rsplit("/", 1)[1]
                    label = f"Issue #{number}"
                    expected = issue_fixture.get("title", "Set up Source Control for github.com")

                    def open_issue():
                        menu("Pane", "GitHub Issue…")
                        poll("issue URL field focused", lambda: native("issue-input-ready", window_id)["ready"])
                        native("issue-input", window_id, issue_fixture["url"])
                        poll("issue content visible", lambda: expected in json.dumps(native("dump", window_id)))

                    open_issue()
                    open_issue()
                    capture(f"issue-{appearance}-tab")
                    menu("Pane", "Show Side by Side")
                    poll("issue companion visible", lambda: any(
                        "Tab below the terminal" in str(node) and label in str(node)
                        for node in native("dump", window_id)))
                    capture(f"issue-{appearance}-companion")
                    menu("Pane", "Move Back to Tabs")
                    poll("issue returned to strip", lambda: expected in json.dumps(native("dump", window_id)))
                    if appearance == "light":
                        menu(profile["display"], "Quit " + profile["display"])
                        poll("app quit with an issue tab", lambda: not owned_running(), seconds=35)
                        launch_app("issue-tab-restore")
                        state = poll("owned window after issue restore", initial_window)
                        window_id = state["windowID"]
                        native("activate", window_id)
                        poll("issue restore window focused", activated_window)
                        poll("issue restored after relaunch", lambda: expected in json.dumps(native("dump", window_id)))
                        capture("issue-light-restored")
                    menu("Pane", "Close Tab")
                    poll("issue closed without a duplicate", lambda: label not in json.dumps(native("dump", window_id)))
                    log("github-issue-tab", "pass", appearance=appearance,
                        state="loaded" if issue_fixture.get("title") else "connection-required")

                native("resize", window_id, 1200)
                menu("Pane", "New Shell Tab")
                running_tab = poll("first tab backend", lambda: next(iter(sessions() - {first}), None))
                identities[running_tab] = poll("first tab shell", lambda: receipt(fixtures / (running_tab + ".json")))
                if identities[running_tab]["workspace"] != identities[first]["workspace"]:
                    raise RuntimeError("Shell tab opened outside the active workspace")
                type_into(running_tab, f"{shlex.quote(sys.executable)} {shlex.quote(str(fixture_helper))} job $$")
                job = poll("foreground job started in tab", lambda: receipt(fixtures / "job.json"))
                if not same_identity(job, running_tab) or not alive(job["jobPID"]):
                    raise RuntimeError("Foreground job is not owned by the tab")

                menu("Pane", "New Shell Tab")
                sibling = poll("second tab backend", lambda: next(iter(sessions() - {first, running_tab}), None))

                def focused_tab(session):
                    state = snapshot()
                    return (len(state["terminals"]) == 2 and state["focusedTerminal"]
                            and terminal_matches(state["focusedDescription"], session))

                poll("second shell tab focused", lambda: focused_tab(sibling))
                for index in range(20):
                    menu("Pane", "Next Tab")
                    expected = running_tab if index % 2 == 0 else sibling
                    poll(f"tab focus after switch {index + 1}", lambda: focused_tab(expected))
                    log("switch-tab", "pass", index=index + 1, session=expected)
                capture("terminal-tabs-after-switches")
                identities[sibling] = poll("second tab shell", lambda: receipt(fixtures / (sibling + ".json")))
                issue_journey("dark")
                if issue_fixture:
                    menu("Pane", "Previous Tab")
                    poll("original tab selected after issue closes", lambda: focused_tab(running_tab))
                    menu("Pane", "Next Tab")
                    poll("sibling tab selected after issue closes", lambda: focused_tab(sibling))
                capture("terminal-tabs-before-side-by-side")
                menu("Pane", "Show Side by Side")

                def companion_focused():
                    state = snapshot()
                    return (len(state["terminals"]) == 3 and state["focusedTerminal"]
                            and terminal_matches(state["focusedDescription"], sibling))

                poll("companion terminal focused", companion_focused)
                def confirm_same_shell(placement):
                    marker = "TL_COMPANION_" + secrets.token_hex(16)
                    receipt_path = fixtures / placement
                    type_into(sibling, f"printf '%s %s\\n' {marker} $$ > {shlex.quote(str(receipt_path))}")
                    poll(f"input reached original shell {placement}", lambda: receipt_path.exists()
                         and receipt_path.read_text().strip() == f"{marker} {identities[sibling]['shellPID']}")

                confirm_same_shell("side-by-side")
                capture("terminal-tabs-side-by-side")
                native("resize", window_id, 776)
                poll("companion focus in narrow window", companion_focused)
                capture("terminal-tabs-side-by-side-narrow")
                native("press", window_id, "Show Agents Sidebar")
                poll("Agents sidebar visible", lambda: any(
                    button["description"] == "Show Workspaces Sidebar" for button in snapshot()["buttons"]))
                capture("terminal-tabs-side-by-side-agents")
                native("press", window_id, "Show Workspaces Sidebar")
                menu("Pane", "Move Back to Tabs")
                poll("returned shell tab focused", lambda: focused_tab(sibling))
                confirm_same_shell("back-in-tabs")
                menu("Pane", "Previous Tab")
                poll("first tab retains its position", lambda: focused_tab(running_tab))
                menu("Pane", "Next Tab")
                poll("second tab retains its position", lambda: focused_tab(sibling))
                capture("terminal-tabs-narrow")
                native("resize", window_id, 1200)

                menu("File", "New Workspace")
                other = poll("other workspace backend", lambda: next(iter(sessions() - {first, running_tab, sibling}), None))
                poll("other workspace visible", lambda: any(terminal_matches(t, other) for t in snapshot()["terminals"]))
                menu("Workspace", "Previous Workspace")
                poll("tab focus after workspace switch", lambda: focused_tab(sibling))
                menu("Pane", "Next Tab")
                poll("running tab focused", lambda: focused_tab(running_tab))
                before = receipt(fixtures / "job.json")["heartbeat"]
                poll("original job still writing", lambda: receipt(fixtures / "job.json")["heartbeat"] > before)
                if sessions() != {first, running_tab, sibling, other} or not alive(job["jobPID"]):
                    raise RuntimeError("Tab switching replaced the running process")
                menu("Pane", "Next Tab")
                poll("running tab hidden before quit", lambda: focused_tab(sibling))
                menu("Pane", "Show Side by Side")
                poll("companion focused before quit", companion_focused)
                menu(profile["display"], "Quit " + profile["display"])
                poll("app quit with managed tabs", lambda: not owned_running(), seconds=35)

                def saved_tab_group(layout):
                    if "documentGroup" in layout:
                        return layout["documentGroup"]["_0"]
                    if "split" in layout:
                        split = layout["split"]["_0"]
                        return saved_tab_group(split["first"]) or saved_tab_group(split["second"])
                    return None

                saved = json.loads((support / "session-state.json").read_text())
                workspace = next(session for group in saved["groups"] for session in group["sessions"]
                                 if session["id"].lower() == identities[sibling]["workspace"].lower())
                tabs = saved_tab_group(workspace["layout"])
                if (not tabs
                        or [tab["terminal"]["terminalSessionID"].lower() for tab in tabs["tabs"]]
                        != [running_tab, sibling]
                        or tabs["companion"]["tabID"] != tabs["tabs"][1]["terminal"]["id"]
                        or tabs["selectedTabID"] != tabs["tabs"][0]["terminal"]["id"]):
                    raise RuntimeError("Saved companion altered tab order or strip selection")
                report["savedTabOrder"] = [running_tab, sibling]
                config_file = config / "config.toml"
                config_file.write_text(config_file.read_text().replace('theme = "dark"', 'theme = "light"'))
                launch_app("terminal-tabs-restore")
                state = poll("restored owned window", initial_window)
                window_id = state["windowID"]
                native("activate", window_id)
                poll("restored window focused", activated_window)
                poll("companion placement restored", companion_focused)
                capture("terminal-tabs-side-by-side-restored")
                menu("Pane", "Move Back to Tabs")
                poll("selected shell tab restored", lambda: focused_tab(sibling))
                menu("Pane", "Previous Tab")
                poll("original tab restored", lambda: focused_tab(running_tab))
                if not alive(job["jobPID"]) or not same_identity(receipt(fixtures / "job.json"), running_tab):
                    raise RuntimeError("Restored tab replaced the foreground process")
                capture("terminal-tabs-restored")
                issue_journey("light")

                markdown = fixture_home / "Companion.md"
                markdown.write_text("# Companion document\n\nA Markdown tab beside the strip.\n")
                run(["open", "-a", bundle, markdown])
                poll("Markdown tab loaded", lambda: "Companion document" in json.dumps(native("dump", window_id)))
                menu("Pane", "Show Side by Side")
                poll("Markdown companion visible", lambda: any(
                    "Tab below the terminal" in str(node) and "Companion.md" in str(node)
                    for node in native("dump", window_id)))
                capture("terminal-tabs-side-by-side-markdown")

                def markdown_focused():
                    state = snapshot()
                    report["markdownFocus"] = state
                    return not state["focusedTerminal"] and (
                        state["focusedDescription"] == "Companion.md, document content"
                        or "Companion document" in state["focusedValue"])

                poll("Markdown companion focused", markdown_focused)
                menu("Pane", "Next Pane")
                poll("terminal focused before reopening Markdown", lambda: snapshot()["focusedTerminal"])
                run(["open", "-a", bundle, markdown])
                poll("reopened Markdown focused in place", markdown_focused)
                menu("Pane", "Move Back to Tabs")
                poll("Markdown returned to strip", markdown_focused)
                if pr_fixture:
                    menu("Pane", "Focus Pane 1")
                    menu("Pane", "Open Pull Request")
                    reader = f"PR #{int(pr_fixture['number'])}"
                    changes = "Unified diff"

                    def scroll_position(scope):
                        return native("pull-request-scroll", window_id, scope).get("position")

                    def set_position(scope):
                        poll(f"{scope} is scrollable", lambda: scroll_position(scope) is not None)
                        native("pull-request-scroll", window_id, scope, "0.3")
                        return poll(f"{scope} reached fixture offset", lambda: (
                            value if (value := scroll_position(scope)) is not None and abs(value - 0.3) < 0.02 else None))

                    reader_before = set_position(reader)
                    native("press", window_id, "Changes")
                    changes_before = set_position(changes)

                    menu("Pane", "Show Side by Side")
                    poll("Changes stays scrolled below anchor", lambda: (scroll_position(changes) or 0) > 0.05)
                    native("press", window_id, reader)
                    poll("PR reader stays scrolled below anchor", lambda: (scroll_position(reader) or 0) > 0.05)
                    native("press", window_id, "Changes")
                    menu("Pane", "Move Back to Tabs")

                    def at_previous_offset(scope, expected):
                        current = scroll_position(scope)
                        return current is not None and abs(current - expected) < 0.003

                    poll("Changes returns to the same offset", lambda: at_previous_offset(changes, changes_before))
                    native("press", window_id, reader)
                    poll("PR reader returns to the same offset", lambda: at_previous_offset(reader, reader_before))
                    capture("pull-request-scroll-after-round-trip")
                    log("pull-request-scroll", "pass")
                else:
                    log("pull-request-scroll", "skipped", reason="No isolated PR fixture supplied")

                exit_anchor = fixtures / "exit-anchor"
                waiting_to_exit = fixtures / "waiting-to-exit"
                menu("Pane", "Focus Pane 1")
                type_into(first, f'touch {shlex.quote(str(waiting_to_exit))}; '
                          f'until [ -e {shlex.quote(str(exit_anchor))} ]; do sleep 0.1; done; exit 0')
                poll("anchor waiting to exit", waiting_to_exit.exists)
                run(["open", "-a", bundle, markdown])
                poll("Markdown selected for annotation", lambda: "Companion document" in json.dumps(native("dump", window_id)))
                menu("Pane", "Show Side by Side")
                poll("Markdown focused below anchor", markdown_focused)
                report["annotationSelection"] = native("open-annotation-composer", window_id)
                poll("annotation composer focused", lambda: snapshot()["focusedDescription"] == "Annotation note")
                native("annotation-draft", window_id)
                draft_text = "Unsent companion annotation"
                poll("annotation text present before exit", lambda: snapshot()["focusedValue"] == draft_text)
                report["annotationDraftBeforeExit"] = snapshot()["focusedValue"]
                capture("annotation-draft-before-anchor-exit")
                exit_anchor.touch()
                poll("anchor shell exited", lambda: not alive(identities[first]["shellPID"]))

                def returned_to_strip():
                    nodes = native("dump", window_id)
                    return (any("Companion.md, Markdown, tab" in str(node) for node in nodes)
                            and not any("Tab below the terminal" in str(node) for node in nodes))

                poll("companion returned automatically", returned_to_strip)
                log("annotation-anchor-exit", "returned")
                def draft_restored():
                    focus = snapshot()
                    return focus["focusedDescription"] == "Annotation note" and focus["focusedValue"] == draft_text

                poll("unsent annotation restored", draft_restored)
                report["annotationDraftAfterExit"] = snapshot()["focusedValue"]
                capture("annotation-draft-after-anchor-exit")
                log("terminal-tabs", "pass", switches=20, session=running_tab, jobPID=job["jobPID"])
            elif args.sidebar:
                report["mode"] = report["activeScenario"] = "sidebar"
                poll("terminal ready", lambda: any(terminal_matches(t, first) for t in snapshot()["terminals"]))
                capture("shell")
                codex = shutil.which("codex") or str(Path.home() / ".local/bin/codex")
                if not os.access(codex, os.X_OK):
                    raise Blocked("Install the Codex CLI to exercise the Agents sidebar")
                # Use the real foreground process with an isolated home and a synthetic prompt event.
                event = json.dumps(dict(v=1, source="codex", phase="promptSubmit", execution="thinking", kind="Codex"))
                type_into(first, 'mkdir -p "$HOME/.codex" && echo ' + shlex.quote(event)
                          + ' >> "$AWESOMUX_AGENT_EVENT_FILE" && CODEX_HOME="$HOME/.codex" ' + shlex.quote(codex))

                def has_button(label):
                    return any(b["description"] == label for b in snapshot()["buttons"])

                poll("agent in footer", lambda: snapshot()["oneAgent"])
                for name, switch, preview in [
                    ("workspaces", "Show Agents Sidebar", "agent"),
                    ("agents", "Show Workspaces Sidebar", "workspace"),
                    ("returned", "Show Agents Sidebar", None),
                ]:
                    poll(name, lambda: has_button(switch))
                    state = snapshot()
                    report[name] = state
                    if not state["focusedTerminal"] or not state["frontmost"]:
                        raise RuntimeError(f"Lost terminal focus in {name}")
                    if state["emptyAgents"] or (name != "agents" and not state["oneAgent"]):
                        raise RuntimeError(f"Lost the active agent in {name}")
                    capture(name)
                    if preview:
                        show, hide = f"Show {preview} preview", f"Hide {preview} preview"
                        native("press", window_id, show)
                        poll("opened preview", lambda: has_button(hide))
                        capture(name + "-preview")
                        native("press", window_id, hide)
                        poll("closed preview", lambda: has_button(show))
                        native("press", window_id, switch)
                log("sidebar", "pass")
            elif args.pathbar:
                report["mode"] = report["activeScenario"] = "pathbar"
                branch_label = "Git branch " + branch
                overflow = "More repository details"

                def bar_matches(show_branch, show_overflow):
                    buttons = snapshot()["buttons"]
                    labels = {label for button in buttons for label in button.values()}
                    return (any(label.startswith("Path Bar, " + first) for label in labels)
                            and (branch_label in labels) == show_branch
                            and (overflow in labels) == show_overflow)

                native("resize", window_id, 1200)
                poll("branch beside path", lambda: bar_matches(True, False))
                # 296 pt sidebar + 480 pt terminal. Narrowing to 720 collapses
                # the sidebar to its rail, leaving more room for the branch.
                native("resize", window_id, 776)
                poll("branch moved into overflow", lambda: bar_matches(False, True))
                capture("narrow-path")
                native("press", window_id, overflow)
                poll("branch reachable in foldout", lambda: bar_matches(True, True))
                capture("narrow-details")
                native("dismiss-details", window_id)
                poll("Escape dismisses details", lambda: bar_matches(False, True))
                native("resize", window_id, 1200)
                poll("inline branch restored", lambda: bar_matches(True, False))
                capture("wide-path")
                log("pathbar", "pass")
            elif args.scrollback:
                report["mode"] = "scrollback"
                report["activeScenario"] = "scrollback"
                poll("terminal ready", lambda: any(terminal_matches(t, first) for t in snapshot()["terminals"]))
                for label, count in [("small", 4), ("large", 1500000)]:
                    done = fixtures / ("output-" + label)
                    type_into(first, f'''LC_ALL=C awk 'BEGIN {{for(i=0;i<{count};i++) printf "%0100d\\n",i}}' && printf 'SCROLLBACK_%s\\n' {label} && touch "$TL_FIXTURES/output-{label}"''')
                    poll("completed output", done.exists, seconds=150)
                    menu("View", "Show Command Palette")
                    poll("palette search focus", lambda: snapshot()["focusedDescription"] == "Command palette search")
                    query = native("palette-query", window_id)["query"]
                    def has_result():
                        palette = native("palette-result", window_id)
                        report["lastPalette"] = palette
                        return palette["query"] == query and any(
                            value.startswith("Action: Show Scrollback")
                            for row in palette["rows"] for value in row.values())
                    poll("scrollback result", has_result)
                    native("open-scrollback", window_id)
                    def sheet_ready():
                        state = native("scrollback-state", window_id, label)
                        report[label] = state
                        return state["ready"]
                    poll("loaded sheet above owner with focus", sheet_ready)
                    capture(label + "-scrollback")
                    native("press", window_id, "Done")
                    poll("dismissed sheet", lambda: snapshot()["focusedTerminal"])
                    log(label, "pass", **report[label])
            elif args.project_transcripts:
                project = Path(run([helper, "canonical-path", title(first)]))
                slug = "".join(c if c.isascii() and c.isalnum() else "-" for c in str(project))
                claude = fixture_home / ".claude/projects" / slug
                codex = fixture_home / ".codex/sessions/2026/10/22"
                claude.mkdir(parents=True); codex.mkdir(parents=True)
                ids = [f"10000000-0000-4000-8000-{n:012d}" for n in range(1,5)]
                suffix = " FindMarker" + "\n\nIntervening text." * 80 + "\n\nfindmarker" if args.document_find else ""
                def write(path, rows):
                    """Write synthetic transcript records with owner-only file permissions."""
                    path.write_text("".join(json.dumps(row)+"\n" for row in rows))
                    path.chmod(0o600)
                write(claude/(ids[0]+".jsonl"), [{"type":"user", "sessionId":ids[0], "cwd":str(project), "message":{"content":"PR775_CLAUDE_SYNTHETIC" + suffix}}])
                for i, cwd, extra in [(1,project,{}),(2,project.parent,{}),(3,project,{"source":{"subagent":{}}})]:
                    write(codex/("rollout-"+ids[i]+".jsonl"), [
                        {"type":"session_meta","payload":{"id":ids[i],"cwd":str(cwd),"source":"cli",**extra}},
                        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"PR775_CODEX_SYNTHETIC" + suffix}]}}])
                poll("terminal ready", lambda: any(terminal_matches(t,first) for t in snapshot()["terminals"]))
                menu("Pane", "Browse Project Transcripts")
                def listed():
                    """Return browser contents once both expected project transcripts appear."""
                    nodes=native("dump",window_id)
                    text=json.dumps(nodes)
                    return nodes if ids[0] in text and ids[1] in text else None
                listing=poll("project transcript rows",listed)
                listing_text=json.dumps(listing)
                if ids[2] in listing_text:
                    raise RuntimeError("Transcript browser included an unrelated project transcript")
                if ids[3] in listing_text:
                    raise RuntimeError("Transcript browser included a child transcript")
                (output/"browser-ax.json").write_text(json.dumps(listing,indent=2))
                capture("browser-scale-"+os.environ.get("PR775_SCALE","1.0"))
                refresh_id = "10000000-0000-4000-8000-000000000005"
                if refresh_id in listing_text:
                    raise RuntimeError("Refresh fixture unexpectedly existed before creation")
                write(claude/(refresh_id+".jsonl"), [{"type":"user", "sessionId":refresh_id, "cwd":str(project), "message":{"content":"PR775_REFRESH_SYNTHETIC" + suffix}}])
                native("press",window_id,"Refresh")
                def refreshed():
                    """Return browser contents once Refresh reveals the newly created transcript."""
                    nodes = listed()
                    return nodes if nodes and refresh_id in json.dumps(nodes) else None
                refreshed_listing = poll("new transcript appears after refresh", refreshed)
                if any(excluded in json.dumps(refreshed_listing) for excluded in ids[2:]):
                    raise RuntimeError("Refresh included an unrelated or child transcript")
                report["refreshVerifiedID"] = refresh_id
                native("press",window_id,"Cancel")
                poll("cancel dismissed browser",lambda: not any((b["title"]=="Refresh" or b["description"]=="Refresh") for b in snapshot()["buttons"]))
                menu("Pane", "Browse Project Transcripts")
                poll("rows after reopen",listed)
                native("press",window_id,"Open")
                def opened():
                    """Return document contents once a synthetic transcript marker appears."""
                    nodes=native("dump",window_id)
                    text=json.dumps(nodes)
                    return nodes if "PR775_" in text and "SYNTHETIC" in text else None
                document=poll("opened synthetic transcript",opened)
                (output/"document-ax.json").write_text(json.dumps(document,indent=2))
                focus=snapshot()
                report["documentFocus"]=focus
                if focus["focusedTerminal"]:
                    raise RuntimeError("Opening a transcript left focus in the terminal")
                if "PR775_" not in focus["focusedValue"]:
                    raise RuntimeError("Opened synthetic transcript did not receive document focus")
                capture("opened-document")
                if args.document_find:
                    report["mode"] = report["activeScenario"] = "document-find"
                    menu("Pane", "Find in Pane")
                    poll("document Find field", lambda: snapshot()["focusedDescription"] == "Find")
                    native("document-query", window_id)
                    def at_match(index):
                        nodes = native("dump", window_id)
                        labels = {value for node in nodes for value in node.values()}
                        scope = "Loaded transcript only" in labels
                        position = f"Match {index} of 2" in labels or f"{index} / 2" in labels
                        return scope and position
                    poll("first of two matches", lambda: at_match(1))
                    capture("first-match")
                    native("press", window_id, "Next match")
                    poll("second match", lambda: at_match(2))
                    capture("second-match")
                    native("press", window_id, "Previous match")
                    poll("back to first match", lambda: at_match(1))
                    native("press", window_id, "Close find")
                    poll("focus restored to transcript", lambda: "PR775_" in snapshot()["focusedValue"])
                    log("document-find", "pass", positions=[1, 2, 1])
                    report["activeScenario"] = "close-document-with-shell-focused"
                    menu("Pane", "New Shell Tab")
                    shell_tab = poll("shell tab backend", lambda: next(iter(sessions() - {first}), None))
                    menu("Pane", "Previous Tab")
                    poll("transcript selected beside hidden shell tab", lambda: "PR775_" in snapshot()["focusedValue"])
                    menu("Pane", "Focus Pane 1")
                    poll("split terminal focused", lambda: terminal_matches(snapshot()["focusedDescription"], first))
                    close_label = next(b["description"] for b in snapshot()["buttons"]
                                       if b["description"].startswith("Close ") and b["description"].endswith(" Transcript"))
                    native("press", window_id, close_label)
                    poll("successor shell tab is shown",
                         lambda: any(terminal_matches(t, shell_tab) for t in snapshot()["terminals"]))
                    challenge(first, "close-document-keeps-split-focus")
                    capture("close-document-keeps-split-focus")
                report["browserVerification"]={"expectedIDs":ids[:2]+[refresh_id],"excludedIDs":ids[2:],"scale":os.environ.get("PR775_SCALE","1.0"),"font":"Georgia","voiceOverSpeech":"not tested"}
                log("PR775", "pass", checks=["project and child filtering", "refresh", "cancel and reopen", "open", "document focus"])
            else:
                menu("Pane", "Split Right")
                poll("two backend sessions", lambda: len(sessions()) == 2)
                current = sessions()
                identities = {}
                for session in current:
                    data = poll("shell identity", lambda s=session: receipt(fixtures / (s + ".json")))
                    if data["session"] != session or data["profile"] != profile["profile"] \
                            or Path(data["namespace"]).resolve() != socket.resolve() or not alive(data["shellPID"]) \
                            or data["home"] != str(fixture_home) or data["fixedHome"] != str(fixture_home) \
                            or data["startupZDOTDIR"] != str(fixtures) or data["zdotdir"] != str(fixtures) \
                            or str(Path(data["cwd"]).resolve()) != title(session):
                        raise RuntimeError("Fixture shell/profile identity mismatch")
                    identities[session] = data
                second = next(iter(current - {first}))
                if identities[first]["workspace"] != identities[second]["workspace"]:
                    raise RuntimeError("Split created another workspace")
                report["identities"] = identities
                poll("two native terminals", lambda: len(snapshot()["terminals"]) == 2)
                capture("two-panes-ready")
                log("TL01", "pass", sessions=sorted(current))
                report["activeScenario"] = "TL02"
                menu("Pane", "Focus Pane 1")
                challenge(first, "TL02-pane1")
                menu("Pane", "Focus Pane 2")
                challenge(second, "TL02-pane2")
                log("TL02", "pass")
                report["activeScenario"] = "TL03"
                type_into(second, f"{shlex.quote(sys.executable)} {shlex.quote(str(fixture_helper))} job $$")
                job = poll("controlled foreground job", lambda: receipt(fixtures / "job.json"))
                if not same_identity(job, second) or not alive(job["jobPID"]):
                    raise RuntimeError("Controlled job identity mismatch")
                report["job"] = job
                menu("Pane", "Focus Pane 1")
                type_into(first, "exit")
                poll("exited pane removed", lambda: first not in sessions() and len(snapshot()["terminals"]) == 1)
                poll("exited root shell gone", lambda: not alive(identities[first]["shellPID"]))
                before = receipt(fixtures / "job.json")["heartbeat"]
                poll("sibling job survived", lambda: receipt(fixtures / "job.json")["heartbeat"] > before)
                if not alive(identities[second]["shellPID"]):
                    raise RuntimeError("Sibling shell died")
                log("TL03", "pass", shellPID=identities[second]["shellPID"], jobPID=job["jobPID"])
                report["activeScenario"] = "TL04"
                menu("Pane", "Close Workspace")
                poll("busy-close modal", lambda: {"Cancel", "Close Workspace"}.issubset(
                    {b[key] for b in snapshot()["modalButtons"] for key in ("title", "description")}))
                capture("busy-close-modal")
                before = receipt(fixtures / "job.json")["heartbeat"]
                native("cancel", window_id)
                poll("modal dismissed", lambda: snapshot()["modalCount"] == 0)
                poll("cancel preserves running job", lambda: receipt(fixtures / "job.json")["heartbeat"] > before)
                if sessions() != {second} or not alive(job["jobPID"]) or not alive(identities[second]["shellPID"]):
                    raise RuntimeError("Cancel changed shell/job/backend identity")
                log("TL04", "pass", jobPID=job["jobPID"])
                # Preserve the busy fixture across both app boundaries before releasing it for TL05.
                def backend_identity():
                    row = backend_rows().get(second)
                    if row is None or int(row["pid"]) != identities[second]["shellPID"]:
                        raise RuntimeError("Backend inventory shell identity mismatch")
                    if int(row["daemon_pid"]) <= 0:
                        raise RuntimeError("Backend inventory lacks daemon identity")
                    return row

                baseline = backend_identity()
                daemon_pid = int(baseline["daemon_pid"])
                processes = {"daemon": daemon_pid, "shell": identities[second]["shellPID"], "job": job["jobPID"]}
                births = {name: observe_process(pid) for name, pid in processes.items()}
                if not all(item["running"] for item in births.values()):
                    raise RuntimeError("Lifecycle baseline process missing")

                def observe_original_processes():
                    observed = {name: observe_process(pid) for name, pid in processes.items()}
                    if any(
                            not item["running"] or item.get("processStart") != births[name]["processStart"]
                            or item.get("executableCanonical") != births[name]["executableCanonical"]
                            for name, item in observed.items()):
                        raise RuntimeError("Lifecycle replaced daemon/shell/job: " + json.dumps(observed))
                    return observed

                def request_output_batch(scenario):
                    if owned_running():
                        raise RuntimeError("Output request requires an absent owned app")
                    absent_before = time.monotonic()
                    request_path = fixtures / ("output-" + scenario + "-request.json")
                    receipt_path = fixtures / ("output-" + scenario + "-receipt.json")
                    if request_path.exists() or receipt_path.exists() or scenario in report.get("outputBatches", {}):
                        raise RuntimeError("Output batch was already requested")
                    nonce = secrets.token_hex(12)
                    digest = hashlib.sha256(("output:" + secret + ":" + nonce + ":" + second
                                             + ":" + str(job["jobPID"]) + ":" + scenario).encode()).hexdigest()
                    prefix = "TL_OUTPUT_" + digest[:20]
                    request_evidence = output / (scenario + "-output-request.json")
                    receipt_evidence = output / (scenario + "-output-receipt.json")
                    batch = {"prefix": prefix, "lines": [f"{prefix}_{i:02d}" for i in range(1, 13)],
                             "nonce": nonce, "appPID": app_pid, "requestEvidence": str(request_evidence),
                             "receiptEvidence": str(receipt_evidence), "receipt": None,
                             "appAbsentBeforeEmissionAt": absent_before}
                    report.setdefault("outputBatches", {})[scenario] = batch
                    payload = json.dumps({"nonce": nonce}) + "\n"
                    request_evidence.write_text(payload)
                    batch["requestedAt"] = time.monotonic()
                    save()
                    try:
                        temporary = request_path.with_name(request_path.name + ".next")
                        temporary.write_text(payload)
                        temporary.replace(request_path)
                        def produced():
                            if owned_running() or not alive(job["jobPID"]):
                                raise RuntimeError("App absence/job liveness changed during output emission")
                            if not receipt_path.exists():
                                return None
                            raw = receipt_path.read_bytes()
                            receipt_evidence.write_bytes(raw)
                            batch["receiptEvidenceSource"] = "poll"
                            data = json.loads(raw)
                            batch["receipt"] = data
                            observed_at = time.monotonic()
                            if not isinstance(data, dict) or not same_identity(data, second) \
                                    or data.get("jobPID") != job["jobPID"] or data.get("scenario") != scenario \
                                    or data.get("nonce") != nonce or data.get("prefix") != prefix \
                                    or data.get("lineCount") != 12 \
                                    or not all(type(data.get(key)) is float for key in ("startedAt", "completedAt")) \
                                    or not batch["requestedAt"] <= data["startedAt"] <= data["completedAt"] <= observed_at:
                                raise RuntimeError("Output receipt identity/sequence/timing mismatch")
                            return data
                        poll("output flushed while app absent " + scenario, produced)
                        batch["processesAfterEmission"] = observe_original_processes()
                        if owned_running():
                            raise RuntimeError("Owned app returned before output emission was bracketed")
                        batch["appAbsentAfterEmissionAt"] = time.monotonic()
                        log(scenario + "-output-produced-while-absent", "pass", **batch)
                        return batch
                    finally:
                        if not receipt_evidence.exists():
                            receipt_present = receipt_path.exists()
                            receipt_evidence.write_bytes(receipt_path.read_bytes() if receipt_present else b"null\n")
                            batch["receiptEvidenceSource"] = "finally" if receipt_present else "absent"
                        save()

                def continuity(scenario, phase):
                    observed = observe_original_processes()
                    current_backend = backend_identity()
                    if current_backend["daemon_pid"] != baseline["daemon_pid"] or sessions() != {second}:
                        raise RuntimeError("Lifecycle backend inventory changed")
                    heartbeat = receipt(fixtures / "job.json")
                    if not same_identity(heartbeat, second) or heartbeat["jobPID"] != job["jobPID"]:
                        raise RuntimeError("Lifecycle job receipt identity changed")
                    before = heartbeat["heartbeat"]
                    poll("lifecycle job heartbeat", lambda: receipt(fixtures / "job.json")["heartbeat"] > before)
                    text = history(second, baseline)
                    markers = [job["marker"]] + [item["response"] for item in report["steps"]
                               if item.get("receipt", {}).get("session") == second and "response" in item]
                    if not all(marker in text.splitlines() for marker in markers):
                        raise RuntimeError("Lifecycle lost terminal marker")
                    batches = list(report.get("outputBatches", {}).values())
                    if batches and not output_batches_match(text, batches):
                        raise RuntimeError("Lifecycle backend output batches missing, duplicated or reordered")
                    (output / (scenario + "-" + phase + "-history.txt")).write_text(text)
                    log(scenario + "-" + phase, "pass", processes=observed, pids=processes, marker=job["marker"])

                def reopened():
                    terminals = snapshot()["terminals"]
                    return len(terminals) == 1 and terminal_matches(terminals[0], second)

                for scenario, crash in (("TL06", False), ("TL07", True)):
                    report["activeScenario"] = scenario
                    continuity(scenario, "before")
                    old_pid = app_pid
                    if crash:
                        if not signal_owned(signal.SIGKILL):
                            raise RuntimeError("App exited before deliberate app-only crash dispatch")
                    else:
                        menu(profile["display"], "Quit " + profile["display"])
                    # Daemon-backed work is safe on quit; do not accept a risk warning.
                    # Ordered bridge cleanup may defer app termination for roughly 30 seconds.
                    poll("app exited without backend cleanup", lambda: not owned_running(), seconds=35)
                    continuity(scenario, "app-absent")
                    batch = request_output_batch(scenario)
                    # No backend read after emission until the relaunched AX surface has caught up.
                    batch["relaunchAttemptedAt"] = time.monotonic()
                    launch_app(scenario)
                    batch["relaunchedAppPID"] = app_pid
                    state = poll("relaunched owned content window", initial_window)
                    window_id = state["windowID"]
                    report["windowID"] = window_id
                    native("activate", window_id)
                    poll("relaunched owned app focused", activated_window)
                    poll("same terminal restored", reopened)
                    # No keyboard input after relaunch until retained native AX text is observed.
                    last_text = {"snapshot": None}
                    def retained_text():
                        state = snapshot()
                        last_text["snapshot"] = state
                        return state if state["frontmost"] and state["ownedWindowFocused"] and state["focusedTerminal"] \
                            and len(state["terminals"]) == 1 and terminal_matches(state["focusedDescription"], second) \
                            and job["marker"] in state["focusedValue"].splitlines() \
                            and output_batches_match(state["focusedValue"], list(report["outputBatches"].values())) else None
                    try:
                        poll("retained native AX output batches before input", retained_text)
                    except BaseException:
                        # Diagnose only after the AX assertion failed; never retry it after this read.
                        try:
                            (output / (scenario + "-after-failed-AX-history.txt")).write_text(history(second, baseline))
                        except Exception as diagnostic_error:
                            report[scenario + "-outputDiagnosticError"] = str(diagnostic_error)
                        raise
                    finally:
                        (output / (scenario + "-retained-text.json")).write_text(
                            json.dumps(last_text["snapshot"], indent=2) + "\n")
                    continuity(scenario, "relaunched")
                    capture(scenario + "-retained-terminal")
                    log(scenario + "-output-catchup-before-input", "pass",
                        batches=list(report["outputBatches"]), renderedPixels="not-assessed-by-driver")
                    log(scenario, "pass", previousAppPID=old_pid, appPID=app_pid)
                report["activeScenario"] = "TL05"
                (fixtures / "release").touch()
                poll("job completed normally", lambda: receipt(fixtures / "job-finished.json") and not alive(job["jobPID"]))
                response = challenge(second, "TL05-before-close")
                markers = [response, job["marker"]]

                def persistent_identity(phase):
                    observed = {name: observe_process(processes[name]) for name in ("daemon", "shell")}
                    if backend_identity()["daemon_pid"] != baseline["daemon_pid"] or sessions() != {second} or any(
                            not item["running"] or item.get("processStart") != births[name]["processStart"]
                            or item.get("executableCanonical") != births[name]["executableCanonical"]
                            for name, item in observed.items()):
                        raise RuntimeError("Soft close/reopen replaced daemon/shell: " + json.dumps(observed))
                    log("TL05-" + phase + "-identity", "pass", processes=observed,
                        pids={name: processes[name] for name in observed})

                def retain_reopen_evidence(phase):
                    label = "TL05-" + phase
                    evidence = {"expectedMarkers": markers, "pollCount": 0, "snapshot": None, "history": None}
                    text_path = output / (label + "-retained-text.json")
                    result = {"textEvidence": str(text_path), "renderedPixels": "not-assessed-by-driver"}
                    report["reopenRetention"][phase] = result
                    def retained():
                        state = snapshot()
                        text = history(second, baseline)
                        evidence.update(snapshot=state, history=text, pollCount=evidence["pollCount"] + 1)
                        return state["frontmost"] and state["ownedWindowFocused"] and state["focusedTerminal"] \
                            and len(state["terminals"]) == 1 and terminal_matches(state["focusedDescription"], second) \
                            and all(marker in state["focusedValue"].splitlines() and marker in text.splitlines()
                                    for marker in markers)
                    try:
                        poll("retained terminal markers " + label, retained)
                    finally:
                        text_path.write_text(json.dumps(evidence, indent=2) + "\n")
                    result["screenshot"] = capture(label + "-terminal")
                    persistent_identity(phase)
                    return result

                report["reopenRetention"] = {"expectedMarkers": markers}
                retain_reopen_evidence("before-close")
                menu("Workspace", "Close Workspace")
                poll("workspace soft closed", lambda: len(snapshot()["terminals"]) == 0)
                persistent_identity("soft-closed")
                menu("Workspace", "Reopen Closed Workspace")
                poll("reopened same terminal", reopened)
                # Retain text and PNG before any pane-focus command or new terminal input.
                retained = retain_reopen_evidence("reopened-before-input")
                log("TL05-retained-before-input", "pass", **retained)
                menu("Pane", "Focus Pane 1")
                challenge(second, "TL05-reopened")
                persistent_identity("after-input")
                capture("reopened-usable-terminal")
                log("TL05", "pass", session=second, shellPID=identities[second]["shellPID"], daemonPID=daemon_pid)
                audit_challenges()
            report["status"] = "pass"
            code = 0
    except Blocked as error:
        report["status"] = "blocked"
        report["reason"] = str(error)
        log(report.get("activeScenario", "prerequisites"), "blocked", reason=str(error))
        code = 2
        retain_failure()
    except BaseException as error:
        report["status"] = "fail"
        report["reason"] = str(error)
        log(report.get("activeScenario", "setup"), "fail", reason=str(error))
        code = 1
        retain_failure()
    finally:
        # Cancellation must not interrupt scoped cleanup a second time.
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if "job" in report:
            try:
                (fixtures / "release").touch()
                poll("controlled fixture job released", lambda: not alive(report["job"]["jobPID"]))
                report["fixtureJobRelease"] = "pass"
            except BaseException as error:
                report["fixtureJobRelease"] = "fail: " + str(error)
                report["status"] = "fail"
                code = 1
        if owned_paths:
            report["cleanup"] = {"status": "pending", "paths": [str(p) for p in owned_paths]}
            save()
            try:
                if launch_attempted and app_pid is None:
                    # A cancelled/lost helper response may follow a successful launch.
                    # Recover only the run-exclusive executable; never a process name.
                    def recover_launch():
                        rows = run(["/bin/ps", "-axo", "pid=,stat=,lstart=,comm="],
                                   env=dict(os.environ, TZ="UTC", LC_ALL="C")).splitlines()
                        matches = []
                        for row in rows:
                            parts = row.strip().split(None, 7)
                            if len(parts) == 8 and str(Path(parts[7]).resolve()) == str(binary.resolve()):
                                matches.append({"pid": int(parts[0]), "observation": {
                                    "running": not parts[1].startswith("Z"), "state": parts[1], "raw": row,
                                    "processStart": " ".join(parts[2:7]), "executableRaw": parts[7],
                                    "executableCanonical": str(Path(parts[7]).resolve())}})
                        if len(matches) > 1:
                            raise RuntimeError("Multiple processes for exclusive copied bundle")
                        if not matches:
                            return None
                        report["launch"]["cleanupRecoveryCandidateObservation"] = matches[0]["observation"]
                        save()
                        return matches[0]
                    recorded_launch = receipt(launch_receipt)
                    if recorded_launch and recorded_launch.get("status") == "launched":
                        app_pid = recorded_launch["pid"]
                        launched = True
                        report["appPID"] = app_pid
                        report["appProcessStart"] = recorded_launch["processStart"]
                    elif not recorded_launch or recorded_launch.get("status") != "error":
                        candidate = poll("recover exact LaunchServices PID", recover_launch, seconds=12)
                        app_pid = candidate["pid"]
                        launched = True
                        report["appPID"] = app_pid
                        recovered = observe_process(app_pid)
                        report["launch"]["cleanupRecoveredObservation"] = recovered
                        report["launch"]["cleanupRecoveredPID"] = True
                        save()
                        if not recovered["running"]:
                            app_pid = None
                        elif not candidate["observation"]["running"]:
                            raise RuntimeError("Recovery PID became live after disappearance: " + json.dumps(recovered))
                        else:
                            report["appProcessStart"] = candidate["observation"]["processStart"]
                            exiting_removed = "E" in recovered["state"] and recovered["executableRaw"] == "(" + binary.name + ")"
                            if recovered["processStart"] != report["appProcessStart"] or (
                                    recovered["executableCanonical"] != str(binary.resolve()) and not exiting_removed):
                                raise RuntimeError("Recovered launch identity changed: " + json.dumps(recovered))
                if report["status"] != "pass":
                    retain_startup_diagnostics()
                if owned_running():
                    signal_owned(signal.SIGTERM)
                    try:
                        poll("owned app exited after TERM", lambda: not owned_running(), seconds=5)
                    except RuntimeError as error:
                        if not str(error).startswith("Deadline:"):
                            raise
                        signal_owned(signal.SIGKILL)
                        poll("owned app exited after KILL", lambda: not owned_running(), seconds=5)
                if launched:
                    run([ROOT / "script/amx-reap.sh", "--profile", profile["profile"], "all"],
                        env=dict(env, AWESOMUX_AMX=str(bundle / "Contents/MacOS/amx")), timeout=30)
                    poll("namespace empty after cleanup", lambda: not sessions())
                    for data in report.get("identities", {}).values():
                        poll("fixture root shell exited", lambda p=data["shellPID"]: not alive(p))
                    if "job" in report:
                        poll("fixture job exited", lambda: not alive(report["job"]["jobPID"]))
                    try:
                        audit_challenges(read_history=False)
                        report["finalChallengeAudit"] = "pass: no sibling receipts through backend termination"
                    except RuntimeError as audit_error:
                        report["status"] = "fail"
                        report["reason"] = str(audit_error)
                        report["finalChallengeAudit"] = "fail"
                        code = 1
                        log("TL02-final-audit", "fail", reason=str(audit_error))
                defaults = subprocess.run(["defaults", "read", profile["bundle"]], capture_output=True, env=env, timeout=15)
                if defaults.returncode == 0:
                    run(["defaults", "delete", profile["bundle"]], env=env)
                for path in owned_paths:
                    if path.exists() or path.is_symlink():
                        run(["trash", path])
                if fixture_root is None and bundle.exists():
                    run(["trash", bundle])
                report["cleanup"]["status"] = "pass"
            except BaseException as error:
                report["cleanup"].update(status="fail", reason=str(error))
                report["status"] = "fail"
                code = 1
        if fixtures is not None:
            fixture_cleanup = {"status": "pending", "path": str(fixtures)}
            report["cleanup"]["fixtures"] = fixture_cleanup
            try:
                if (launch_attempted or launched) and report["cleanup"]["status"] != "pass":
                    raise RuntimeError("Fixture cleanup retained paths: process cleanup incomplete")
                if fixture_root is not None:
                    _, descriptor = open_fixture_root(fixture_override, socket_base)
                    try:
                        current = os.stat(fixtures.name, dir_fd=descriptor, follow_symlinks=False)
                        if (current.st_dev, current.st_ino) != (fixture_identity.st_dev, fixture_identity.st_ino):
                            raise RuntimeError("Owned fixture directory identity changed")
                        run(["trash", fixtures])
                    finally:
                        os.close(descriptor)
                else:
                    secret_path = fixtures / "secret"
                    if secret_path.exists() or secret_path.is_symlink():
                        run(["trash", secret_path])
                fixture_cleanup["status"] = "pass"
            except BaseException as error:
                fixture_cleanup.update(status="fail", reason=str(error))
                report["cleanup"]["status"] = "fail"
                report["status"] = "fail"
                code = 1
        save()
    print(str(output / "report.json"))
    return code

if __name__ == "__main__":
    sys.exit(main())
