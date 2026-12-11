# corplink-headless

corplink-headless is a headless client for Corplink VPN.

## Quick start

With the default `RUNTIME=auto`, the same commands work on both platforms.

- **Linux** uses Docker. Start the Docker engine first.
- **macOS** uses [Apple container](docs/apple-container.md) on Apple silicon
  with macOS 26 or later. Run `make install` for first-time setup. If an
  existing installation is stopped, run `container system start`.

Copy `config.env.example` to `config.env` and replace `COMPANY_CODE=example` with
your company code. Use unquoted `KEY=value` assignments. If `config.env` is
missing, `make start` creates it and prompts you to edit it before continuing.

```bash
make start
make logs
```

`make start` builds the local image if needed, then creates or resumes the
container. Scan the QR code in the logs with the Feilian app. When you see
`login success`, press Ctrl+C and then `q` to exit the log viewer.

Configure your client to use **HTTP or SOCKS5 at `127.0.0.1:8888`**. Docker and
Apple container both publish the shared proxy port on the host's loopback
interface by default. Only clients on the host can use this published address.

## Daily operations

```bash
make start                          # create or resume the container
make logs                           # scan the QR code, watch login
make status                         # supervised services
make shell                          # shell inside the container
make stop                           # stop the container and keep the saved login
make destroy                        # remove the container and locally built images
make uninstall                      # clean up project resources and login startup
```

In Docker mode, `make stop` also disables Docker's restart policy. The
container stays stopped after a Docker daemon restart. `make start` enables
`--restart=always` again after successfully starting the container.
On macOS with Apple container, `make start` registers a proxy LaunchAgent
that restarts the container at login. `make stop` removes that agent.

## Configuration

Set `PROXY_PORT` in `config.env` to change the shared host port for HTTP and
SOCKS5. Leave `PROXY_BIND` at its default of `127.0.0.1` for local access.
The 3proxy `auto` listener also recognizes raw TLS and routes it by SNI.
On Linux with Docker, you can also route traffic directly to the container,
which applies SNAT to forwarded traffic.

To select a runtime explicitly, set `RUNTIME=docker` or `RUNTIME=container`
in `config.env`. `make install` checks the Docker engine in Docker mode.
`make build` rebuilds `IMAGE` (default `corplink-headless:local`) in the selected
runtime's local image store. Docker uses the engine's default architecture.
Apple container builds for ARM64. `GOPROXY` controls Go module downloads
during the build.

Docker uses `CONTAINER_NAME` (default `corplink-headless`) as the container name.
Apple container uses `DEVICE_HOSTNAME.CONTAINER_NAME` (default
`ubuntu.corplink-headless`). Keep `DEVICE_HOSTNAME` stable because the Feilian
service uses it to derive its device ID.
If a container from an older checkout already uses the same name, choose
another `CONTAINER_NAME` or rename the old container before starting this one.

An existing container keeps its image, company code and published address. If
these differ from the current settings, `make start` reports the mismatch and
leaves the container as it is. Restore the original setting or image to keep
the saved login. To apply the new settings, run `make destroy` and then
`make start` with the same runtime and any other Make variable overrides.
Recreating the container clears its saved login state.

## HTTP request privacy

3proxy removes `Forwarded`, `X-Forwarded-*`, `Via`, `X-Real-IP`
and other client/proxy identity headers. Authentication, cookies and normal
application headers are retained. HTTPS CONNECT traffic remains encrypted.

## Testing

Run `make test` with Docker available to check the shared proxy port, header
filtering and local lifecycle scripts. Run `mise exec go@1.27.4 -- go test ./...`
to check VPN connection polling and error handling.

## Acknowledgments

* corplink-headless is inspired by [sleepymole/docker-corplink](https://github.com/sleepymole/docker-corplink).
  The Dockerfile and relevant scripts are modified from the project.
