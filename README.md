# corplink-headless

corplink-headless is a headless client for Corplink VPN.

## Quick start

With the default `RUNTIME=auto`, the same commands work on both platforms.

- **Linux** uses Docker. Install and start Docker Engine first. `make install`
  checks that the Docker CLI can reach the engine.
- **macOS** uses [Apple container](#apple-container-on-macos) on Apple silicon
  with macOS 26 or later. Follow the [Homebrew setup](#setup-and-login-startup)
  before starting the project, or follow the [Docker setup](#docker-on-macos)
  to use Docker mode.

After updating this checkout, run `make build`, `make destroy`, then
`make start` to [use the updated source](#daily-operations). The new
container will need a fresh Feilian login.

```bash
make install
make start
```

`make install` opens the configuration wizard on a new checkout before installing
the selected engine. Run `make config` to set up the configuration separately.
`make start` requires an interactive terminal only when creating a container.
It builds the image if needed, creates the container, and waits for the VPN
to connect. Scan the QR code
with the Feilian app if it appears. If your company requires VPN verification,
the client uses `MFA_METHOD` from `config.env` (default `otp`). Enter the
six-digit code in the same terminal or approve the push in the app.
Invalid formats are rejected locally. For SMS or email, type `resend` after
one minute to request a new code. The client submits at most three codes per
verification round and stops immediately if Feilian reports an attempt limit.
When the VPN is connected, the command returns and the proxy continues running
in the background.

If the container is already running, `make start` reports that and exits
successfully without checking the VPN. If the container is stopped, it starts
with its saved login in the background. Neither case prompts for verification
or waits for VPN connectivity. Use `make stop` to stop the container.

Immediately after a new login, Feilian may still be probing its VPN nodes.
When it reports that the VPN list is not ready, the client refreshes the list
and retries the connection after 5, 5, 10 and 10 seconds. After those four
attempts it reports the failure. Use `make show-vpn-err` to check the retries
and connection status before recreating the container.

**Sign-in is interactive only once per container.** If sign-in is interrupted
or the VPN stops working, [recreate the container](#sign-in-again).

Each sign-in attempt has a ten-minute deadline. Unscanned QR codes refresh
after one minute. Once scanned, confirm on the phone within the remaining
sign-in time. Three consecutive transient RPC failures stop polling.

In Apple container mode, `make start` stops the running BuildKit VM before
starting the proxy. The builder and its cache stay available for the next build.

Configure your client to use **HTTP or SOCKS5 at `127.0.0.1:8888`**. Docker and
Apple container both publish the shared proxy port on the host's loopback
interface by default. Only clients on the host can use this published address.
3proxy uses Feilian's local DNS so split-domain names resolve to the virtual
addresses routed through the VPN tunnel. Other container DNS requests are
DNATed on the physical interface to the headless client's DNS-over-TLS proxy,
which uses `223.5.5.5:853` or `8.8.8.8:853`. The proxy listens on the
container's IPv4 addresses, while the firewall only permits loopback access
to its listening port. This keeps public DNS requests from leaving the
physical container interface as plaintext. DNS traffic sent through the
Feilian `utun` interface is not redirected.

## Network design

This project provides a VPN-backed HTTP and SOCKS5 proxy. It does not decide
which host applications or destinations should use the proxy. A separate
traffic-splitting service on the host is expected to select those requests and
send them to the published proxy port. Keep the destination rules ahead of
broader direct rules and make sure the original hostname is preserved when a
request is sent to the SOCKS5 proxy.

The container has two independent DNS paths. 3proxy uses the VPN client's
local DNS for enterprise names and virtual addresses. Other plain DNS
requests leaving through the physical interface are redirected to the
container's DoT proxy. The DoT proxy uses encrypted connections to the fixed
public upstreams and has no plaintext fallback. DNS requests already routed
through the VPN interface are not redirected.

Browsers must not bypass the host's DNS and traffic-splitting service with
their own secure-DNS or DoH resolver. Disable the browser's **Use secure DNS**
setting and clear its DNS and socket caches after changing it. This requirement
applies regardless of the DNS mode used by the host traffic-splitting service.
It does not weaken the container's DNS boundary. Container DNS requests that
leave through the physical interface are still forced through the internal
DoT proxy.

The container's `fixroute` service only adjusts routes inside the container.
It waits for the VPN interface and its routes to stabilize, then sends the
container's default traffic through the VPN while keeping VPN control traffic,
public DoT upstreams and protected routes on the physical interface. It does
not replace the host's traffic-splitting service or modify the host routing
table.

## Sign in again

Recreate the container if you closed the terminal before sign-in finished,
Feilian requires another QR scan or verification code, or the container is
running but the VPN failed to connect or disconnected. Both `make restart`
and `make stop` followed by `make start` reuse the existing container and
cannot reopen the sign-in prompt.

Run these commands in order from an interactive terminal, using the same
runtime and container name for both commands.

```bash
make destroy
make start
```

`make destroy` clears the selected container's saved login and keeps the
image. `make start` creates a new container and waits for you to sign in.

## Route selected destinations through the SOCKS5 proxy

If your proxy client supports JavaScript profile overrides with a
`main(config)` function, use the following example in rule mode. If you
already have a `main` function, insert the proxy and rule changes before
its `return config` statement.

```js
function main(config) {
  const proxy = {
    name: "Corplink",
    type: "socks5",
    server: "127.0.0.1",
    port: 8888,
  };
  config.proxies = [...(config.proxies || []), proxy];
  config.rules = [
    `DOMAIN-SUFFIX,internal.example.com,${proxy.name}`,
    `DOMAIN-SUFFIX,dev.example.com,${proxy.name}`,
    `IP-CIDR,192.0.2.0/24,${proxy.name},no-resolve`,
    ...(config.rules || []),
  ];
  return config;
}
```

If you change `PROXY_PORT` in `config.env`, use the same port in the profile.
Replace the example domains and subnet with destinations that need the VPN.
`DOMAIN-SUFFIX` matches the domain and its subdomains.
`no-resolve` skips DNS lookups for the subnet rule.

The first matching rule wins. Keep these rules ahead of broader `DIRECT`
rules and the final `MATCH` rule. Reload the profile, open a matching site
through the client and check its connection log for the `Corplink` proxy.

## Daily operations

```bash
make config                         # create or repair config.env
make start                          # start the container and sign in on creation
make status                         # supervised services
make show-vpn-err                   # show the last 100 lines of corplink-headless stderr
make shell                          # shell inside the container
make stop                           # stop the container and keep the saved login
make restart                        # stop, then start with the saved login
make upgrade                        # upgrade Apple container or show Docker Desktop instructions
make destroy                        # remove the selected container and keep images
make clean                          # remove managed resources across engines, including remote Docker
make uninstall                      # clean up project resources and uninstall an empty macOS engine
```

The Go client writes sign-in events, VPN state changes and errors to stderr.
While the container is running, `make show-vpn-err` reads only
`/var/log/corplink-headless/stderr.log`. Check it before `make destroy`
removes the container.

The client checks VPN status every 10 seconds. A disconnect or three
consecutive transient status errors trigger recovery. It tries immediately,
then waits 5, 10, 20, 40 and 60 seconds between attempts while failures
remain transient. A permanent error stops recovery. A transient connection
failure or exhausted recovery attempts result in exit code 75 (EX_TEMPFAIL).

[Supervisor](https://supervisord.org/configuration.html#program-x-section-settings)
tracks the lifetime of the headless process independently of VPN status.

- During the first 30 minutes of each run, `make status` can show `STARTING`
  even when the VPN is connected. An early exit, including a login or MFA
  failure with code 1, counts as a failed start. Supervisor retries up to
  five times before reporting `FATAL`. Restarts cannot reopen the first
  interactive sign-in session.
- Once the process reaches `RUNNING`, the startup retry count resets.
  Supervisor leaves exit codes 0 and 1 alone and restarts the process on
  unexpected exits, including code 75. Each restart begins a new 30-minute
  startup period.

`make stop` preserves the container's filesystem and Feilian login state.
With Docker, it also disables the restart policy so the container stays
stopped after a Docker daemon restart. `make start` restores `--restart=always`
after successfully starting the container. `make restart` checks the image and
configuration before stopping and starting the container. If the settings
have changed, the running container stays up. For an existing container,
success means the container started. The VPN may still be connecting or
may have failed.

`make destroy` removes only the named managed container in the selected
runtime and its Apple proxy LaunchAgent, if applicable. This clears its
saved login. The next `make start` reuses the image if available. Run
`make build` **before** `make destroy` to update the image from source
while keeping the existing container if the build fails.

`make clean` works without `config.env` and checks the selected Docker engine
and, on macOS, Apple container regardless of `RUNTIME`. **Docker cleanup also
applies to remote engines.** Check the active Docker context and any
`DOCKER_CONTEXT` or `DOCKER_HOST` overrides before running `make clean` or
`make uninstall`.

It removes all containers and unused images labeled `io.github.overvenus.corplink-headless.managed=true`,
including older builds under other names. **Aliases and derived images or
containers that inherit this label are also in scope.** Resources without
the label are left alone. On macOS it also removes the project's Apple
container LaunchAgents, even when that engine is stopped. If Apple resource
cleanup fails, remaining LaunchAgents are kept for the next attempt.
If an engine is unavailable, start it and rerun `make clean` to remove its
containers and images.

With Apple container, `make stop` removes the proxy LaunchAgent even if the
container has already been deleted. `make uninstall` runs `make clean` first
and then cleans managed resources in the selected runtime before checking
whether it can uninstall the engine. In Docker mode, `make destroy` and
this second cleanup step use the same Docker selection rules.
`make uninstall` lists remaining
containers and images, as well as persistent volumes in Apple container mode,
with commands you can run to remove individual resources.
Run only the commands for resources you no longer use, then rerun
`make uninstall` while the selected engine is still available. The Apple
BuildKit VM and base images are shared with other projects and are left for
manual removal.

For a Docker builder managed by Buildx, use `docker buildx ls` to find the
builder and `docker buildx rm BUILDER` to remove its registration and container.

On macOS, with an empty engine and no volumes, Apple container mode stops the
engine and verifies that the API server is unregistered before uninstalling.
If this check fails, the installation and data directory are retained.
Both Homebrew and official
`.pkg` uninstalls delete the default Apple container data directory, including
service images, BuildKit caches, and kernels, and remove user settings.
For Homebrew, `make uninstall` also unregisters the login service.
For the official `.pkg`, it calls Apple's
uninstaller with `-d`.
An engine using a custom data directory requires manual cleanup.
Docker mode disables Docker Desktop login startup and removes its cask when the
selected engine is the local Homebrew-installed Docker Desktop. The cask
uninstall preserves Docker Desktop's local data files and shared Docker CLI
configuration.

## Configuration

`make config` asks for the Feilian company code, proxy port (default `8888`),
runtime (default `auto`), Go module proxy (default `proxy.golang.org`, with
`goproxy.cn` as the second choice), and VPN verification method (default
`otp`). Commands that use the configuration run the
same check before operating. The wizard fills missing or invalid settings,
keeps valid values, and saves `config.env` before the command continues. Edit
`config.env` with unquoted `KEY=value` assignments to change valid settings or
set a custom `GOPROXY`. Proxy URLs must omit usernames and passwords because
`GOPROXY` is passed to the image builder as a build argument. The same URL
and port checks apply to environment and Make command-line overrides.

Set `MFA_METHOD` to `otp` (Feilian app code), `mobile` (SMS), `email` or
`push` (in-app approval). Older configurations default to `otp`. Run
`make config` to add the missing setting or edit it directly. The client
uses this setting only when the server requires two-step verification.
If the server does not offer the configured method, sign-in stops without
trying another method. Choose a supported method in `config.env` and
[recreate the container](#sign-in-again) to retry.

Only the settings in `config.env.example` are accepted. Omit a setting
to use its default or prompt. Explicitly empty values are rejected, including
on the Make command line. Use an IPv4 address or a bracketed IPv6 address
such as `[::1]` for `PROXY_BIND`. A non-loopback bind can expose the
unauthenticated proxy to other machines.

New files include the optional settings from `config.env.example` as comments.
A command-line `RUNTIME` applies to that invocation. The wizard saves the
runtime you select for future commands.

For automation, provide a valid `config.env` before running configured
commands. `make clean` and `make test` work independently of the file.
A non-interactive `make build` can also use defaults and Make variable
overrides in a checkout without `config.env`.

Set `PROXY_PORT` in `config.env` to change the shared host port for HTTP and
SOCKS5. Leave `PROXY_BIND` at its default of `127.0.0.1` for local access.
The 3proxy `auto` listener also recognizes raw TLS and routes it by SNI.
On Linux with Docker, you can also route traffic directly to the container,
which applies SNAT to forwarded traffic.

To select a runtime explicitly, set `RUNTIME=docker` or `RUNTIME=container`
in `config.env`. `make build` rebuilds `IMAGE` (default `corplink-headless:local`)
in the selected runtime's local image store. Docker uses the engine's default
architecture. Apple container builds for ARM64. `GOPROXY` controls Go module
downloads during the build.

Docker names the container `CONTAINER_NAME` (default `corplink-headless`).
Apple container uses `DEVICE_HOSTNAME.CONTAINER_NAME` (default
`ubuntu.corplink-headless`). Keep `DEVICE_HOSTNAME` (default `ubuntu`) stable
when recreating a container because Feilian can use it to derive the device ID.
If an unmanaged container from an older checkout already uses the same name,
choose another `CONTAINER_NAME` or rename the old container before starting
this one.

An existing container keeps its image, company code and published address.
Before resuming a stopped container, `make start` checks these settings and
leaves it stopped if they differ. Restore the original setting or image to keep
the saved login. To apply the new settings, run `make destroy` and then
`make start` with the same runtime and any other Make variable overrides.
Recreating the container clears its saved login state.

## Docker on macOS

```bash
make install RUNTIME=docker
```

- If `docker info` can reach an engine, the project will use that engine. Enable
  automatic startup in the engine's settings or service manager.
- If the `docker` CLI is installed and the engine is unreachable, start your
  existing engine or install Docker Desktop manually with
  `brew install --cask docker-desktop`.
- If the CLI is missing, the installer looks for Docker Desktop, Colima,
  OrbStack, and Rancher Desktop. If it finds one, set up its Docker CLI and rerun
  `make install`. If it finds none, it installs Docker Desktop with Homebrew.

For Docker Desktop, open the app and complete its first-run setup. In
**Settings > General**, enable **Start Docker Desktop when you sign in to your
computer**. If the CLI is missing from `PATH`, check the CLI tools location
under **Settings > Advanced** and open a new terminal.

Set `RUNTIME=docker` with the configuration wizard or in `config.env` to use
Docker on subsequent runs. Once the engine is running, use `make start`. In Docker mode,
`make upgrade` directs you to **Check for updates** in Docker Desktop.

## Apple container on macOS

[Apple container](https://github.com/apple/container) runs each Linux container
in a lightweight VM using Apple's Virtualization framework. It builds the ARM64
image locally from the same Dockerfile as Docker. Container networking requires
macOS 26 or later.

### Setup and login startup

`make install` checks for TCP and UDP conflicts on port 53 (vmnet DNS) and
on the API server's IPv4 loopback ports 1053 and 2053. If another process
such as Clash occupies one of those ports, move or disable that listener
before retrying.

It then checks for an existing `container` CLI and uses Homebrew if it
needs to install one. For Homebrew installations, it pins the installed
version and registers the engine for macOS login startup. It reuses a healthy,
registered service.
Once the engine is ready, it installs the recommended Linux kernel if the
default kernel is missing. If Apple container was installed outside Homebrew,
follow the [migration steps](#switching-to-homebrew) to enable Homebrew service
management.

```bash
make install RUNTIME=container
```

`make start` registers a separate proxy LaunchAgent. At login, the agent waits
for the Apple container service to become ready, then starts the existing
container. It also restarts the container if it exits. If Feilian requires
interactive sign-in again, run `make destroy` followed by `make start`.

### Upgrading Apple container

With Apple container selected, use `make upgrade` to upgrade its Homebrew installation.
If Homebrew has an update, the command stops the engine, temporarily removes
its pin if present, upgrades the formula, and restores the previous pin and
service settings. It also downloads and installs the recommended Linux kernel
with `container system kernel set --recommended --force`, even when the
formula is already current.

```bash
make upgrade
```

An engine upgrade interrupts running containers. If the proxy LaunchAgent is
enabled, it resumes the existing Corplink container when the engine is ready.
A kernel-only upgrade leaves running containers running. If the engine was
stopped, the command starts it temporarily to install the kernel and stops it
afterward. Existing containers continue to use the kernel saved in their
bundles. New containers use the updated default.

If the Homebrew upgrade fails, the command attempts to restore the previous
pin and running state using the installed formula.
Upgrade requires a verifiable engine status. If the API server is registered
but unresponsive, restore it or stop it explicitly before retrying.

### Switching to Homebrew

For Apple's official `.pkg` installation, stop the proxy using the same
project configuration you used to start it. Then stop the engine and run
Apple's uninstaller with `-k` to keep the Apple container data directory.

```bash
make stop RUNTIME=container
container system stop
/usr/local/bin/uninstall-container.sh -k
```

For other non-Homebrew installations, use the uninstall procedure provided by
the installer.

After the old installation has been removed, run the following command to
install Apple container with Homebrew and register it for login startup.

```bash
make install RUNTIME=container
```

Run `make start RUNTIME=container` to resume the proxy and register its
LaunchAgent with the Homebrew CLI path.

### Hostname and device ID

Apple container uses the part of the container ID before the first dot as the
guest hostname. Set `DEVICE_HOSTNAME` to a short name without dots. Feilian
uses the guest's DMI UUID for its device ID when available. Otherwise, it
derives part of the ID from the hostname.

If an earlier checkout created a container named `ubuntu`, use that checkout
to stop it before switching. The new ID selects a separate container with
its own login state.

### Networking

`make start` configures `223.5.5.5` as the container's initial resolver and
grants `NET_ADMIN` so Feilian can create its TUN interface and routes. The
`iptables` DNS DNAT and filtering rules in `startup.sh` also require `NET_RAW`.
The initial resolver is only the input to the container's normal DNS client.
Before the other services start, physical-interface DNS is redirected to the
internal DoT proxy, so it does not leave the container as plaintext.

Supervisor reads all four program definitions from `scripts/supervisord.conf`.
Before starting Feilian, `wait-for-dns.sh` checks the local TCP listener
on port 1053 up to 300 times, sleeping 100 ms between attempts. It does not
require an external DNS query to succeed.

Once `utun` has an IPv4 address, `fixroute` waits for at least one explicit
IPv4 route on that interface and a stable set of routes across two polling
intervals. It ignores the default route and automatic kernel routes. This is
a startup heuristic, not confirmation that every enterprise route is present.
Every 10 seconds it checks the interface index and IPv4 prefixes. A change
restarts the stability check on the physical default route. With an unchanged
interface and a healthy DNS path, ordinary route updates after initialization
do not restart the wait.

Before switching the container default to `utun`, `fixroute` checks that both
the route table and the selected path for `223.5.5.5` use the physical interface.
It maintains this DNS bypass itself, independently of VPN initialization.
If the interface or DNS path check fails, it restores the physical default.

Both DoT endpoints and the IPv4 entries in `vpn.conf`'s `ProtectedRoute` array
use the physical interface. `fixroute` reads that array with `jq` and reserves
route protocol 242 for exceptions it installs. It removes obsolete tagged
routes only after reading a valid list, preserving existing physical routes
managed by other services.

Feilian uses `127.0.0.1:31080` and `127.0.0.1:31443` for browser quick login
inside the container. These ports stay inside the VM.

## HTTP request privacy

3proxy removes `Forwarded`, `X-Forwarded-*`, `Via`, `X-Real-IP`
and other client/proxy identity headers. Authentication, cookies and normal
application headers are retained. HTTPS CONNECT traffic remains encrypted.

## Testing

Run `make test` with Docker, Python 3 and `jq` available to check the shared
proxy port, header filtering, DNS startup, firewall rules and VPN routing.
Apple runtime tests use a simulated CLI and require no Apple container
installation.
Run `mise exec go@1.27.4 -- go test ./...`
to check VPN polling, error handling, verification-code retries and DoT
upstream routes. The route check uses Bash with a mock `ip` command.

## Acknowledgments

* corplink-headless is inspired by [sleepymole/docker-corplink](https://github.com/sleepymole/docker-corplink).
  The Dockerfile and relevant scripts are modified from the project.
