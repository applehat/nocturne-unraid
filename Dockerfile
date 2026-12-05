# syntax=docker/dockerfile:1.7
#
# nocturne-unraid: the whole Nocturne stack (PostgreSQL 17, nocturne-api,
# nocturne-web and a Caddy router that reproduces upstream's YARP gateway) in
# one container, supervised by s6-overlay. Built on top of upstream's
# prebuilt images; nothing of Nocturne itself is rebuilt from source.

ARG NOCTURNE_VERSION=0.3.5
ARG S6_OVERLAY_VERSION=3.2.3.2
ARG PG_MAJOR=17

# ---------------------------------------------------------------------------
# Upstream images (pinned to the same release tag)
# ---------------------------------------------------------------------------
FROM ghcr.io/nightscout/nocturne/nocturne-web:${NOCTURNE_VERSION} AS upstream-web
FROM caddy:2 AS caddy

# ---------------------------------------------------------------------------
# Web runtime dependencies, reinstalled against glibc.
#
# Upstream's web image is node:24-alpine (musl), but the API image (our base)
# is Ubuntu (glibc) and ships a glibc-only native library, so the musl
# node_modules (e.g. @napi-rs/canvas) cannot be copied across. The built
# SvelteKit output is plain JS, so we copy that and reinstall only the
# production dependencies from upstream's own lockfile here, with the exact
# pnpm upstream used, at the same paths they will have in the final image.
# ---------------------------------------------------------------------------
FROM node:24-trixie-slim AS web
# Install exactly the pnpm version upstream's web image was built with.
COPY --from=upstream-web /usr/local/lib/node_modules/pnpm/package.json /tmp/pnpm-package.json
RUN npm install -g "pnpm@$(node -p "require('/tmp/pnpm-package.json').version")" && pnpm --version
WORKDIR /opt/nocturne-web
COPY --from=upstream-web /app/package.json /app/pnpm-lock.yaml /app/pnpm-workspace.yaml ./
COPY --from=upstream-web /app/patches ./patches
COPY --from=upstream-web /app/packages/app/package.json ./packages/app/package.json
COPY --from=upstream-web /app/packages/bridge/package.json ./packages/bridge/package.json
RUN pnpm install --prod --frozen-lockfile --filter '@nocturne/app...' --store-dir /usr/local/share/pnpm
COPY --from=upstream-web /app/packages/bridge/dist ./packages/bridge/dist
COPY --from=upstream-web /app/packages/app/build ./packages/app/build
COPY --from=upstream-web /app/packages/app/server.js /app/packages/app/server-origin-warning.js ./packages/app/
WORKDIR /opt/nocturne-web/packages/app
# Same smoke test upstream runs, now against the glibc install.
RUN node -e "import('zod'); import('@nocturne/bridge'); import('./server-origin-warning.js'); import('@napi-rs/canvas').then((c) => c.createCanvas(2, 2).toBuffer('image/png')); import('./build/report-image-worker/worker.mjs')"

# ---------------------------------------------------------------------------
# Final image: upstream API image (Ubuntu, .NET runtime, native alert engine)
# ---------------------------------------------------------------------------
FROM ghcr.io/nightscout/nocturne/nocturne-api:${NOCTURNE_VERSION}
ARG NOCTURNE_VERSION
ARG S6_OVERLAY_VERSION
ARG PG_MAJOR
ARG TARGETARCH
USER root

# PostgreSQL from PGDG (Ubuntu 26.04 itself only ships 18), plus small tools.
RUN set -eux; \
    export DEBIAN_FRONTEND=noninteractive; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl gnupg xz-utils tzdata openssl locales-all; \
    . /etc/os-release; \
    install -d /usr/share/postgresql-common/pgdg; \
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg; \
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg] https://apt.postgresql.org/pub/repos/apt ${VERSION_CODENAME}-pgdg main" > /etc/apt/sources.list.d/pgdg.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends postgresql-common; \
    sed -ri 's/#?create_main_cluster.*/create_main_cluster = false/' /etc/postgresql-common/createcluster.conf; \
    apt-get install -y --no-install-recommends postgresql-${PG_MAJOR} postgresql-client-${PG_MAJOR}; \
    apt-get purge -y gnupg; apt-get autoremove -y; \
    rm -rf /var/lib/apt/lists/*; \
    /usr/lib/postgresql/${PG_MAJOR}/bin/postgres --version

# s6-overlay
RUN set -eux; \
    case "${TARGETARCH:-amd64}" in amd64) S6_ARCH=x86_64 ;; arm64) S6_ARCH=aarch64 ;; *) echo "unsupported arch ${TARGETARCH}"; exit 1 ;; esac; \
    base="https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}"; \
    for f in s6-overlay-noarch.tar.xz "s6-overlay-${S6_ARCH}.tar.xz"; do \
      curl -fsSL -o "/tmp/$f" "$base/$f"; \
      curl -fsSL -o "/tmp/$f.sha256" "$base/$f.sha256"; \
      (cd /tmp && sha256sum -c "$f.sha256"); \
      tar -C / -Jxpf "/tmp/$f"; \
      rm -f "/tmp/$f" "/tmp/$f.sha256"; \
    done

# Node (glibc build of the same major upstream uses), web app, Caddy
COPY --from=web /usr/local/bin/node /usr/local/bin/node
COPY --from=web /usr/local/share/pnpm /usr/local/share/pnpm
COPY --from=web /opt/nocturne-web /opt/nocturne-web
COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy
COPY --from=upstream-web /entrypoint.sh /opt/nocturne-web/upstream-entrypoint.sh

COPY rootfs/ /
RUN chmod +x /usr/local/bin/nocturne-* \
    && find /etc/s6-overlay/s6-rc.d -name run -o -name up -o -name finish | xargs chmod +x \
    && node --version && caddy version

ENV NOCTURNE_VERSION=${NOCTURNE_VERSION} \
    PATH=/usr/lib/postgresql/${PG_MAJOR}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/command \
    PG_MAJOR=${PG_MAJOR} \
    PGDATA=/config/pgdata \
    NOCTURNE_PORT=8080 \
    TRUSTED_PROXIES=private_ranges \
    BASE_DOMAIN= \
    TZ=Etc/UTC \
    S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0 \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    S6_SERVICES_GRACETIME=45000 \
    S6_KILL_GRACETIME=5000 \
    S6_VERBOSITY=1 \
    ASPNETCORE_HTTP_PORTS= \
    HTTP_PORTS=

LABEL org.opencontainers.image.title="nocturne-unraid" \
      org.opencontainers.image.description="All-in-one Nocturne (Nightscout rewrite) container for Unraid: PostgreSQL, API, web and router in one image" \
      org.opencontainers.image.source="https://github.com/applehat/nocturne-unraid" \
      org.opencontainers.image.version="${NOCTURNE_VERSION}"

VOLUME ["/config"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=10s --start-period=10m --retries=5 CMD /usr/local/bin/nocturne-healthcheck
WORKDIR /
ENTRYPOINT ["/init"]
