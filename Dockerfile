ARG INCLUDE_PRIVATE=0

# Stage 1: Build linux/$TARGETARCH artifacts on the build platform.
FROM --platform=$BUILDPLATFORM golang:1.24 AS builder

ARG TARGETARCH
ARG CORPLINK_DEB_AMD64_URL="https://oss-s3.ifeilian.com/linux/FeiLian_Linux_v2.0.9_r615_97b98b.deb"
ARG CORPLINK_DEB_ARM64_URL="https://cdn.isealsuite.com/linux/FeiLian_Linux_arm64_v2.1.27_r2711_d2baf1.deb"

# Extract architecture-specific corplink-service from the official package.
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) deb_url="${CORPLINK_DEB_AMD64_URL}" ;; \
      arm64) deb_url="${CORPLINK_DEB_ARM64_URL}" ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    wget -q -O corplink.deb "${deb_url}"; \
    dpkg-deb -x ./corplink.deb /

WORKDIR /app

COPY go.mod go.sum ./
ENV GOPROXY=https://goproxy.cn
RUN go mod download

COPY main.go ./
COPY pkg ./pkg
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH} go build -o /out/corplink-headless .
COPY scripts/fetch_3proxy.sh /tmp/fetch_3proxy.sh
RUN sh /tmp/fetch_3proxy.sh "$TARGETARCH" /out/3proxy

FROM golang:1.24 AS proxy-libs
RUN set -eux; \
    mkdir -p /out; \
    for lib in libc.so.6 libssl.so.3 libcrypto.so.3 libpcre2-8.so.0; do \
        cp -L /lib/*-linux-gnu/"$lib" /out/; \
    done; \
    cp -L /lib/*-linux-gnu/ld-linux-*.so.* /out/loader

# Stage 2: Final image
FROM --platform=$TARGETPLATFORM ubuntu:20.04 AS runtime

ENV CONTAINER=1

RUN mkdir -p /opt/Corplink

# Install 3proxy and its isolated runtime libraries
COPY --from=builder /out/3proxy /opt/3proxy/3proxy
COPY --from=proxy-libs /out/ /opt/3proxy/lib/
# Install corplink-headless
COPY --from=builder /out/corplink-headless /opt/Corplink/
# Install corplink-service
COPY --from=builder /opt/Corplink/corplink-service /opt/Corplink/
# Install services
COPY ./scripts/install_service.sh ./scripts/3proxy.cfg ./scripts/3proxy-launch.sh /opt/Corplink/
RUN bash /opt/Corplink/install_service.sh  && rm /opt/Corplink/install_service.sh
COPY ./scripts/startup.sh /
COPY ./scripts/load_private.sh /opt/Corplink/load_private.sh
RUN mkdir -p /opt/Corplink/private && chmod 0700 /opt/Corplink/private

WORKDIR /opt/Corplink
USER root

ENV COMPANY_CODE=""

ENTRYPOINT ["/startup.sh"]

# Optional private bundle: the default branch never copies private files.
FROM runtime AS private-0

FROM runtime AS private-1
# Only private/image and the empty placeholder pass .dockerignore.
COPY private/ /opt/Corplink/private/
RUN chmod 0700 /opt/Corplink/private

FROM private-${INCLUDE_PRIVATE} AS final
