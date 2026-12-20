#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
python3 - <<'PY'
from configparser import ConfigParser
from pathlib import Path

config = ConfigParser(interpolation=None)
config.read("scripts/supervisord.conf")
commands = {
    "corplink-headless": "/opt/Corplink/corplink-headless -serve-start",
    "corplink": "/usr/local/bin/wait-for-dns.sh",
    "3proxy": "/opt/3proxy/3proxy /etc/3proxy/3proxy.cfg",
    "fixroute": "/usr/local/bin/fixroute.sh",
}
assert set(config.sections()) == {"program:" + name for name in commands}
for name, command in commands.items():
    program = config["program:" + name]
    assert program["command"] == command and program.getboolean("autostart"), name
    if command.startswith("/usr/local/bin/"):
        assert Path("scripts", Path(command).name).is_file(), command

client = config["program:corplink-headless"]
assert client.getint("priority") < config["program:corplink"].getint("priority")
assert client["autorestart"] == "unexpected" and client["exitcodes"] == "0,1"
assert client.getint("startsecs") == 1800 and client.getint("startretries") == 5
assert config["program:3proxy"]["user"] == "nobody"
PY

grep -Fxq 'nserver 127.0.0.1' scripts/3proxy.cfg
grep -Fxq 'nscache 65536' scripts/3proxy.cfg
echo 'Supervisor programs and split DNS configuration: OK'
