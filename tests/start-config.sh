#!/bin/sh
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$repo_root" <<'PY'
import os
import pty
import select
import shutil
import subprocess
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory

repo = Path(sys.argv[1])


def run_interactive(root, env, args, answers, *, succeeds=True):
    master, slave = pty.openpty()
    try:
        with subprocess.Popen(
            ["make", *args], cwd=root, env=env, stdin=slave, stdout=slave, stderr=slave,
        ) as process:
            # Keep the slave open until all output is read. macOS can discard
            # unread bytes on last close, and a full PTY can block Make.
            deadline = time.monotonic() + 15
            os.write(master, answers)
            output = bytearray()
            while True:
                status = process.poll()
                if select.select([master], [], [], 0.05 if status is None else 0)[0]:
                    output.extend(os.read(master, 4096))
                elif status is not None:
                    break
                if time.monotonic() >= deadline:
                    process.kill()
                    raise subprocess.TimeoutExpired(process.args, 15)
        output = output.decode()
        assert (status == 0) == succeeds, output
        return output
    finally:
        os.close(slave)
        os.close(master)


with TemporaryDirectory() as directory:
    root = Path(directory)
    (root / "scripts").mkdir()
    for path in ("Makefile", "config.env.example", "scripts/check-config.sh", "scripts/runtime-command.sh",
                 "scripts/managed-resources.sh", "scripts/apple-label.sh"):
        shutil.copyfile(repo / path, root / path)

    docker = root / "docker"
    docker.write_text(
        '#!/bin/sh\ncase "$1" in\n'
        'info) exit 0;;\n'
        'image) [ "${MISSING_IMAGE:-0}" = 0 ];;\n'
        'exec) exit "${EXEC_STATUS:-0}";;\n'
        'container) [ "$2" = ls ];;\n'
        'run) printf "%s\\n" "$@" > docker-run\nprintf "%s\\n" "$company_code" > started-company;;\n'
        'build) printf "%s\\n" "$@" > docker-build;;\n'
        '*) exit 1;;\nesac\n'
    )
    docker.chmod(0o755)
    uname = root / "uname"
    uname.write_text('#!/bin/sh\nprintf "%s\\n" "${TEST_PLATFORM:-Darwin}"\n')
    uname.chmod(0o755)
    (root / "scripts/install-runtime.sh").write_text(
        '#!/bin/sh\nprintf "%s\\n" "$1" "$company_code" "$proxy_port" "$build_goproxy" > installed\n'
    )
    (root / "scripts/clean.sh").write_text("#!/bin/sh\ntouch cleaned\n")

    env = os.environ.copy()
    for variable in ("MAKEFLAGS", "MFLAGS", "MAKELEVEL", "MAKEOVERRIDES", "CORPLINK_CONFIGURED",
                     "COMPANY_CODE", "MFA_METHOD", "RUNTIME", "GOPROXY", "PROXY_PORT",
                     "IMAGE", "CONTAINER_NAME", "DEVICE_HOSTNAME", "PROXY_BIND"):
        env.pop(variable, None)
    env["PATH"] = f"{root}{os.pathsep}{env['PATH']}"
    config = root / "config.env"

    result = subprocess.run(["make", "install"], cwd=root, env=env, capture_output=True, timeout=15)
    assert result.returncode != 0 and b"Run make config" in result.stderr, result.stderr
    assert not config.exists() and not (root / "installed").exists()

    subprocess.run(
        ["make", "build", "RUNTIME=docker", "GOPROXY=direct"], cwd=root, env=env,
        stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=15,
    )
    assert "GOPROXY=direct" in (root / "docker-build").read_text().splitlines()
    assert not config.exists()
    (root / "docker-build").unlink()

    # The non-interactive build without config.env must check overrides too.
    for proxy in ("invalid", "https://proxy.example.org,,direct",
                  "https://user:secret@proxy.example.org,direct",
                  "direct|https://user@proxy.example.org",
                  "https://first.example.org,http://:secret@second.example.org"):
        for overrides, args in ((dict(env, GOPROXY=proxy), []), (env, [f"GOPROXY={proxy}"])):
            result = subprocess.run(
                ["make", "build", "RUNTIME=docker", *args], cwd=root, env=overrides,
                stdin=subprocess.DEVNULL, capture_output=True, timeout=15,
            )
            assert result.returncode != 0 and b"Invalid GOPROXY" in result.stderr, result.stderr
            assert b"secret" not in result.stdout + result.stderr
            assert not (root / "docker-build").exists()

    output = run_interactive(root, env, ["install"], b"example\nfixture-company\n65536\n\nbogus\ndocker\n2\nbad\nmobile\n")
    assert "VPN verification method" in output and "Choose otp, mobile, email or push" in output
    assert "auto (Apple container)" in output
    assert "from 1 to 65535" in output and "Choose a runtime" in output
    assert (root / "installed").read_text().splitlines() == [
        "docker", "fixture-company", "8888", "https://goproxy.cn,direct",
    ]
    saved = config.read_text()
    assert "MFA_METHOD=mobile" in saved.splitlines()
    assert {
        "# IMAGE=corplink-headless:local", "# CONTAINER_NAME=corplink-headless",
        "# DEVICE_HOSTNAME=ubuntu", "# PROXY_BIND=127.0.0.1",
    } <= set(saved.splitlines())
    subprocess.run(["make", "config"], cwd=root, env=env, check=True, timeout=15)
    assert config.read_text() == saved
    # Check for a terminal before building or creating a new container.
    result = subprocess.run(
        ["make", "start"], cwd=root, env=dict(env, MISSING_IMAGE="1"), stdin=subprocess.DEVNULL,
        capture_output=True, timeout=15,
    )
    assert result.returncode != 0 and b"interactive terminal" in result.stderr, result.stderr
    assert not (root / "docker-build").exists() and not (root / "docker-run").exists()
    output = run_interactive(root, dict(env, MISSING_IMAGE="1"), ["start"], b"\n")
    assert (root / "docker-build").exists() and output.count("-wait-for-vpn") == 1
    assert (root / "started-company").read_text() == "fixture-company\n"
    assert "MFA_METHOD=mobile" in (root / "docker-run").read_text().splitlines()
    docker_run_args = (root / "docker-run").read_text().splitlines()
    assert docker_run_args[docker_run_args.index("--dns") + 1] == "223.5.5.5"

    # Older files use OTP without prompting on start. Explicit setup can save a choice.
    legacy = saved.replace("MFA_METHOD=mobile\n", "")
    config.write_text(legacy)
    run_interactive(root, env, ["start"], b"")
    assert "MFA_METHOD=otp" in (root / "docker-run").read_text().splitlines()
    assert config.read_text() == legacy
    output = run_interactive(root, env, ["config"], b"email\n")
    assert "VPN verification method" in output and "MFA_METHOD=email" in config.read_text().splitlines()

    # A malformed method must not silently fall back to the legacy OTP default.
    invalid_mfa = saved.replace("MFA_METHOD=mobile", "MFA_METHOD=unknown")
    config.write_text(invalid_mfa)
    result = subprocess.run(["make", "install"], cwd=root, env=env, stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=15)
    assert result.returncode != 0 and b"Invalid MFA_METHOD in config.env" in result.stderr
    assert config.read_text() == invalid_mfa
    run_interactive(root, env, ["start"], b"push\n")
    assert "MFA_METHOD=push" in config.read_text().splitlines()
    assert "MFA_METHOD=push" in (root / "docker-run").read_text().splitlines()

    config.write_text(
        "COMPANY_CODE=fixture-company\nRUNTIME=broken\nPROXY_PORT=0\n"
        "GOPROXY=direct\n# keep this comment\nDEVICE_HOSTNAME=stock\nCONTAINER_NAME=local-proxy\n"
        "this is not a Make assignment\n"
    )
    invalid = config.read_text()
    subprocess.run(["make", "clean"], cwd=root, env=env, check=True, timeout=15)
    assert (root / "cleaned").exists() and config.read_text() == invalid
    run_interactive(root, env, ["config"], b"9000\n\x04", succeeds=False)
    assert config.read_text() == invalid

    run_interactive(root, env, ["install"], b"9000\n\n\n")
    assert (root / "installed").read_text().splitlines() == [
        "container", "fixture-company", "9000", "direct",
    ]
    repaired = config.read_text().splitlines()
    assert "RUNTIME=auto" in repaired and "MFA_METHOD=otp" in repaired
    assert {"# keep this comment", "DEVICE_HOSTNAME=stock", "CONTAINER_NAME=local-proxy"} <= set(repaired)

    config.unlink()
    output = run_interactive(
        root, dict(env, TEST_PLATFORM="Linux"), ["install"], b"fixture-company\n\ncontainer\n\n\n\n",
    )
    assert "Runtime: auto (Docker), docker [auto]" in output
    assert "Choose a runtime" in output
    assert (root / "installed").read_text().splitlines() == [
        "docker", "fixture-company", "8888", "https://proxy.golang.org,direct",
    ]
    assert "RUNTIME=auto" in config.read_text().splitlines()

    config.unlink()
    output = run_interactive(
        root, env, ["start", "RUNTIME=docker"], b"override-company\n\n\n\n\n",
    )
    assert "run: docker exec" in output
    assert "RUNTIME=auto" in config.read_text().splitlines()
    assert (root / "started-company").read_text() == "override-company\n"
    assert "MFA_METHOD=otp" in config.read_text().splitlines()
    assert "MFA_METHOD=otp" in (root / "docker-run").read_text().splitlines()

    saved = config.read_text()
    # Reject bad overrides before restart has a chance to stop the proxy.
    (root / "scripts/managed-resources.sh").write_text('#!/bin/sh\ntouch runtime-called\n')
    for setting in ("PROXY_PORT=0", "PROXY_PORT=65536", "PROXY_PORT=1a", "MFA_METHOD=bogus", "GOPROXY=broken",
                    "GOPROXY=https://first.example.org|https://user:secret@second.example.org"):
        key, value = setting.split("=", 1)
        for overrides, args in ((dict(env, **{key: value}), []), (env, [setting])):
            output = run_interactive(root, overrides, ["restart", "RUNTIME=docker", *args], b"", succeeds=False)
            assert f"Invalid {key}" in output and "secret" not in output
            assert not (root / "runtime-called").exists()
    assert config.read_text() == saved

    config.write_text(saved.replace("https://proxy.golang.org,direct", "https://user:secret@proxy.example.org"))
    output = run_interactive(root, env, ["config"], b"2\n")
    assert "Invalid GOPROXY" in output and "secret" not in output + config.read_text()
    assert "GOPROXY=https://goproxy.cn,direct" in config.read_text()
    config.write_text(saved)
    shutil.copyfile(repo / "scripts/managed-resources.sh", root / "scripts/managed-resources.sh")
    for key in ("COMPANY_CODE", "MFA_METHOD", "RUNTIME", "PROXY_PORT", "GOPROXY", "IMAGE",
                "DEVICE_HOSTNAME", "CONTAINER_NAME", "PROXY_BIND"):
        config.write_text(saved + f"\n{key}=   # intentionally empty\n")
        run_interactive(root, env, ["install"], b"", succeeds=False)
        config.write_text(saved)
        run_interactive(root, env, ["install", f"{key}="], b"", succeeds=False)

    for setting in ("SHELL=/bin/false", "managed_label=other", "IMAGE=bad name",
                    'CONTAINER_NAME=a"b', "DEVICE_HOSTNAME=bad/host", "PROXY_BIND=999.1.1.1",
                    "PROXY_BIND=[1::2::3]", "PROXY_BIND=::1", "IMAGE=one\nIMAGE=two"):
        config.write_text(saved + "\n" + setting + "\n")
        run_interactive(root, env, ["install"], b"", succeeds=False)
    config.write_text(saved + "\nPROXY_BIND=[::1]\nCONTAINER_NAME=custom-name\n")
    output = run_interactive(root, env, ["start", "RUNTIME=docker"], b"")
    assert "docker exec -it custom-name" in output

    # Exercise the actual command logger and the arguments that reach Docker.
    config.write_text(
        "COMPANY_CODE=corp;fixture\nRUNTIME=docker\nPROXY_BIND=[::1]\nPROXY_PORT=9080\n"
        "GOPROXY=https://proxy.example.org/@team|file:///cache,direct\nIMAGE=custom:v2\n"
    )
    label = "io.github.overvenus.corplink-headless.managed=true"
    output = run_interactive(root, env, ["build"], b"")
    args = (root / "docker-build").read_text().splitlines()
    build_args = ["--build-arg", "GOPROXY=https://proxy.example.org/@team|file:///cache,direct",
                  "--label", label, "-t", "custom:v2", "."]
    assert args == ["build", *build_args]
    assert "GOPROXY=<redacted>" in output and "proxy.example.org" not in output

    # An older image may reject -wait-for-vpn. Propagate that failure without
    # implicitly rebuilding the image or deleting the container.
    (root / "docker-build").unlink()
    output = run_interactive(root, dict(env, EXEC_STATUS="2"), ["start"], b"", succeeds=False)
    args = (root / "docker-run").read_text().splitlines()
    assert args[args.index("-p") + 1] == "[::1]:9080:8888"
    assert args[args.index("--label") + 1] == label
    assert args[-3:] == ["-e", "COMPANY_CODE=corp;fixture", "custom:v2"]
    assert "COMPANY_CODE=<redacted>" in output and "corp;fixture" not in output
    assert "-wait-for-vpn" in output and "docker rm" not in output
    assert "make destroy, then make start" in output
    assert not (root / "docker-build").exists()

    # Simulate Apple creation without launchd or a real container engine.
    apple = root / "container"
    apple.write_text(
        '#!/bin/sh\ncase "$*" in\n'
        '"system status"|"list --all --quiet") ;;\n'
        '"image inspect custom:v2") exit 1;;\n'
        '"list --quiet") echo buildkit;;\n'
        '"build --arch arm64 "*) printf "%s\\n" "$@" > apple-build; echo build >> apple-actions;;\n'
        '"builder stop"|"create "*|"exec -it ubuntu.corplink-headless "*) '
        'echo "$1" >> apple-actions;;\n'
        '*) exit 90;;\nesac\n'
    )
    apple.chmod(0o755)
    (root / "scripts/apple-launch-agent.sh").write_text(
        '#!/bin/sh\necho "$1" >> apple-actions\n'
    )
    output = run_interactive(root, env, ["start", "RUNTIME=container", "MFA_METHOD=push"], b"")
    assert (root / "apple-build").read_text().splitlines() == ["build", "--arch", "arm64", *build_args]
    assert "-e MFA_METHOD=push" in output
    assert (root / "apple-actions").read_text().splitlines() == [
        "build", "builder", "create", "proxy-enable", "exec",
    ]
    assert output.count("-wait-for-vpn") == 1 and "corp;fixture" not in output

    (root / "scripts/apple-launch-agent.sh").write_text("#!/bin/sh\nexit 1\n")
    output = run_interactive(root, env, ["start", "RUNTIME=container"], b"", succeeds=False)
    assert "make destroy and make start" in output and "-wait-for-vpn" not in output

    # Read only the headless client's stderr, without a terminal or follow mode.
    for runtime, name in (("docker", "proxy"), ("container", "device.proxy")):
        (root / runtime).write_text('#!/bin/sh\nprintf "%s\\n" "$@" > log-args\n')
        args = ["show-vpn-err", f"RUNTIME={runtime}", "CONTAINER_NAME=proxy", "DEVICE_HOSTNAME=device"]
        subprocess.run(["make", *args], cwd=root, env=env, stdin=subprocess.DEVNULL,
                       capture_output=True, check=True, timeout=15)
        assert (root / "log-args").read_text().splitlines() == [
            "exec", name, "tail", "-n", "100", "/var/log/corplink-headless/stderr.log",
        ]
PY
