# Stage 1: Build linux/$TARGETARCH artifacts on the build platform.
FROM --platform=$BUILDPLATFORM golang:1.27.4 AS builder

ARG TARGETARCH
ARG CORPLINK_DEB_AMD64_URL="https://cdn.isealsuite.com/linux/FeiLian_Linux_amd64_v3.3.20_r9329_b71b3c.deb"
ARG CORPLINK_DEB_ARM64_URL="https://cdn.isealsuite.com/linux/FeiLian_Linux_arm64_v3.3.20_r9329_8454b8.deb"

# Extract architecture-specific corplink-service from the official package.
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) deb_url="${CORPLINK_DEB_AMD64_URL}"; \
             checksum=bf73da26b0ac15e0d7275459af9777aa4a52f8b46ce0b8aee4fe1fb8e31cb278 ;; \
      arm64) deb_url="${CORPLINK_DEB_ARM64_URL}"; \
             checksum=790e0d24dd69b4e586e80dbbf74012a68fb6e3daedb0f28791b48374f03c2c52 ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    wget --no-verbose --timeout=30 --tries=3 -O corplink.deb "${deb_url}"; \
    printf '%s  corplink.deb\n' "$checksum" | sha256sum -c -; \
    dpkg-deb -x corplink.deb /tmp/feilian; \
    install -D -m 0755 /tmp/feilian/opt/apps/com.volcengine.feilian/files/corplink-service /out/corplink-service; \
    rm -rf /tmp/feilian corplink.deb

WORKDIR /app

COPY go.mod go.sum ./
ARG GOPROXY=direct
RUN go mod download

COPY main.go ./
COPY pkg ./pkg
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH} go build -o /out/corplink-headless .
COPY scripts/fetch_3proxy.sh /tmp/fetch_3proxy.sh
RUN sh /tmp/fetch_3proxy.sh "$TARGETARCH" /out/3proxy

# Stage 2: Final image
FROM --platform=$TARGETPLATFORM ubuntu:24.04 AS runtime

ENV CONTAINER=1

# Feilian itself references /sbin/ifconfig, even though fixroute uses iproute2.
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        supervisor iptables iproute2 jq net-tools iputils-ping ca-certificates \
        libssl3t64 libpcre2-8-0 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /etc/3proxy /var/log/corplink-headless /var/log/corplink /var/log/fixroute

COPY --from=builder /out/3proxy /opt/3proxy/3proxy
COPY --from=builder /out/corplink-headless /out/corplink-service /opt/Corplink/
COPY --chmod=644 scripts/3proxy.cfg /etc/3proxy/3proxy.cfg
COPY --chmod=644 scripts/supervisord.conf /etc/supervisor/conf.d/corplink.conf
COPY --chmod=755 scripts/fixroute.sh scripts/wait-for-dns.sh /usr/local/bin/
COPY --chmod=755 scripts/startup.sh /

WORKDIR /opt/Corplink
USER root

ENV COMPANY_CODE=""

ENTRYPOINT ["/startup.sh"]
