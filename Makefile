# Container runtime: Docker on Linux, Apple container on macOS.
RUNTIME ?= $(if $(filter Darwin,$(shell uname -s)),container,docker)
DOCKERHUB_IMAGE := overvenus/corplink
IMAGE ?= $(DOCKERHUB_IMAGE):latest
# corplink-service derives part of its device ID from the hostname; keep it
# stable across recreations so the company server sees the same device.
DEVICE_HOSTNAME ?= ubuntu
# Host address the HTTP (8888) and SOCKS5 (1088) proxies are published on.
PROXY_BIND ?= 127.0.0.1
# docker buildx platforms. A single platform is also loaded into the local
# image store, so `make up` can run it.
PLATFORMS ?= linux/amd64,linux/arm64

comma := ,
publish := -p $(PROXY_BIND):8888:8118 -p $(PROXY_BIND):1088:1080

ifeq ($(RUNTIME),docker)
CONTAINER_NAME ?= corplink
run_args := --hostname "$(DEVICE_HOSTNAME)" --device /dev/net/tun --cap-add NET_ADMIN --shm-size 512m
system_start :=
remove := docker rm --force
build_cmd = docker buildx build --platform $(PLATFORMS) $(if $(findstring $(comma),$(PLATFORMS)),,--load)
else ifeq ($(RUNTIME),container)
# Apple container has no --hostname: the container name is the hostname.
CONTAINER_NAME ?= $(DEVICE_HOSTNAME)
ifneq ($(CONTAINER_NAME),$(DEVICE_HOSTNAME))
$(error With Apple container the name is the hostname; set DEVICE_HOSTNAME instead of CONTAINER_NAME)
endif
# NET_RAW is not a default capability here; startup.sh's iptables NAT rule needs it.
run_args := --cap-add NET_ADMIN --cap-add NET_RAW
system_start := container system start
remove := container delete --force
build_cmd = container build --arch arm64
else
$(error RUNTIME must be docker or container)
endif

.PHONY: build test up start stop logs status shell destroy

build:
	$(build_cmd) -t "$(IMAGE)" .

test:
	@set -e; \
	for test_script in $(wildcard tests/*.sh); do \
		printf 'Running %s\n' "$$test_script"; \
		bash "$$test_script"; \
	done

# Create and start the container: make up COMPANY_CODE=your_company
up:
	@[ -n "$(COMPANY_CODE)" ] || (echo "COMPANY_CODE is required" >&2; exit 1)
	$(system_start)
	$(RUNTIME) run -d --name "$(CONTAINER_NAME)" $(run_args) $(publish) \
		-e COMPANY_CODE="$(COMPANY_CODE)" "$(IMAGE)"

# Start a stopped container again; its login state is kept.
start:
	$(system_start)
	$(RUNTIME) start "$(CONTAINER_NAME)"

stop:
	$(RUNTIME) stop "$(CONTAINER_NAME)"

# Watch login progress and the QR code.
logs:
	$(RUNTIME) exec -it "$(CONTAINER_NAME)" less -rf +F /var/log/corplink-headless/stdout.log

status:
	$(RUNTIME) exec "$(CONTAINER_NAME)" supervisorctl status

shell:
	$(RUNTIME) exec -it "$(CONTAINER_NAME)" bash

# Remove the container and its login state.
destroy:
	$(remove) "$(CONTAINER_NAME)"
