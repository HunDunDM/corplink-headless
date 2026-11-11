# corplink-headless

corplink-headless is a headless client for Corplink VPN.

Supported runtimes:

- Docker on Linux hosts
- macOS (Apple Silicon) via Apple Virtualization framework + arm64 Linux guest

## Usage on Docker (Linux host)

1. Run the container as a daemon.

```bash
docker run -d \
  --name=corplink \
  --hostname=ubuntu \
  --device=/dev/net/tun \
  --cap-add=NET_ADMIN \
  --shm-size=512m \
  -p 8888:8118 \
  -p 1088:1080 \
  -e COMPANY_CODE="your_company" \
  overvenus/corplink:latest
```

2. Configure corplink.

```bash
# Scan QR code using Feilian App
docker exec -it corplink less -rf +F /var/log/corplink-headless/stdout.log
# Quit less if it prints "login success, company code: xxx"
```

3. Access corplink network via http proxy: localhost:8888 or socks5 proxy: localhost:1088.
  You can also route traffic to the container. The container will do SNAT for all traffic sent to it.

### HTTP request privacy

At startup, Privoxy removes `Forwarded`, `X-Forwarded-*`, `Via`, `X-Real-IP`
and other client/proxy identity headers. These public rules also apply after
private configuration overlays. Authentication, cookies and normal application
headers are retained. HTTPS CONNECT traffic remains encrypted and cannot be
filtered this way; an upstream proxy may add headers after Privoxy forwards a
request.

Run `make test` to verify header filtering with a local HTTP echo server.
The header test requires Python 3 and Docker with host networking on Linux.

### Private scripts and configuration

Put local files in `private/image/`. Builds exclude private files by default.
Use `INCLUDE_PRIVATE=1 make build` to include them, or pass
`--build-arg INCLUDE_PRIVATE=1` directly to `docker build`.
On startup, before VPN and proxy services start,
the image copies `rootfs/` over the container filesystem, sources `runtime.env`,
and runs executable `init.d/*.sh` hooks in filename order. An unsuccessful hook
stops startup. The `private/` submodule keeps these files in a separate private
repository; its Git metadata, documents and evidence are excluded from the
Docker context. Initialize it with `git submodule update --init private`
using an account with access to that repository.

See [private image configuration](docs/private-image.md) for setup, Privoxy
configuration examples, and validation. These files persist in image layers and
build caches; keep images containing them private.

## Usage on macOS (Apple Silicon)

### Prerequisites

1. Install Lima (`limactl`):

```bash
brew install lima
```

2. Ensure the repository has a published **Latest** release containing
   `corplink-headless-runtime-linux-arm64.tar.gz` and
   `corplink-headless-runtime-sha256sum.txt`. A tag alone or the Feilian client
   backup prerelease is not enough. Maintainers: see the
   [release flow](docs/macos-runtime.md#release-flow) to publish these assets.

3. Start Corplink in one command without cloning this repo:

```bash
limactl start \
  --set '.param.COMPANY_CODE="your_company"' \
  github:overvenus/corplink-headless/lima/corplink-headless
```

This command will:

- Start an Ubuntu Minimal arm64 VM with Apple Virtualization (`vmType: vz`)
- Download the latest arm64 runtime bundle published from Git tags
- Download the official arm64 Corplink package
- Install the same runtime stack as the Docker image inside the guest
- Expose host proxies on `127.0.0.1:8888` and `127.0.0.1:1088`

Notes:

- The `github:` template scheme requires Lima 2.x.
- If GitHub API rate limits affect template resolution, set `GH_TOKEN` or `GITHUB_TOKEN` before running `limactl`.

### Login and daily operations

```bash
# Watch QR code + login progress
LIMA_WORKDIR=/ limactl shell corplink-headless sudo less -rf +F /var/log/corplink-headless/stdout.log

# Runtime status
LIMA_WORKDIR=/ limactl shell corplink-headless sudo systemctl --no-pager status corplink-headless.service

# Open shell inside VM
LIMA_WORKDIR=/ limactl shell corplink-headless

# Stop VM
limactl stop corplink-headless
```

To remove the VM entirely:

```bash
limactl delete --force corplink-headless
```

After startup, proxies are exposed on host:

- HTTP: `127.0.0.1:8888`
- SOCKS5: `127.0.0.1:1088`

See [`docs/macos-runtime.md`](docs/macos-runtime.md) for design and maintenance details.

## Acknowledgments

* corplink-headless is inspired by [sleepymole/docker-corplink](https://github.com/sleepymole/docker-corplink).
  The Dockerfile and relevant scripts are modified from the project.
