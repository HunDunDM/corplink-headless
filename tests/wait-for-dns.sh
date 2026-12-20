#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

# Exercise Bash's actual TCP redirection on an isolated loopback port.
python3 - <<'PY'
import socket
import subprocess
from pathlib import Path

# macOS can silently drop SYNs to a bound but not yet listening socket.
with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    address = probe.getsockname()
with socket.socket() as sock:
    script = Path("scripts/wait-for-dns.sh").read_text()
    script = script.replace("/dev/tcp/127.0.0.1/1053", f"/dev/tcp/127.0.0.1/{address[1]}")
    script = script.replace("/opt/Corplink/corplink-service", "/bin/echo started")

    # Skip the real sleeps on timeout. Failed probes must not launch Feilian.
    result = subprocess.run(["bash", "-c", "sleep() { echo retry; }\n" + script],
                            capture_output=True, text=True, timeout=10)
    assert result.returncode == 1 and result.stdout.splitlines() == ["retry"] * 300, result
    assert "within 30 seconds" in result.stderr

    # Have the first sleep notify the test before enabling the listener.
    with subprocess.Popen(["bash", "-c", "sleep() { echo retry; command sleep 0.1; }\n" + script],
                          stdout=subprocess.PIPE, text=True) as process:
        assert process.stdout.readline() == "retry\n"
        sock.bind(address)
        sock.listen()
        output, _ = process.communicate(timeout=5)
        assert process.returncode == 0 and output.splitlines()[-1] == "started"
    result = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=5)
    assert result.returncode == 0 and result.stdout == "started\n"
print("DNS listener timeout, delayed readiness and immediate readiness: OK")
PY
