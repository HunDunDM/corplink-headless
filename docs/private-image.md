# Local private image configuration

Builds exclude private files by default. Run
`make build INCLUDE_PRIVATE=1 IMAGE=corplink:private` to build an image with the
files in `private/image/`.
The `private/` directory is a Git submodule backed by a separate private
repository. The parent repository tracks only its URL and commit, not its files.
The existing multi-platform Dockerfile requires BuildKit/Buildx as before. Other documents,
evidence and Git metadata under `private/` are excluded from the Docker context.

To use the configuration tracked in the private repository, initialize the
submodule with an account that has access:

```sh
git submodule update --init private
```

Commit configuration changes inside `private/` and push them to its private
remote before committing the updated submodule pointer in the parent repository.
The parent repository does not store the submodule's file contents.

## Directory layout

```text
private/
  .gitkeep
  image/
    runtime.env
    rootfs/
      etc/3proxy/http-routes.cfg
    init.d/
      20-local-setup.sh
```

The image stores this bundle at `/opt/Corplink/private/image`, beneath a
root-only directory. The build copies these files after the standard service
installation, without executing hooks or printing configuration values. The Go
builder copies only its source directories and receives no private files.

## Startup order

Before iptables and supervisord start, `startup.sh`:

1. Copies children of the private `rootfs/` to `/`, preserving file modes.
   For example, `rootfs/etc/3proxy/http-routes.cfg` replaces `/etc/3proxy/http-routes.cfg`.
2. Sources private `runtime.env` with automatic export. Assignments here override
   inherited environment variables, including those set with `docker run -e`.
3. Executes `init.d/*.sh` in filename order. Hooks must be executable and have a
   valid shebang. A failure stops startup before managed services launch.
4. Starts the existing network setup and supervised services.

Steps 1–3 run on every container start, so hooks should be idempotent. Hooks run
as root in child processes: put environment assignments in `runtime.env` when
they need to reach the services. A hook's own `export` does not affect its parent.
The loader exports `CORPLINK_PRIVATE_DIR` for hooks that need to read bundle files.
When no private image directory exists, startup retains the normal behavior.

`runtime.env` is trusted shell code, not a general dotenv parser. Startup does not
use shell tracing. Hooks control their own output and should not print secrets.
This mechanism is part of the image, so it applies under both Docker and Apple
container.

## Start with the public example

`private-example/image/` mirrors the layout above and uses sample values. You
can copy it into `private/image/` with the submodule left uninitialized. The
copy prompts before replacing existing files.

```sh
mkdir -p private/image
cp -Ri private-example/image/. private/image/
chmod 0600 private/image/runtime.env
```

The example hook writes `PRIVATE_EXAMPLE_VALUE` from `runtime.env` to
`/run/corplink-private-example`. The example routing file contains commented
rules. Edit the copied files for your setup. Keep custom initialization scripts
under `private/image/init.d/` and make them executable. Removing a hook from an
already modified container does not undo files it created on an earlier start.

## 3proxy upstream routing

Add HTTP upstream routes under `private/image/rootfs/etc/3proxy/http-routes.cfg`.
The file is included before the default direct route. Use an `allow` rule
followed by its matching `parent` directive:

```text
allow * * example.com,*.example.com
parent 1000 http 192.0.2.10 3128
```

The HTTP routing file also applies to HTTPS CONNECT on port 8118. SOCKS5
on port 1080 keeps its direct routing.

## Build and verify

```sh
# Default: no private files; the submodule need not be initialized.
make build

# Explicitly include the private bundle.
make build INCLUDE_PRIVATE=1 IMAGE=corplink:private

# Equivalent direct Docker build with a local tag.
docker build --build-arg INCLUDE_PRIVATE=1 -t corplink:local .

# Build one platform into the local image store and run it.
# (On macOS, make build always builds arm64 with Apple container.)
make build INCLUDE_PRIVATE=1 IMAGE=corplink:private PLATFORMS=linux/amd64
make up COMPANY_CODE=your_company IMAGE=corplink:private
```

`make build` loads the result into the local Docker image store only when
`PLATFORMS` names a single platform; the default multi-platform build stays in
the Buildx cache.

`INCLUDE_PRIVATE` accepts `0` (default) or `1`. The Makefile passes this environment
variable as a Docker build argument and rejects the public `latest` tags for private
builds. For a direct `docker build`, pass the build argument and supply a separate
local tag with `-t`.
The default final stage does not inherit any layer that copies private files.

```sh
# Direct builds also exclude private files by default.
docker build -t corplink:local .
```

When enabled, only `private/image/` and the empty placeholder pass the
private-directory Docker ignore rules. Real values are file content, not Docker
build arguments.

Test loading in a disposable container without starting a VPN or exposing ports:

```sh
docker run --rm --network none --entrypoint /bin/sh corplink:local -ec '
  . /opt/Corplink/load_private.sh
  ls -la /opt/Corplink/private/image
'
```

This checks local configuration loading without connecting to a VPN.

Run `make test` to check default exclusion, explicit inclusion, context filtering, environment
loading, overlay permissions, hook order/repeated execution, empty configuration,
and failure before network setup. It uses disposable networkless containers and
fake private values, with the locally available `overvenus/corplink:latest` as
its default fixture (`PRIVATE_TEST_BASE_IMAGE` can select another runtime image).

Building does not change a running container. To apply the new image to the live
VPN later, recreate the container with its existing network, port and company
settings during a suitable maintenance window. Existing login/configuration data
in an old container is not automatically transferred to a new one by this feature.

## Image confidentiality

Private files are intentionally stored in image layers and build caches. Git and
Docker ignore rules do not encrypt those artifacts. Anyone able to obtain the
image can extract the bundle. Keep such images and caches private; do not push
them to public registries. Removing a file from a later layer does not erase it
from earlier layers. For secrets that must never persist in images, use runtime
mounts or a secret store instead of this bundle.

Docker's [build context documentation](https://docs.docker.com/build/concepts/context/)
explains context filtering, and its [build secret documentation](https://docs.docker.com/build/building/secrets/)
describes temporary build-time secrets, which serve a different purpose from
these deliberately persistent runtime files.
