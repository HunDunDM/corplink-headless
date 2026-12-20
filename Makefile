.DEFAULT_GOAL := build
resource_label_prefix := io.github.overvenus.corplink-headless
managed_label := $(resource_label_prefix).managed=true
runtime_command := . ./scripts/runtime-command.sh

.PHONY: clean test

# clean discovers local engines independently of project configuration.
clean:
	@sh ./scripts/clean.sh "$(managed_label)"

test:
	@set -e; $(runtime_command); \
	for test_script in $(wildcard tests/*.sh); do \
		run_runtime bash "$$test_script"; \
	done

ifeq ($(CORPLINK_CONFIGURED),1)
RUNTIME ?= auto
GOPROXY ?= direct

runtime := $(strip $(RUNTIME))
ifeq ($(runtime),auto)
runtime := $(if $(filter Darwin,$(shell uname -s)),container,docker)
endif

IMAGE ?= corplink-headless:local
CONTAINER_NAME ?= corplink-headless
# corplink-service derives part of its device ID from the hostname; keep it
# stable across recreations so the company server sees the same device.
DEVICE_HOSTNAME ?= ubuntu
# Host address of the mixed proxy.
PROXY_BIND ?= 127.0.0.1
proxy_port := $(or $(strip $(PROXY_PORT)),8888)
company_code := $(strip $(COMPANY_CODE))
build_goproxy := $(or $(strip $(GOPROXY)),direct)
export IMAGE container_name DEVICE_HOSTNAME PROXY_BIND proxy_port company_code build_goproxy

publish := -p "$$PROXY_BIND:$$proxy_port:8888"
container_args = --name "$$container_name" $(run_args) $(publish) \
	--label "$(managed_label)" -e COMPANY_CODE="$$company_code" "$$IMAGE"

ifeq ($(runtime),docker)
container_name := $(CONTAINER_NAME)
run_args := --hostname "$$DEVICE_HOSTNAME" --restart=always --device /dev/net/tun --cap-add NET_ADMIN --shm-size 512m
ensure_runtime = run_runtime docker info >/dev/null 2>&1 || { echo 'A Docker CLI and a running Docker engine are required.' >&2; exit 1; }
build_cmd := docker build
else ifeq ($(runtime),container)
# Apple container derives the guest hostname from the first label of its ID.
ifneq ($(filter start stop restart status shell destroy,$(MAKECMDGOALS)),)
ifneq ($(findstring .,$(DEVICE_HOSTNAME)),)
$(error With Apple container DEVICE_HOSTNAME must be a short hostname without dots)
endif
endif
container_name := $(DEVICE_HOSTNAME).$(CONTAINER_NAME)
# NET_RAW is not a default capability here; startup.sh's iptables NAT rule needs it.
run_args := --cap-add NET_ADMIN --cap-add NET_RAW
ensure_runtime = command -v container >/dev/null 2>&1 || { echo 'Apple container is required. See Apple container on macOS in README.md for Homebrew setup.' >&2; exit 1; }; \
	run_runtime container system status >/dev/null 2>&1 || { echo 'Apple container services are unavailable. Run brew services restart container and try again.' >&2; exit 1; }
build_cmd := container build --arch arm64
else
$(error RUNTIME must be auto, docker, or container)
endif

.PHONY: install upgrade build start stop restart status shell destroy uninstall

build_image = run_runtime $(build_cmd) --build-arg GOPROXY="$$build_goproxy" --label "$(managed_label)" \
	--label "$(resource_label_prefix).image-ref=$$IMAGE" -t "$$IMAGE" .
local_resources := sh ./scripts/local-resources.sh
resource_args = "$(runtime)" "$$container_name" "$(managed_label)" "$$IMAGE"
ensure_terminal = [ -t 0 ] && [ -t 1 ] || { echo 'Run make $@ from an interactive terminal.' >&2; exit 1; }
ensure_company_code = [ "$(origin COMPANY_CODE)" = environment ] && [ -n "$$company_code" ] || { echo 'Set COMPANY_CODE in config.env so it can be used on subsequent starts.' >&2; exit 1; }

build:
	@$(runtime_command); $(ensure_runtime)
	@$(runtime_command); $(build_image)

install:
	@sh ./scripts/install-runtime.sh "$(runtime)"

upgrade:
	@sh ./scripts/upgrade-runtime.sh "$(runtime)"

# Start the container and follow its login until the VPN is connected.
start:
	@$(ensure_terminal)
	@$(ensure_company_code)
	@$(runtime_command); $(ensure_runtime)
	@$(runtime_command); build_status=0; \
	if ! run_runtime $(runtime) image inspect "$$IMAGE" >/dev/null 2>&1; then \
		$(build_image) || build_status=$$?; \
	fi; \
	if [ "$(runtime)" = container ]; then \
		running="$$(run_runtime container list --quiet)" || exit 1; \
		if printf '%s\n' "$$running" | grep -Fxq buildkit; then \
			run_runtime container builder stop || exit 1; \
		fi; \
	fi; \
	exit "$$build_status"
	@$(local_resources) start $(resource_args) $(container_args)
	@$(runtime_command); run_runtime $(runtime) exec -it "$$container_name" /opt/Corplink/corplink-headless -wait-for-vpn

stop:
	@$(local_resources) stop $(resource_args)

restart:
	@$(ensure_terminal)
	@$(ensure_company_code)
	@$(MAKE) stop
	@$(MAKE) start

status:
	@$(runtime_command); run_runtime $(runtime) exec "$$container_name" supervisorctl status

shell:
	@$(runtime_command); run_runtime $(runtime) exec -it "$$container_name" bash

destroy:
	@$(local_resources) destroy $(resource_args)

uninstall: clean
	@$(local_resources) uninstall "$(runtime)" "$(managed_label)"

else
configured_targets := install upgrade build start stop restart status shell destroy uninstall
config_mode := $(if $(filter-out build clean test,$(or $(MAKECMDGOALS),build)),setup,build)

.PHONY: config $(configured_targets)

# Only the parser reads config.env. Pass validated settings to Make as data.
config:
	@sh ./scripts/check-config.sh "$(config_mode)" "$(origin RUNTIME)"

$(configured_targets):
	@sh ./scripts/check-config.sh "$(config_mode)" "$(origin RUNTIME)" $(MAKE) --no-print-directory CORPLINK_CONFIGURED=1 $@
endif
