# nocturne-unraid

[![build](https://github.com/applehat/nocturne-unraid/actions/workflows/build.yml/badge.svg)](https://github.com/applehat/nocturne-unraid/actions/workflows/build.yml)

[Nocturne](https://github.com/nightscout/nocturne), the modern rewrite of Nightscout, as a single container for Unraid.

Upstream ships Nocturne as a Docker Compose stack of six services. This image puts the whole stack in one container so it can be installed and managed like any other Unraid app from the Docker tab:

| Inside the container | What it is | Listens on |
|---|---|---|
| PostgreSQL 17 (PGDG) | the database, data in `/config/pgdata` | `127.0.0.1:5432` only |
| `nocturne-api` | upstream API image (.NET), used as the base image | `127.0.0.1:5001` |
| `nocturne-web` | upstream SvelteKit web app (with the Socket.IO bridge) | `:5173`, internal |
| Caddy | router that reproduces upstream's YARP gateway route table | **`:8080`**, the only published port |
| s6-overlay | supervisor: start order, restarts, graceful shutdown | |

Upstream's bundled Caddy TLS edge and Watchtower are left out. Your own reverse proxy handles HTTPS, and Unraid handles updates.

Image: `ghcr.io/applehat/nocturne-unraid` with tags `latest`, `<upstream version>` (e.g. `0.3.5`) and `<version>-<commit>`. Both amd64 and arm64 are published.

## How it works

**Built from upstream's own images.** The image uses the published `ghcr.io/nightscout/nocturne/nocturne-api:<version>` and `nocturne-web:<version>`, pinned to the same release tag. Nothing of Nocturne is recompiled.

- The API image (Ubuntu, glibc, with the native alert engine) is the base.
- The web image is Alpine (musl), so its `node_modules` can't be copied across. The build copies the compiled SvelteKit output and runs `pnpm install --prod --frozen-lockfile` from upstream's own lockfile, with the same pnpm version, on a glibc Node 24. Native add-ons such as `@napi-rs/canvas` are therefore built for glibc, and the build re-runs upstream's import smoke test to check them.

**Start order** (s6-rc dependencies, each step waits for the previous one to be *ready*):

1. `init-nocturne` creates `/config`, generates secrets on first run and runs `initdb` on first run.
2. `postgres` counts as ready when `pg_isready` succeeds.
3. `db-bootstrap` is the equivalent of upstream's `bootstrap-roles.sql` and runs on every start, so it is idempotent:
   - It creates or updates `nocturne_migrator`, `nocturne_app` and `nocturne_web` as `NOSUPERUSER NOBYPASSRLS`, applies their passwords and grants, and refuses to continue if any of them could bypass Row Level Security.
4. `nocturne-api` counts as ready when `/alive` answers. EF migrations run here on first start and on upgrades.
5. `nocturne-web`
6. `caddy` (router)

**Shutdown** happens in reverse order: router, web, API, then PostgreSQL.

- PostgreSQL gets SIGINT, its "fast" clean shutdown.
- The template sets `--stop-timeout=60` so Docker doesn't kill the container after its default 10 s.

**First run.** With an empty `/config`, these are generated and saved in `/config/secrets.env` (mode 600):

- `INSTANCE_KEY` (64 hex characters)
- `POSTGRES_PASSWORD`, `POSTGRES_MIGRATOR_PASSWORD`, `POSTGRES_APP_PASSWORD`, `POSTGRES_WEB_PASSWORD`

Any of these set in the container environment overrides the stored value. Role passwords are re-applied on every start, so an override takes effect at the next restart.

> **Back up `/config/secrets.env`.** If `INSTANCE_KEY` is lost, Nocturne cannot decrypt the connector passwords and other secrets it stores.

Everything that needs to persist lives under `/config`. That makes one appdata folder, and backing that folder up (with the container stopped) backs up everything.

## Install on Unraid

This is not in Community Applications. Install it from the template in this repo using either option below.

### Option A: add this repo as a template repository

1. **Docker** tab, then scroll to the bottom and open **Template Repositories**. On some versions it is under **Docker → Docker Settings** with the array/Docker stopped, or under **Apps → Settings**.
2. Add this URL on its own line and click **Save**:
   ```
   https://github.com/applehat/nocturne-unraid
   ```
3. **Docker → Add Container**, pick **Nocturne** from the *Template* dropdown under the user/repo templates.

### Option B: copy the XML onto the flash drive

From the Unraid terminal (or any SSH session):

```bash
wget -O /boot/config/plugins/dockerMan/templates-user/my-Nocturne.xml \
  https://raw.githubusercontent.com/applehat/nocturne-unraid/main/unraid/nocturne-unraid.xml
```

Then go to **Docker → Add Container** and pick **Nocturne** from the *Template* dropdown.

### Fill in the template

| Field | Value |
|---|---|
| **WebUI / router port** | Any free host port, default `1612`. Your reverse proxy forwards to `http://<unraid-ip>:1612`. |
| **Config / data** | `/mnt/user/appdata/nocturne`. A pool/cache path such as `/mnt/cache/appdata/nocturne` is better for a database. |
| **BASE_DOMAIN** | The public hostname, e.g. `nocturne.example.com`. **Required.** |
| Advanced: `TRUSTED_PROXIES` | Defaults to `private_ranges`. See below. |
| Advanced: `MIGRATION_*` | Optional, see [Importing from Nightscout](#importing-from-nightscout). |
| Advanced: `* (override)` | Leave empty unless you are moving an existing install. |

Click **Apply**. The first start takes about a minute: initdb, then migrations. The container turns *healthy* once the API answers. Logs are on the container's **Logs** page.

Updates work like any other container: **Check for Updates**, then **Apply Update**. Migrations run automatically at start.

## Reverse proxy (required)

Nocturne signs in with **passkeys** (WebAuthn) only, with recovery codes as the fallback. Browsers allow passkeys only on **HTTPS** and on a real **hostname**, not an IP address. So `http://<unraid-ip>:1612` is enough to see that the container is running, but you can't create an account or sign in from it. Serve it through your reverse proxy:

1. **DNS.** Point `nocturne.example.com` (your `BASE_DOMAIN`) at the proxy, for example an A/CNAME record, or a wildcard you already have.
2. **Proxy host.** Forward `https://nocturne.example.com` to `http://<unraid-ip>:<port>` (the router port above, default `1612`). Use HTTP to the container, not HTTPS.
3. **WebSockets.** Turn them on, since real-time updates use SignalR and Socket.IO.
4. **Headers.** The proxy must send the original `Host` plus `X-Forwarded-Proto` and `X-Forwarded-Host`, and should append `X-Forwarded-For`. Without these, form posts fail with 403 and tenant resolution breaks.
5. **Timeouts and body size.** Allow long requests (a few minutes) and uploads of about 50 MB.

**Nginx Proxy Manager:** add a Proxy Host with domain `nocturne.example.com`, scheme `http`, forward host = Unraid IP, port = `1612`. Turn on *Websockets Support* and *Block Common Exploits*. On the SSL tab request a certificate and enable *Force SSL*. NPM already sends `Host`, `X-Forwarded-Proto` and `X-Forwarded-For`. Under *Advanced*, add:
```nginx
proxy_set_header X-Forwarded-Host $host;
client_max_body_size 50m;
proxy_read_timeout 300s;
```

**SWAG / plain nginx:**
```nginx
server {
    listen 443 ssl;
    server_name nocturne.*;
    include /config/nginx/ssl.conf;
    client_max_body_size 50m;
    location / {
        include /config/nginx/proxy.conf;      # Host, X-Forwarded-*, websockets
        include /config/nginx/resolver.conf;
        proxy_set_header X-Forwarded-Host $host;
        proxy_read_timeout 300s;
        proxy_pass http://UNRAID-IP:1612;
    }
}
```

**Caddy:** `nocturne.example.com { reverse_proxy UNRAID-IP:1612 }`. Caddy sets the headers itself.

**Traefik:** a router for `Host(\`nocturne.example.com\`)` with TLS, and a service pointing at `http://UNRAID-IP:1612`. Traefik sets the headers itself.

**`TRUSTED_PROXIES`.** The internal router only believes `X-Forwarded-*` headers from these source addresses. The default `private_ranges` covers proxies on the LAN, on Docker bridge networks and on `br0`/macvlan IPs, which is right for most homelabs. To lock it down, set your proxy's address, e.g. `192.168.1.32/32 172.17.0.1/32`. Don't publish the router port to the internet directly.

**Tenants and share links.** One account on one hostname needs nothing extra. Nocturne serves a single-tenant install from `BASE_DOMAIN` itself. For more tenants (`<name>.nocturne.example.com`) or public share links (`<token>.share.nocturne.example.com`), the proxy also has to answer `*.BASE_DOMAIN` and `*.share.BASE_DOMAIN`, with certificates for both wildcards (DNS-01). See upstream's [reverse-proxy guide](https://getnocturne.dev/docs/installation/reverse-proxy).

## First sign-in

Open `https://<BASE_DOMAIN>`. A fresh install redirects to `/setup`, where you create the first account and its passkey, and save the recovery codes it shows.

## Importing from Nightscout

Nocturne serves the Nightscout v1, v2 and v3 APIs, so uploaders (Loop, AAPS, xDrip+, Trio, ...) and follower apps only need their URL changed to `https://<BASE_DOMAIN>`. They keep the same `API_SECRET` or token.

History is imported in the web app, under **Tenant Admin → migration/import**, from either:

- **A running Nightscout site (API):** its URL and `API_SECRET`. Example while both run on Unraid: `http://<unraid-ip>:1338`.
- **Its MongoDB directly:** a connection string and database name, e.g. `mongodb://<unraid-ip>:27017` and the database from Nightscout's `MONGO_CONNECTION`.

You can type the source in the UI, or pre-set it in the template's advanced variables so the admin is prompted after setup:

| Variable | API import | Mongo import |
|---|---|---|
| `MIGRATION_MODE` | `Api` | `MongoDb` |
| `MIGRATION_NS_URL` | `http://<unraid-ip>:1338` | |
| `MIGRATION_NS_API_SECRET` | the API secret | |
| `MIGRATION_MONGO_CONNECTION_STRING` | | `mongodb://<unraid-ip>:27017/<db>` |
| `MIGRATION_MONGO_DATABASE_NAME` | | `<db>` |

Imported records keep their original Mongo id, and re-running an import de-duplicates. Keep the old Nightscout and Mongo containers until you've checked the data. Nocturne also has a Nightscout *connector* that can keep pulling from the old site while you switch uploaders over.

## Other optional variables

The template has only the common ones. Any upstream variable can be added with **Add another Path, Port, Variable…**, because every container variable reaches the services. Examples: `RESEND_FROM_ADDRESS`, `RESEND_FROM_NAME`, `DISCORD_*`, `TELEGRAM_*`, `SLACK_*`, `WHATSAPP_*`, `OTEL_EXPORTER_OTLP_PROTOCOL`, `PAGE_COUNTS_ENABLED`. See upstream's [`.env.example`](https://github.com/nightscout/nocturne/blob/main/deploy/docker-compose/.env.example).

## Backups and upgrades

- **Backups:** stop the container and copy `/config` (the appdata backup plugin works). `secrets.env` and `pgdata` must stay together.
- **Nocturne upgrades:** a new `latest` image is built automatically within about 6 hours of an upstream release. Migrations run at start.
- **PostgreSQL major version:** the image pins PostgreSQL 17. If the major version ever changes, the container refuses to start on an older data directory rather than damaging it. Restore with the previous tag, or dump and restore.

## Building locally

```bash
docker build -t nocturne-unraid --build-arg NOCTURNE_VERSION=0.3.5 .
tests/smoke.sh nocturne-unraid      # boots it on an empty /config and checks the routes, roles and restart
```

CI (`.github/workflows/build.yml`) builds the latest upstream release on every push and every 6 hours if that release isn't published yet. It runs the smoke test and then pushes multi-arch images to GHCR.

## Not affiliated

This is community packaging. Nocturne is developed by the Nightscout/Nocturne project. Report Nocturne bugs [upstream](https://github.com/nightscout/nocturne/issues), and packaging/Unraid issues [here](https://github.com/applehat/nocturne-unraid/issues).
