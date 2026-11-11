INCLUDE_PRIVATE ?= 0

build:
	@case "$(INCLUDE_PRIVATE)" in 0|1) ;; *) echo 'INCLUDE_PRIVATE must be 0 or 1' >&2; exit 1 ;; esac
	docker buildx build --platform linux/amd64,linux/arm64 --build-arg INCLUDE_PRIVATE=$(INCLUDE_PRIVATE) -t overvenus/corplink:latest .

.PHONY: test
test:
	@set -e; \
	for test_script in $(wildcard tests/*.sh private/tests/*.sh); do \
		printf 'Running %s\n' "$$test_script"; \
		bash "$$test_script"; \
	done

LIMA_TEMPLATE := github:overvenus/corplink-headless/lima/corplink-headless
LIMA_INSTANCE ?= corplink-headless

macos-up:
	@[ -n "$(COMPANY_CODE)" ] || (echo "COMPANY_CODE is required" >&2; exit 1)
	limactl start --name="$(LIMA_INSTANCE)" --set '.param.COMPANY_CODE="$(COMPANY_CODE)"' $(LIMA_TEMPLATE)

macos-logs:
	LIMA_WORKDIR=/ limactl shell "$(LIMA_INSTANCE)" sudo less -rf +F /var/log/corplink-headless/stdout.log

macos-status:
	LIMA_WORKDIR=/ limactl shell "$(LIMA_INSTANCE)" sudo systemctl --no-pager status corplink-headless.service

macos-down:
	limactl stop "$(LIMA_INSTANCE)"

macos-shell:
	LIMA_WORKDIR=/ limactl shell "$(LIMA_INSTANCE)"

macos-destroy:
	limactl delete --force "$(LIMA_INSTANCE)"
