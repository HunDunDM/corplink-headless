# Apple container runtime (macOS)

[Apple container](https://github.com/apple/container) runs each Linux container
in its own lightweight VM through the Virtualization framework. It builds the
ARM64 Corplink image locally from the same Dockerfile used by Docker.

Requirements: an Apple silicon Mac, macOS 26 or later (container networking
needs it), and the `container` CLI.

## Start

Copy `config.env.example` to `config.env` and set `COMPANY_CODE` before
starting the container. `PROXY_PORT` defaults to `8888` and serves both HTTP and
SOCKS5 on the same port.

```bash
make install
make start
```

With `RUNTIME=auto`, `make` selects Apple container on macOS. `make install`
installs Apple container and registers the AC service for login startup when
the tool is missing. For an existing installation, use `make install FORCE=1`
to register that service explicitly. If Apple container is unavailable,
`make start` reports the problem and you can start it with `container system start`.
`make start` then builds the local image if needed and starts a new or existing
proxy container through a separate LaunchAgent.

To run directly with both proxies published, use the following commands.

```bash
container system start
make build RUNTIME=container
container run -d --name ubuntu.corplink-headless \
  --cap-add NET_ADMIN --cap-add NET_RAW \
  -p 127.0.0.1:8888:8888 \
  -e COMPANY_CODE=your_company \
  corplink-headless:local
```

- `NET_ADMIN` lets the Feilian service create its TUN interface and routes.
  `NET_RAW` is needed in addition for the `iptables` NAT rule in `startup.sh`.
- The proxy port is published on `127.0.0.1` only. The Feilian service also listens on
  `127.0.0.1:31080`/`31443` inside the container for browser quick login; these
  are not published.
- Set `DEVICE_HOSTNAME` for the guest hostname (default `ubuntu`) and
  `CONTAINER_NAME` for the suffix of the container ID (default
  `corplink-headless`). `IMAGE` defaults to `corplink-headless:local` and
  `PROXY_BIND` defaults to `127.0.0.1`.

## Container name and device ID

The Makefile uses `DEVICE_HOSTNAME.CONTAINER_NAME` as the container ID. Apple
container uses the first label of that ID as the guest hostname, so
`DEVICE_HOSTNAME` must be a short hostname without dots. Without a DMI UUID in
the guest, the Feilian service derives part of its device ID from the hostname.
Keep `DEVICE_HOSTNAME` stable when recreating a container.

If an earlier checkout created a container named `ubuntu`, use that checkout
to stop it and remove its proxy LaunchAgent before switching. The new ID
selects a separate container with its own login state.

## Daily operations

| Task | Command |
| --- | --- |
| Watch login / QR code | `make logs` |
| Service status | `make status` |
| Shell | `make shell` |
| Stop and remove the proxy LaunchAgent (state kept) | `make stop` |
| Create or restart the container (state kept) | `make start` |
| Remove the container and project-built local images | `make destroy` |
| Remove all project resources and the project AC startup task | `make uninstall` |

The proxy LaunchAgent starts the existing container after login, once the AC
service is ready, and restarts it if it exits. `make stop` removes that agent
even if the container has already been deleted. A stopped container keeps its
filesystem and Feilian login state. `make uninstall` removes this project's
LaunchAgents and resources in the selected runtime. The Apple container tool
and login tasks installed by other projects stay on the machine.

## Not yet verified on Apple container

The image is tested under Docker on Linux. These Apple container specifics have
not been exercised yet:

- `/dev/net/tun` and VPN routing through the Feilian TUN interface.
- `iptables -t nat` with `NET_ADMIN` + `NET_RAW`.
- Whether the guest exposes `/sys/class/dmi/id/product_uuid`. If it does, the
  device ID follows that UUID instead of the hostname.
- Building with `container build`.
- Starting at login and restarting through `launchd`.
