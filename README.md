# corplink-headless

corplink-headless is a headless client for Corplink VPN.

Supported runtimes:

- Docker on Linux hosts
- [Apple container](https://github.com/apple/container) on macOS (Apple silicon)

## Quick start with make

Copy `config.env.example` to `config.env` and set `COMPANY_CODE` to your company
code. If the file is missing, the first `make start` creates it and prompts you to
edit it before starting a container. Use unquoted `KEY=value` assignments as in
the example.

Set `RUNTIME` in `config.env` to choose Docker or Apple container. With
`RUNTIME=auto`, `make` selects Docker on Linux and Apple container on macOS.
`GOPROXY` controls Go module downloads when building the image.

`make install` installs Apple container if needed, initializes its Linux kernel
and configures the Apple container service to start at login. For an existing
installation, use `make install FORCE=1` to register this project's service
LaunchAgent. In Docker mode, `make install` checks the Docker engine. If an
existing Apple container installation is stopped, run `container system start`
before building or bringing up a container.

`make build` uses the selected runtime's default builder and stores
`corplink-headless:local` in its local image store. Docker builds for the
engine's default architecture. Apple container builds for ARM64. `make start`
builds the image automatically when it is missing from that store.

```bash
make start                          # create or resume the container
make logs                           # scan the QR code, watch login
make status                         # supervised services
make shell                          # shell inside the container
make stop                           # stop and remove the proxy LaunchAgent on macOS
make destroy                        # remove the container and locally built images
make uninstall                      # clean up project resources and login startup
```

An existing container keeps its image, company code and published address. If
these differ from the current settings, `make start` reports the mismatch and
leaves the container as it is. Check the setting named in the error. Restore the
original setting or image to keep the saved login. To apply the new settings,
run `make destroy` and then `make start` with the same runtime and any other Make
variable overrides. Recreating the container clears its saved login state.

In Docker mode, `make stop` also disables Docker's restart policy. The
container stays stopped after a Docker daemon restart. `make start` enables
`--restart=always` again after successfully starting the container.
If a container from an older checkout already uses the same name, choose
another `CONTAINER_NAME` or rename the old container before starting this one.

HTTP and SOCKS5 share `127.0.0.1:8888`. Select either protocol in each client.
`PROXY_PORT` changes the shared host port. `PROXY_BIND=0.0.0.0` exposes the
listener on all interfaces. The 3proxy `auto` listener also recognizes raw TLS
and routes it by SNI.
Other Make variables include `IMAGE`, `CONTAINER_NAME` (default
`corplink-headless`) and `DEVICE_HOSTNAME` (default `ubuntu`). Docker uses
`CONTAINER_NAME` as the container name. Apple container uses
`DEVICE_HOSTNAME.CONTAINER_NAME`, such as `ubuntu.corplink-headless`. Keep
`DEVICE_HOSTNAME` stable because the Feilian service uses it to derive its
device ID.

## Usage on Docker (Linux host)

1. Build the local image and run the container with the shared proxy port published.

```bash
make build RUNTIME=docker
docker run -d \
  --name=corplink-headless \
  --hostname=ubuntu \
  --restart=always \
  --device=/dev/net/tun \
  --cap-add=NET_ADMIN \
  --shm-size=512m \
  -p 127.0.0.1:8888:8888 \
  -e COMPANY_CODE="your_company" \
  corplink-headless:local
```

2. Configure corplink.

```bash
# Scan QR code using Feilian App
docker exec -it corplink-headless less -rf +F /var/log/corplink-headless/stdout.log
# Quit less if it prints "login success, company code: xxx"
```

3. Access the Corplink network through an HTTP or SOCKS5 proxy at `127.0.0.1:8888`.
   You can also route traffic to the container. The container will do SNAT for all traffic sent to it.

### HTTP request privacy

3proxy removes `Forwarded`, `X-Forwarded-*`, `Via`, `X-Real-IP`
and other client/proxy identity headers. Authentication, cookies and normal
application headers are retained. HTTPS CONNECT traffic remains encrypted.

Run `make test` with Docker available to check the shared proxy port, header
filtering and local lifecycle scripts. Run `mise exec go@1.27.4 -- go test ./...`
to check VPN connection polling and error handling.

## Usage on macOS (Apple container)

Apple container runs the same arm64 image in a lightweight VM. It needs an
Apple silicon Mac and macOS 26 or later.

```bash
container system start
make build RUNTIME=container
container run -d \
  --name=ubuntu.corplink-headless \
  --cap-add=NET_ADMIN \
  --cap-add=NET_RAW \
  -p 127.0.0.1:8888:8888 \
  -e COMPANY_CODE="your_company" \
  corplink-headless:local

# Scan the QR code
container exec -it ubuntu.corplink-headless less -rf +F /var/log/corplink-headless/stdout.log
```

Or set `COMPANY_CODE` in `config.env` and run `make start`. Apple container uses
the part of the container ID before the first dot as the guest hostname. In
this example, the guest hostname is `ubuntu`, matching the Docker example.

The direct command above publishes both protocols on `127.0.0.1:8888`.
See [Apple container runtime](docs/apple-container.md) for daily operations and
limitations.

## Acknowledgments

* corplink-headless is inspired by [sleepymole/docker-corplink](https://github.com/sleepymole/docker-corplink).
  The Dockerfile and relevant scripts are modified from the project.
