#!/usr/bin/env python3
import os
import shlex
import socket
import subprocess
import sys
import time

PROJECT = "portfolio-manager-485109"
ZONE = "us-central1-a"
INSTANCE = "titan-compiler-vm"


def allocate_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def wait_for_port(port: int, timeout: float = 240.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with socket.socket() as sock:
            sock.settimeout(1.0)
            if sock.connect_ex(("127.0.0.1", port)) == 0:
                return True
        time.sleep(0.25)
    return False


def main() -> int:
    port = allocate_port()
    tunnel = subprocess.Popen(
        [
            "gcloud",
            "compute",
            "start-iap-tunnel",
            INSTANCE,
            "22",
            "--project",
            PROJECT,
            "--zone",
            ZONE,
            "--local-host-port",
            f"127.0.0.1:{port}",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        if not wait_for_port(port):
            tunnel.terminate()
            tunnel.wait(timeout=10)
            print("IAP_NOT_READY")
            return 2

        fixture = 'space $HOME $(printf INJECTED) `printf BACKTICK` "double" \'single\''
        remote_script = 'set -eu; printf "arg1=<%s>\\narg2=<%s>\\n" "$1" "$2"\n'
        remote_command = "bash -s -- " + " ".join(
            shlex.quote(value) for value in ("a b", fixture)
        )
        command = [
            "ssh",
            "-i",
            os.path.expanduser("~/.ssh/google_compute_engine"),
            "-o",
            "IdentitiesOnly=yes",
            "-o",
            "BatchMode=yes",
            "-o",
            "StrictHostKeyChecking=accept-new",
            "-o",
            f"HostKeyAlias={PROJECT}-{ZONE}-{INSTANCE}",
            "-p",
            str(port),
            "clydemoreno_gmail_com@127.0.0.1",
            remote_command,
        ]
        result = subprocess.run(
            command,
            input=remote_script,
            capture_output=True,
            text=True,
            timeout=60,
        )
        output = result.stdout
        if output:
            print(output, end="")
        if result.stderr:
            print(result.stderr, file=sys.stderr, end="")
        if result.returncode != 0:
            return result.returncode

        if "<a b>" not in output or "<" + fixture + ">" not in output:
            print("QUOTE_FIXTURE_MISMATCH")
            return 3
        return 0
    finally:
        tunnel.terminate()
        tunnel.wait(timeout=10)


if __name__ == "__main__":
    raise SystemExit(main())
