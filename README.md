# corplink-headless

corplink-headless is a headless client for Corplink VPN.

Supported runtimes:

- Docker on Linux hosts
- [Apple container](https://github.com/apple/container) on macOS (Apple silicon)

## Quick start with make

Copy `config.env.example` to `config.env` and set `COMPANY_CODE` to your company
code. If the file is missing, the first `make up` creates it and prompts you to
edit it before starting a container. Use unquoted `KEY=value` assignments as in
the example.

Set `RUNTIME` in `config.env` to choose Docker or Apple container. With
`RUNTIME=auto`, `make` selects Docker on Linux and Apple container on macOS.
`GOPROXY` controls Go module downloads when building the image.

Build the image from this checkout before starting it. For Apple container, run
`container system start` and then `make build`. With Docker, specify a single
platform for a local build, for example `make build PLATFORMS=linux/amd64` or
`make build PLATFORMS=linux/arm64`.

```bash
make up                             # create and start the container
make logs                           # scan the QR code, watch login
make status                         # supervised services
make shell                          # shell inside the container
make stop                           # stop; login state is kept
make start                          # start the stopped container again
make destroy                        # remove the container and its login state
```

HTTP and SOCKS5 share `127.0.0.1:8888`. Select either protocol in each client.
`PROXY_PORT` changes the shared host port. `PROXY_BIND=0.0.0.0` exposes the
listener on all interfaces. The 3proxy `auto` listener also recognizes raw TLS
and routes it by SNI.
Other Make variables include `IMAGE`, `CONTAINER_NAME` (Docker only, default
`corplink`) and `DEVICE_HOSTNAME` (default `ubuntu`). Keep `DEVICE_HOSTNAME`
unchanged when you recreate the container because the Feilian service derives
its device ID from it.

## Usage on Docker (Linux host)

1. Run the container as a daemon with the shared proxy port published.

```bash
docker run -d \
  --name=corplink \
  --hostname=ubuntu \
  --device=/dev/net/tun \
  --cap-add=NET_ADMIN \
  --shm-size=512m \
  -p 127.0.0.1:8888:8888 \
  -e COMPANY_CODE="your_company" \
  overvenus/corplink:latest
```

2. Configure corplink.

```bash
# Scan QR code using Feilian App
docker exec -it corplink less -rf +F /var/log/corplink-headless/stdout.log
# Quit less if it prints "login success, company code: xxx"
```

3. Access the Corplink network through an HTTP or SOCKS5 proxy at `127.0.0.1:8888`.
   You can also route traffic to the container. The container will do SNAT for all traffic sent to it.

### HTTP request privacy

3proxy removes `Forwarded`, `X-Forwarded-*`, `Via`, `X-Real-IP`
and other client/proxy identity headers. Authentication, cookies and normal
application headers are retained. HTTPS CONNECT traffic remains encrypted.

Run `make test` to verify header filtering with a local HTTP echo server.
The proxy test requires Python 3 and Docker on Linux.

## Usage on macOS (Apple container)

Apple container runs the same arm64 image in a lightweight VM. It needs an
Apple silicon Mac and macOS 26 or later.

```bash
container system start
container run -d \
  --name=ubuntu \
  --cap-add=NET_ADMIN \
  --cap-add=NET_RAW \
  -p 127.0.0.1:8888:8888 \
  -e COMPANY_CODE="your_company" \
  overvenus/corplink:latest

# Scan the QR code
container exec -it ubuntu less -rf +F /var/log/corplink-headless/stdout.log
```

Or set `COMPANY_CODE` in `config.env` and run `make up`. Apple container has no
`--hostname`; the container name becomes the hostname, which the Feilian service
uses for its device ID. Keep the name the same (`ubuntu`, matching the Docker
example) whenever you recreate the container; `make` names it after
`DEVICE_HOSTNAME`.

The direct command above publishes both protocols on `127.0.0.1:8888`.
See [Apple container runtime](docs/apple-container.md) for daily operations and
limitations.

## Acknowledgments

* corplink-headless is inspired by [sleepymole/docker-corplink](https://github.com/sleepymole/docker-corplink).
  The Dockerfile and relevant scripts are modified from the project.
