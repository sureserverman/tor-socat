# --- bridge-eval builder ---------------------------------------------------
# Cross-compiles the obfs4 bridge evaluator for the target arch. Pure-Go,
# CGO-free, no module deps, so it builds for amd64 / armv7 / arm64 / riscv64
# from any BUILDPLATFORM. GOTOOLCHAIN=local + GOPROXY=off keep it hermetic.
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS bridge-eval-build
ARG TARGETARCH
ARG TARGETVARIANT
ENV CGO_ENABLED=0 GOOS=linux GOTOOLCHAIN=local GOPROXY=off
WORKDIR /src
COPY bridge-eval/go.mod bridge-eval/*.go ./
RUN GOARCH="$TARGETARCH" GOARM="${TARGETVARIANT#v}" \
    go build -trimpath -ldflags='-s -w' -o /out/bridge-eval .

# --- lyrebird builder ------------------------------------------------------
# Cross-compiles lyrebird from the Tor Project GitLab tag. Alpine 3.24, 3.25
# and edge still ship 0.8.1-r7, whose Go 1.26.9 build carries HIGH/CRITICAL
# findings (pion/dtls v3.0.4 and others). 0.10.2 updates those modules.
# The source is pinned to the tag and the commit it must resolve to.
# GOTOOLCHAIN=local keeps the compile on this image's Go.
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine AS lyrebird-build
ARG TARGETOS
ARG TARGETARCH
ARG TARGETVARIANT
ARG LYREBIRD_VERSION=0.10.2
ARG LYREBIRD_COMMIT=0b5d00a0abb2ba558b242713be19a96b377a64fd
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
WORKDIR /src
RUN apk add --no-cache git ca-certificates \
    && git clone --depth 1 --branch "$LYREBIRD_VERSION" \
        https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/lyrebird.git . \
    && test "$(git rev-parse HEAD)" = "$LYREBIRD_COMMIT"
RUN mkdir -p /out \
    && GOOS="${TARGETOS:-linux}" GOARCH="$TARGETARCH" GOARM="${TARGETVARIANT#v}" \
    go build -trimpath -ldflags="-s -w -X main.lyrebirdVersion=${LYREBIRD_VERSION}" \
    -o /out/lyrebird ./cmd/lyrebird

FROM alpine:3.25.1

LABEL org.opencontainers.image.source="https://github.com/sureserverman/tor-socat"

SHELL ["/bin/sh", "-o", "pipefail", "-c"]

# HTTPS-only apk repositories
RUN echo "https://alpine.global.ssl.fastly.net/alpine/v$(cut -d . -f 1,2 < /etc/alpine-release)/main" > /etc/apk/repositories \
    && echo "https://alpine.global.ssl.fastly.net/alpine/v$(cut -d . -f 1,2 < /etc/alpine-release)/community" >> /etc/apk/repositories

ENV APP_USER=app
ENV APP_DIR="/$APP_USER"
ENV DATA_DIR="$APP_DIR/data"
ENV CONF_DIR="$APP_DIR/conf"

RUN apk add --no-cache ca-certificates

# App user and directories. tor's DataDirectory lives under $DATA_DIR so the
# unprivileged app user owns it.
RUN adduser -s /bin/true -u 1000 -D -h $APP_DIR $APP_USER \
    && mkdir "$DATA_DIR" "$CONF_DIR" "$DATA_DIR/tor" \
    && chown -R "$APP_USER" "$APP_DIR" "$CONF_DIR" "$DATA_DIR" \
    && chmod 700 "$APP_DIR" "$DATA_DIR" "$CONF_DIR"

# Hardening (mirrors ironpeakservices/iron-alpine)
RUN rm -fr /var/spool/cron /etc/crontabs /etc/periodic \
    && find /sbin /usr/sbin ! -type d -a ! -name apk -a ! -name ln -delete \
    && find / -xdev -type d -perm +0002 -exec chmod o-w {} + \
    && find / -xdev -type f -perm +0002 -exec chmod o-w {} + \
    && chmod 1777 /tmp/ && chown $APP_USER:root /tmp/ \
    && sed -i -r "/^($APP_USER|root|nobody)/!d" /etc/group \
    && sed -i -r "/^($APP_USER|root|nobody)/!d" /etc/passwd \
    && sed -i -r 's#^(.*):[^:]*$#\1:/sbin/nologin#' /etc/passwd \
    && { while IFS=: read -r username _; do passwd -l "$username"; done < /etc/passwd || true; } \
    && find /bin /etc /lib /sbin /usr -xdev -type f -regex '.*-$' -exec rm -f {} + \
    && find /bin /etc /lib /sbin /usr -xdev -type d -exec chown root:root {} \; -exec chmod 0755 {} \; \
    && find /bin /etc /lib /sbin /usr -xdev -type f -a \( -perm +4000 -o -perm +2000 \) -delete \
    && find /bin /etc /lib /sbin /usr -xdev \( \
         -iname hexdump -o -iname chgrp -o -iname ln -o -iname od -o \
         -iname strings -o -iname su -o -iname sudo \) -delete \
    && rm -fr /etc/init.d /lib/rc /etc/conf.d /etc/inittab /etc/runlevels /etc/rc.conf /etc/logrotate.d \
    && rm -fr /etc/sysctl* /etc/modprobe.d /etc/modules /etc/mdev.conf /etc/acpi \
    && rm -fr /root \
    && rm -f /etc/fstab \
    && find /bin /etc /lib /sbin /usr -xdev -type l -exec test ! -e {} \; -delete

COPY --chown=app:app --chmod=500 post-install.sh $APP_DIR/

WORKDIR $APP_DIR

# --- Application layer ---
# socat needs CAP_NET_BIND_SERVICE to bind port 853. libcap is installed as a
# named virtual package — `apk del .setcap-deps` then removes it ONLY if no
# other installed package (e.g. tor) depends on libcap; otherwise it stays.
# Plain `apk del libcap` would fail with reverse-dep rejection.
RUN apk -U --no-cache upgrade \
    && apk add --no-cache tor socat bind-tools tini \
    && apk add --no-cache --virtual .setcap-deps libcap \
    && setcap 'cap_net_bind_service=+ep' "$(readlink -f /usr/bin/socat)" \
    && getcap "$(readlink -f /usr/bin/socat)" | grep -q cap_net_bind_service \
    && apk del .setcap-deps

COPY --chown=root:root torrc /etc/tor/
COPY --chown=root:root --chmod=755 start.sh /bin/
COPY --chown=root:root --chmod=755 route-probe.sh /usr/local/bin/nice-dns-route-probe
COPY --from=bridge-eval-build --chown=root:root --chmod=755 /out/bridge-eval /bin/bridge-eval
COPY --from=lyrebird-build --chown=root:root --chmod=755 /out/lyrebird /usr/bin/lyrebird

# Healthy only when an authenticated DNS response comes back through the
# legacy listener: nice-dns-route-probe verifies the certificate chain and the
# name the consumer authenticates, and reads the response code (NXDOMAIN is
# working transport; SERVFAIL, REFUSED or no response is not). A deployment
# that selects another route sets NICE_DNS_HEALTH_PORT and
# NICE_DNS_HEALTH_TLS_NAME to that route's port and name.
HEALTHCHECK CMD nice-dns-route-probe "${NICE_DNS_HEALTH_PORT:-853}" "${NICE_DNS_HEALTH_TLS_NAME:-tor.cloudflare-dns.com}" >/dev/null || exit 1

# The transport interface this image implements (nice-dns ARCH-04/ARCH-05):
# route=port pairs, the verifying probe, and the acknowledged restart
# contract ($DATA_DIR/control). Consumers check these before activating a
# route; the legacy :853 listener stays for older consumers.
LABEL org.nice-dns.transport.interface="nice-dns-transport/2" \
      org.nice-dns.transport.routes="cloudflare-onion=18531 cloudflare-exit=18532 quad9-exit=18533 cloudflare-legacy=853" \
      org.nice-dns.transport.probe="/usr/local/bin/nice-dns-route-probe" \
      org.nice-dns.transport.restart="control-dir-ack"

# Remove apk and lock down app directory
RUN $APP_DIR/post-install.sh

USER app

ENTRYPOINT ["tini", "--"]
CMD ["/bin/start.sh"]
