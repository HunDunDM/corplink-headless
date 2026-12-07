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
make up
```

With `RUNTIME=auto`, `make` selects Apple container on macOS. `make install`
installs Apple container and initializes it when the tool is missing. If an
existing installation is not running, `make up` reports the problem and you
can start it with `container system start`. `make up` then builds the local
image if needed and starts the proxy container.

To run directly with both proxies published, use the following commands.

```bash
container system start
make build RUNTIME=container
container run -d --name ubuntu \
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
- `make` variables: `DEVICE_HOSTNAME` (default `ubuntu`, also the container
  name), `IMAGE` (default `corplink-headless:local`) and `PROXY_BIND`
  (default `127.0.0.1`).

## Container name and device ID

Apple container has no `--hostname` option. The container name is its ID and its
hostname. Without a DMI UUID in the guest, the Feilian service derives part of
its device ID from the hostname and replaces a stored ID that does not match it.
Recreating the container under a different name therefore registers a new
device. Keep `DEVICE_HOSTNAME` stable; `ubuntu` matches the Docker example, so a
device ID moved from a Docker setup stays valid.

## Daily operations

| Task | Command |
| --- | --- |
| Watch login / QR code | `make logs` |
| Service status | `make status` |
| Shell | `make shell` |
| Stop | `make stop` |
| Start again (state kept) | `make start` |
| Remove the container | `make destroy` |

Apple container has no restart policy. After a reboot or logout, run
`make start`. A stopped container keeps its filesystem, including the
Feilian login state; `make destroy` removes it.

## Not yet verified on Apple container

The image is tested under Docker on Linux. These Apple container specifics have
not been exercised yet:

- `/dev/net/tun` and VPN routing through the Feilian TUN interface.
- `iptables -t nat` with `NET_ADMIN` + `NET_RAW`.
- Whether the guest exposes `/sys/class/dmi/id/product_uuid`. If it does, the
  device ID follows that UUID instead of the hostname.
- Building with `container build`.
