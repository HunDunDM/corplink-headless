RUNTIME ?= auto
GOPROXY ?= direct
-include config.env

runtime := $(strip $(RUNTIME))
ifeq ($(runtime),auto)
runtime := $(if $(filter Darwin,$(shell uname -s)),container,docker)
endif

IMAGE ?= corplink-headless:local
CONTAINER_NAME ?= corplink-headless
resource_label_prefix := io.github.overvenus.corplink-headless
managed_label := $(resource_label_prefix).managed=true
FORCE ?= 0
# corplink-service derives part of its device ID from the hostname; keep it
# stable across recreations so the company server sees the same device.
DEVICE_HOSTNAME ?= ubuntu
# Host address of the mixed proxy.
PROXY_BIND ?= 127.0.0.1
proxy_port := $(or $(strip $(PROXY_PORT)),8888)
company_code := $(strip $(COMPANY_CODE))
build_goproxy := $(or $(strip $(GOPROXY)),direct)
export DEVICE_HOSTNAME PROXY_BIND proxy_port company_code build_goproxy

publish := -p "$$PROXY_BIND:$$proxy_port:8888"
container_args = --name "$(container_name)" $(run_args) $(publish) \
	--label "$(managed_label)" -e COMPANY_CODE="$$company_code" "$(IMAGE)"

ifeq ($(runtime),docker)
container_name := $(CONTAINER_NAME)
run_args := --hostname "$(DEVICE_HOSTNAME)" --restart=always --device /dev/net/tun --cap-add NET_ADMIN --shm-size 512m
install_runtime = docker info >/dev/null 2>&1 || { echo 'A Docker CLI and a running Docker engine are required.' >&2; exit 1; }
ensure_runtime = $(install_runtime)
build_cmd := docker build
else ifeq ($(runtime),container)
# Apple container derives the guest hostname from the first label of its ID.
ifneq ($(findstring .,$(DEVICE_HOSTNAME)),)
$(error With Apple container DEVICE_HOSTNAME must be a short hostname without dots)
endif
container_name := $(DEVICE_HOSTNAME).$(CONTAINER_NAME)
# NET_RAW is not a default capability here; startup.sh's iptables NAT rule needs it.
run_args := --cap-add NET_ADMIN --cap-add NET_RAW
install_runtime = sh ./scripts/install-container.sh "$(FORCE)"
ensure_runtime = if ! command -v container >/dev/null 2>&1; then $(install_runtime) || exit $$?; fi; \
	container system status >/dev/null 2>&1 || { echo 'Apple container services are unavailable. Run container system start and try again.' >&2; exit 1; }
build_cmd := container build --arch arm64
else
$(error RUNTIME must be auto, docker, or container)
endif

.PHONY: build install test check-config start stop logs status shell destroy uninstall

build_image = $(build_cmd) --build-arg GOPROXY="$$build_goproxy" --label "$(managed_label)" \
	--label "$(resource_label_prefix).image-ref=$(IMAGE)" -t "$(IMAGE)" .
local_resources := sh ./scripts/local-resources.sh
resource_args = "$(runtime)" "$(container_name)" "$(managed_label)" "$(IMAGE)"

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
		echo 'Created config.env from config.env.example. Set COMPANY_CODE in config.env and run make start again.' >&2; \
		exit 1; \
	fi
	@if [ "$(origin COMPANY_CODE)" != file ] || [ -z "$$company_code" ] || [ "$$company_code" = example ]; then \
		echo 'Set COMPANY_CODE in config.env to your company code.' >&2; \
		exit 1; \
	fi

# Create a container or start the existing one with its login state.
start: check-config
	@$(ensure_runtime)
	@if ! $(runtime) image inspect "$(IMAGE)" >/dev/null 2>&1; then \
		$(build_image); \
	fi
	$(local_resources) start $(resource_args) $(container_args)

stop:
	$(local_resources) stop $(resource_args)

# Watch login progress and the QR code.
logs:
	$(runtime) exec -it "$(container_name)" less -rf +F /var/log/corplink-headless/stdout.log

status:
	$(runtime) exec "$(container_name)" supervisorctl status

shell:
	$(runtime) exec -it "$(container_name)" bash

destroy:
	$(local_resources) destroy $(resource_args)

uninstall:
	$(local_resources) uninstall $(resource_args)
