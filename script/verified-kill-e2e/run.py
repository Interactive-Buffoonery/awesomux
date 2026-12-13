#!/usr/bin/env python3
"""End Session must not end a daemon that replaced the approved one.

Drives the bundled amx the way the app does: read `amx list`, approve a row,
then kill with that row's identity. The daemon is swapped between the check
and the kill. Runs headless in a fresh ZMX_DIR this script owns.
"""
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import uuid

IDENTITY_CHANGED = 3
ROOT = Path(__file__).resolve().parents[2]


def amx(binary, env, *args, check=False):
    return subprocess.run([binary, *args], env=env, capture_output=True, text=True, timeout=5, check=check)


def listed(binary, env, name):
    for line in amx(binary, env, "list", check=True).stdout.splitlines():
        fields = dict(token.strip().split("=", 1) for token in line.split("\t") if "=" in token)
        if fields.get("name") == name:
            return fields
    raise AssertionError(f"{name} missing from amx list")


def expectation(row, no_clients):
    # Mirrors AmxBackend.KillExpectation.arguments.
    args = ["--expect-pid", row["pid"], "--expect-created", row["created"]]
    if int(row.get("daemon_pid", "0")) > 1:
        args += ["--expect-daemon-pid", row["daemon_pid"]]
    return args + (["--expect-no-clients"] if no_clients else [])


def alive(pid):
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return False
    return True


def wait_gone(pid):
    deadline = time.monotonic() + 5
    while alive(pid):
        assert time.monotonic() < deadline, f"pid {pid} still running"
        time.sleep(0.05)


def main(binary):
    with tempfile.TemporaryDirectory(prefix="amx-verified-kill-", dir="/tmp") as tmp:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZMX_", "AMX_STATUS_", "AWESOMUX_"))}
        env.update(ZMX_DIR=tmp, ZMX_DIR_MODE="700", SHELL="/bin/sh")
        name = str(uuid.uuid4()).upper()
        start = ["create", name, "/bin/sh", "-c", "exec sleep 300"]
        try:
            amx(binary, env, *start, check=True)
            approved = listed(binary, env, name)

            amx(binary, env, "kill", name, check=True)
            wait_gone(approved["daemon_pid"])
            amx(binary, env, *start, check=True)
            replacement = listed(binary, env, name)
            assert replacement["daemon_pid"] != approved["daemon_pid"]

            for no_clients in (False, True):
                refused = amx(binary, env, "kill", name, "--force", *expectation(approved, no_clients))
                assert refused.returncode == IDENTITY_CHANGED, refused
                assert alive(replacement["daemon_pid"]), "replacement daemon was ended"
                assert (Path(tmp) / name).is_socket(), "replacement socket was removed"

            with socket.socket(socket.AF_UNIX) as attached:
                attached.connect(str(Path(tmp) / name))
                busy = amx(binary, env, "kill", name, "--force", *expectation(replacement, True))
                assert busy.returncode == IDENTITY_CHANGED, busy
                assert alive(replacement["daemon_pid"]), "attached daemon was ended by launch cleanup"

            done = amx(binary, env, "kill", name, "--force", *expectation(replacement, True))
            assert done.returncode == 0, done
            wait_gone(replacement["daemon_pid"])
            wait_gone(replacement["pid"])
        finally:
            amx(binary, env, "kill", name, "--force")
    print("RESULT PASS")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else str(ROOT / ".build/amx/amx"))
