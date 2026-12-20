.DEFAULT_GOAL := build
managed_label := io.github.overvenus.corplink-headless.managed=true
runtime_command := . ./scripts/runtime-command.sh

configured_targets := install upgrade build start stop restart status show-vpn-err shell destroy uninstall
.PHONY: clean test $(configured_targets)

# clean discovers local engines independently of project configuration.
clean:
	@sh ./scripts/clean.sh "$(managed_label)"

test:
	@set -e; $(runtime_command); \
	mise exec -- golangci-lint fmt --diff; \
	mise exec -- golangci-lint run --timeout=5m; \
	for test_script in $(wildcard tests/*.sh); do \
		run_runtime bash "$$test_script"; \
	done

ifeq ($(CORPLINK_CONFIGURED),1)
RUNTIME ?= auto
GOPROXY ?= direct
MFA_METHOD ?= otp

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
# The container starts with a plain resolver because startup.sh redirects
# physical-interface DNS to the internal DoT proxy before services run.
dot_dns_server := 223.5.5.5
company_code := $(strip $(COMPANY_CODE))
build_goproxy := $(or $(strip $(GOPROXY)),direct)
export IMAGE container_name DEVICE_HOSTNAME PROXY_BIND proxy_port company_code MFA_METHOD build_goproxy

publish := -p "$$PROXY_BIND:$$proxy_port:8888"
container_args = --name "$$container_name" $(run_args) $(publish) \
	--label "$(managed_label)" -e MFA_METHOD="$$MFA_METHOD" -e COMPANY_CODE="$$company_code" "$$IMAGE"

ifeq ($(runtime),docker)
container_name := $(CONTAINER_NAME)
run_args := --hostname "$$DEVICE_HOSTNAME" --dns "$(dot_dns_server)" --restart=always --device /dev/net/tun --cap-add NET_ADMIN --shm-size 512m
ensure_runtime = run_runtime docker info >/dev/null 2>&1 || { echo 'A Docker CLI and a running Docker engine are required.' >&2; exit 1; }
else ifeq ($(runtime),container)
# Apple container derives the guest hostname from the first label of its ID.
ifneq ($(filter start stop restart status show-vpn-err shell destroy,$(MAKECMDGOALS)),)
ifneq ($(findstring .,$(DEVICE_HOSTNAME)),)
$(error With Apple container DEVICE_HOSTNAME must be a short hostname without dots)
endif
endif
container_name := $(DEVICE_HOSTNAME).$(CONTAINER_NAME)
# NET_RAW is not a default capability here; startup.sh's iptables NAT rule needs it.
run_args := --dns "$(dot_dns_server)" --cap-add NET_ADMIN --cap-add NET_RAW
ensure_runtime = command -v container >/dev/null 2>&1 || { echo 'Apple container is required. See Apple container on macOS in README.md for Homebrew setup.' >&2; exit 1; }; \
	run_runtime container system status >/dev/null 2>&1 || { echo 'Apple container services are unavailable. Run brew services restart container and try again.' >&2; exit 1; }
else
$(error RUNTIME must be auto, docker, or container)
endif

local_resources := sh ./scripts/managed-resources.sh
resource_args = "$(runtime)" "$$container_name" "$(managed_label)"
ensure_company_code = [ "$(origin COMPANY_CODE)" = environment ] && [ -n "$$company_code" ] || { echo 'Set COMPANY_CODE in config.env so it can be used on subsequent starts.' >&2; exit 1; }

build:
	@$(runtime_command); $(ensure_runtime)
	@$(local_resources) build $(resource_args) "$$IMAGE"

install:
	@sh ./scripts/install-runtime.sh "$(runtime)"

upgrade:
	@sh ./scripts/upgrade-runtime.sh "$(runtime)"

# Only creation needs a terminal to complete Feilian login.
start restart:
	@$(ensure_company_code)
	@$(runtime_command); $(ensure_runtime)
	@$(local_resources) $@ $(resource_args) "$$IMAGE" $(container_args)

stop:
	@$(local_resources) stop $(resource_args)

status:
	@$(runtime_command); run_runtime $(runtime) exec "$$container_name" supervisorctl status

show-vpn-err:
	@$(runtime_command); run_runtime $(runtime) exec "$$container_name" tail -n 100 /var/log/corplink-headless/stderr.log

shell:
	@$(runtime_command); run_runtime $(runtime) exec -it "$$container_name" bash

destroy:
	@$(local_resources) destroy $(resource_args)

uninstall: clean
	@$(local_resources) uninstall "$(runtime)" "$(managed_label)"

else
config_mode := $(if $(filter-out build clean test,$(or $(MAKECMDGOALS),build)),setup,build)

.PHONY: config

# Only the parser reads config.env. Pass validated settings to Make as data.
config:
	@sh ./scripts/check-config.sh "$(config_mode)" "$(origin RUNTIME)"

$(configured_targets):
	@sh ./scripts/check-config.sh "$(config_mode)" "$(origin RUNTIME)" $(MAKE) --no-print-directory CORPLINK_CONFIGURED=1 $@
endif
