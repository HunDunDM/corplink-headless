# corplink-headless

corplink-headless is a headless client for Corplink VPN.

Supported runtimes:

- Docker on Linux hosts
- [Apple container](https://github.com/apple/container) on macOS (Apple silicon)

## Quick start with make

The same targets work on both runtimes: `make` uses Docker on Linux and Apple
container on macOS (override with `RUNTIME=docker` or `RUNTIME=container`).

```bash
make up COMPANY_CODE=your_company   # create and start the container
make logs                           # scan the QR code, watch login
make status                         # supervised services
make shell                          # shell inside the container
make stop                           # stop; login state is kept
make start                          # start the stopped container again
make destroy                        # remove the container and its login state
```

Proxies are published on `127.0.0.1:8888` (HTTP) and `127.0.0.1:1088` (SOCKS5);
set `PROXY_BIND=0.0.0.0` to expose them on all interfaces. Other variables:
`IMAGE`, `CONTAINER_NAME` (Docker only, default `corplink`) and
`DEVICE_HOSTNAME` (default `ubuntu`). Keep `DEVICE_HOSTNAME` unchanged when you
recreate the container: the Feilian service derives its device ID from it.

## Usage on Docker (Linux host)

1. Run the container as a daemon.

```bash
docker run -d \
  --name=corplink \
  --hostname=ubuntu \
  --device=/dev/net/tun \
  --cap-add=NET_ADMIN \
  --shm-size=512m \
  -p 127.0.0.1:8888:8118 \
  -p 127.0.0.1:1088:1080 \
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

3proxy removes `Forwarded`, `X-Forwarded-*`, `Via`, `X-Real-IP`
and other client/proxy identity headers. These public rules also apply after
private configuration overlays. Authentication, cookies and normal application
headers are retained. HTTPS CONNECT traffic remains encrypted and cannot be
filtered this way; an upstream proxy may add headers after Privoxy forwards a
request.

Run `make test` to verify header filtering with a local HTTP echo server.
The proxy test requires Python 3 and Docker on Linux.

### Private scripts and configuration

Put local files in `private/image/`. Builds exclude private files by default.
Use `make build INCLUDE_PRIVATE=1 IMAGE=corplink:private` to include them under
a separate local tag. With `docker build`, pass `--build-arg INCLUDE_PRIVATE=1`
and choose a local tag with `-t`.
On startup, before VPN and proxy services start,
the image copies `rootfs/` over the container filesystem, sources `runtime.env`,
and runs executable `init.d/*.sh` hooks in filename order. An unsuccessful hook
stops startup. The `private/` submodule keeps these files in a separate private
repository; its Git metadata, documents and evidence are excluded from the
Docker context. Initialize it with `git submodule update --init private`
using an account with access to that repository.

Copy the public template in `private-example/image/` into `private/image/` to
get started. Local files persist in image layers and build caches, so keep images
containing them private. See [private image configuration](docs/private-image.md)
for setup, 3proxy routing examples, and validation.

## Usage on macOS (Apple container)

Apple container runs the same arm64 image in a lightweight VM. It needs an
Apple silicon Mac and macOS 26 or later.

```bash
container system start
container run -d \
  --name=ubuntu \
  --cap-add=NET_ADMIN \
  --cap-add=NET_RAW \
  -p 127.0.0.1:8888:8118 \
  -p 127.0.0.1:1088:1080 \
  -e COMPANY_CODE="your_company" \
  overvenus/corplink:latest

# Scan the QR code
container exec -it ubuntu less -rf +F /var/log/corplink-headless/stdout.log
```

Or use `make up COMPANY_CODE=your_company`. Apple container has no
`--hostname`; the container name becomes the hostname, which the Feilian service
uses for its device ID. Keep the name the same (`ubuntu`, matching the Docker
example) whenever you recreate the container; `make` names it after
`DEVICE_HOSTNAME`.

Proxies are exposed on `127.0.0.1:8888` (HTTP) and `127.0.0.1:1088` (SOCKS5).
See [Apple container runtime](docs/apple-container.md) for daily operations,
private images and limitations.

## Acknowledgments

* corplink-headless is inspired by [sleepymole/docker-corplink](https://github.com/sleepymole/docker-corplink).
  The Dockerfile and relevant scripts are modified from the project.
