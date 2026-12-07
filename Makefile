RUNTIME ?= auto
GOPROXY ?= direct
-include config.env

runtime := $(strip $(RUNTIME))
ifeq ($(runtime),auto)
runtime := $(if $(filter Darwin,$(shell uname -s)),container,docker)
endif

IMAGE ?= corplink-headless:local
managed_label := io.github.overvenus.corplink-headless.managed=true
# corplink-service derives part of its device ID from the hostname; keep it
# stable across recreations so the company server sees the same device.
DEVICE_HOSTNAME ?= ubuntu
# Host address of the mixed proxy.
PROXY_BIND ?= 127.0.0.1
proxy_port := $(or $(strip $(PROXY_PORT)),8888)
company_code := $(strip $(COMPANY_CODE))
build_goproxy := $(or $(strip $(GOPROXY)),direct)
export PROXY_BIND proxy_port company_code build_goproxy

publish := -p "$$PROXY_BIND:$$proxy_port:8888"
container_args = --name "$(CONTAINER_NAME)" $(run_args) $(publish) \
	--label "$(managed_label)" -e COMPANY_CODE="$$company_code" "$(IMAGE)"

ifeq ($(runtime),docker)
CONTAINER_NAME ?= corplink
run_args := --hostname "$(DEVICE_HOSTNAME)" --restart=always --device /dev/net/tun --cap-add NET_ADMIN --shm-size 512m
install_runtime = docker info >/dev/null 2>&1 || { echo 'A Docker CLI and a running Docker engine are required.' >&2; exit 1; }
ensure_runtime = $(install_runtime)
build_cmd := docker build
create_and_start = docker run -d $(container_args)
system_start :=
remove := docker rm --force
else ifeq ($(runtime),container)
# Apple container has no --hostname: the container name is the hostname.
CONTAINER_NAME ?= $(DEVICE_HOSTNAME)
ifneq ($(CONTAINER_NAME),$(DEVICE_HOSTNAME))
$(error With Apple container the name is the hostname; set DEVICE_HOSTNAME instead of CONTAINER_NAME)
endif
# NET_RAW is not a default capability here; startup.sh's iptables NAT rule needs it.
run_args := --cap-add NET_ADMIN --cap-add NET_RAW
install_runtime := sh ./scripts/install-container.sh
ensure_runtime = if ! command -v container >/dev/null 2>&1; then $(install_runtime) || exit $$?; fi; \
	container system status >/dev/null 2>&1 || { echo 'Apple container services are unavailable. Run container system start and try again.' >&2; exit 1; }
build_cmd := container build --arch arm64
create_and_start = container create $(container_args) && container start "$(CONTAINER_NAME)"
system_start := container system start
remove := container delete --force
else
$(error RUNTIME must be auto, docker, or container)
endif

.PHONY: build install test check-config up start stop logs status shell destroy

build_image = $(build_cmd) --build-arg GOPROXY="$$build_goproxy" --label "$(managed_label)" -t "$(IMAGE)" .

build:
	@$(ensure_runtime)
	$(build_image)

install:
	@$(install_runtime)

test:
	@set -e; \
	for test_script in $(wildcard tests/*.sh); do \
		printf 'Running %s\n' "$$test_script"; \
		bash "$$test_script"; \
	done

check-config:
	@if [ ! -f config.env ]; then \
		cp -n config.env.example config.env || exit 1; \
		echo 'Created config.env from config.env.example. Set COMPANY_CODE in config.env and run make up again.' >&2; \
		exit 1; \
	fi
	@if [ "$(origin COMPANY_CODE)" != file ] || [ -z "$$company_code" ] || [ "$$company_code" = example ]; then \
		echo 'Set COMPANY_CODE in config.env to your company code.' >&2; \
		exit 1; \
	fi

# Create and start the container using config.env.
up: check-config
	@$(ensure_runtime)
	@if ! $(runtime) image inspect "$(IMAGE)" >/dev/null 2>&1; then \
		$(build_image); \
	fi
	$(create_and_start)

# Start a stopped container again; its login state is kept.
start:
	$(system_start)
	$(runtime) start "$(CONTAINER_NAME)"

stop:
	$(runtime) stop "$(CONTAINER_NAME)"

# Watch login progress and the QR code.
logs:
	$(runtime) exec -it "$(CONTAINER_NAME)" less -rf +F /var/log/corplink-headless/stdout.log

status:
	$(runtime) exec "$(CONTAINER_NAME)" supervisorctl status

shell:
	$(runtime) exec -it "$(CONTAINER_NAME)" bash

# Remove the container and its login state.
destroy:
	$(remove) "$(CONTAINER_NAME)"
