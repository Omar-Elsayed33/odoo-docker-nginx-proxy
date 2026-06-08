# Deployment modes

One `docker-compose.yml` and one `.env` drive **every** way this stack
runs. There are no `docker-compose.prod.yml` / `docker-compose.external.yml`
override files and no `.env.prod.example` — you select a mode by editing
two variables in `.env`:

| Variable | Meaning |
|---|---|
| `PROXY_DRIVER` | `internal` = run the bundled nginx; `external` = use your own proxy |
| `COMPOSE_PROFILES` | must equal `PROXY_DRIVER` for a bare `docker compose up`: `internal` starts nginx, empty keeps it off. The `./scripts/*` wrappers set this for you from `PROXY_DRIVER`. |

Everything else (domain, scheme, ports, addons) is just more `.env`.

## Contents

- [At a glance](#at-a-glance)
- [1. Localhost](#1-localhost)
- [2. Local custom domain](#2-local-custom-domain)
- [3. Production with internal nginx](#3-production-with-internal-nginx)
- [4. Production with external nginx proxy](#4-production-with-external-nginx-proxy)
  - [External nginx on the host](#external-nginx-on-the-host)
  - [External nginx inside Docker](#external-nginx-inside-docker)
  - [Sample external nginx config](#sample-external-nginx-config)
- [External addons](#external-addons)

---

## At a glance

| | `PROXY_DRIVER` | `COMPOSE_PROFILES` | `PROXY_SCHEME` | Host / domain | TLS owned by |
|---|---|---|---|---|---|
| **Localhost** | `internal` | `internal` | `https` | `APP_HOST=localhost` | bundled nginx (self-signed) |
| **Local domain** | `internal` | `internal` | `https` | `APP_DOMAIN=odoo.local` | bundled nginx (self-signed) |
| **Prod + internal nginx** | `internal` | `internal` | `https` | `APP_DOMAIN=example.com` | bundled nginx (real cert) |
| **Prod + external nginx** | `external` | *(empty)* | `http` or `https` | `APP_DOMAIN=example.com` | your nginx |

In every mode, **Postgres and PgBouncer are internal only** (never
published), Odoo connects through PgBouncer by default, and Odoo runs
with `proxy_mode = True`.

Odoo is published to the host **loopback only** (`ODOO_PUBLISH_IP`,
default `127.0.0.1`) — not reachable off-box, safe in all modes, and
exactly what a host-level external nginx needs.

---

## 1. Localhost

Plain local development on `https://localhost` (or custom ports).

```dotenv
# .env
COMPOSE_PROJECT_NAME=odoo
COMPOSE_PROFILES=internal
PROXY_DRIVER=internal
PROXY_SCHEME=https
APP_HOST=localhost
APP_DOMAIN=
APP_HTTP_PORT=8080      # custom ports so you don't clash with 80/443
APP_HTTPS_PORT=8443
```

```bash
./scripts/install.sh    # generates a self-signed cert for localhost
./scripts/start.sh      # → prints https://localhost:8443/
```

Open `https://localhost:8443/` and accept the self-signed warning. Use
the default `80`/`443` if they're free and drop the port from the URL.

---

## 2. Local custom domain

Same as localhost, but you browse a friendly name like `odoo.local` or
`mycompany.local`. Add the name to your hosts file so it resolves to
your machine:

```text
# /etc/hosts            (C:\Windows\System32\drivers\etc\hosts on Windows)
127.0.0.1   odoo.local
```

```dotenv
# .env
COMPOSE_PROFILES=internal
PROXY_DRIVER=internal
PROXY_SCHEME=https
APP_HOST=localhost
APP_DOMAIN=odoo.local
APP_HTTP_PORT=80
APP_HTTPS_PORT=443
```

```bash
./scripts/install.sh    # cert SAN now includes odoo.local
./scripts/start.sh      # → prints https://odoo.local/
```

The bundled nginx uses a catch-all `server_name`, so it answers for any
hostname; `APP_DOMAIN` drives the self-signed cert's SAN and the URL the
scripts print.

---

## 3. Production with internal nginx

The bundled nginx is your public entry point: it terminates TLS, applies
security headers, and proxies Odoo (including the websocket bus).

```dotenv
# .env (on the server)
COMPOSE_PROJECT_NAME=odoo
COMPOSE_PROFILES=internal
PROXY_DRIVER=internal
PROXY_SCHEME=https
APP_DOMAIN=example.com
APP_HTTP_PORT=80
APP_HTTPS_PORT=443
ACME_EMAIL=ops@example.com

# Production hardening
RESTART_POLICY=always
LOG_MAX_SIZE=20m
ODOO_MEMORY=4g
POSTGRES_MEMORY=2g
WORKERS=9                # also set `workers` in odoo/config/odoo.conf
```

```bash
./scripts/install.sh
# Replace the self-signed cert with a real one (Let's Encrypt or CA):
#   nginx/certs/fullchain.pem  +  nginx/certs/privkey.pem
./scripts/start.sh
```

Container hardening (`cap_drop: [ALL]`, `no-new-privileges`, memory
limits) is **always on** — it is built into the single compose file, not
a separate prod override. See
[production-deployment.md](production-deployment.md) for the full server
runbook.

---

## 4. Production with external nginx proxy

The server already runs nginx (or another reverse proxy). The bundled
nginx **stays off** — you reuse your existing proxy and TLS.

```dotenv
# .env (on the server)
COMPOSE_PROJECT_NAME=odoo
PROXY_DRIVER=external
COMPOSE_PROFILES=             # empty → bundled nginx never starts
PROXY_SCHEME=https            # match how YOUR nginx serves the site
APP_DOMAIN=example.com
RESTART_POLICY=always
```

```bash
./scripts/install.sh    # skips TLS cert generation in external mode
./scripts/start.sh      # → prints where Odoo is listening for your proxy
```

`proxy_mode = True` stays set, so Odoo trusts the `X-Forwarded-*` headers
your nginx sends. Make sure your nginx forwards them (the sample below
does). There are two wiring options depending on where your nginx runs.

### External nginx on the host

Your nginx runs directly on the host (systemd, not Docker). Point it at
Odoo's loopback ports:

- `/` → `127.0.0.1:8069`
- `/websocket` and `/longpolling/` → `127.0.0.1:8072`

These are published by default (`ODOO_PUBLISH_IP=127.0.0.1`). Keep
`EXTERNAL_PROXY_NETWORK_EXTERNAL=false`.

### External nginx inside Docker

Your nginx runs as its own Docker container on its own network. Join
Odoo to that network so nginx can reach it by service name (`odoo:8069`,
`odoo:8072`):

```dotenv
EXTERNAL_PROXY_NETWORK_NAME=proxy      # the network your nginx is on
EXTERNAL_PROXY_NETWORK_EXTERNAL=true   # join the EXISTING network
```

The network must already exist (created by your nginx stack). Create it
once if needed:

```bash
docker network create proxy
```

Then in the sample config below, use `http://odoo:8069` / `http://odoo:8072`
as the upstreams instead of `127.0.0.1`.

### Sample external nginx config

Forward the `X-Forwarded-*` headers and the websocket upgrade. Replace
`odoo` with `127.0.0.1` if nginx is on the host rather than in Docker.

```nginx
server {
    listen 80;
    server_name example.com;

    proxy_read_timeout 720s;
    proxy_connect_timeout 720s;
    proxy_send_timeout 720s;

    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;

    location /websocket {
        proxy_pass http://odoo:8072;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
    }

    location /longpolling/ {
        proxy_pass http://odoo:8072;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
    }

    location / {
        proxy_pass http://odoo:8069;
    }
}
```

For HTTPS, add a `listen 443 ssl;` server block with your certificate and
set `PROXY_SCHEME=https`. When `X-Forwarded-Proto` is `https`, Odoo
generates `https://` URLs even though the internal hop is plain HTTP.

> **Websocket is not optional.** Without the `/websocket` (Odoo 16+) and
> `/longpolling/` (legacy) locations forwarding the `Upgrade`/`Connection`
> headers to port **8072**, Odoo's chat/bus shows a "Disconnected"
> banner. The `/` location must go to port **8069**.

---

## External addons

Independent of proxy mode, you can mount up to **five** external host
directories of custom modules, in addition to the in-repo `./odoo/addons`:

```dotenv
EXTRA_ADDONS_PATH_1=/opt/odoo/custom-addons
EXTRA_ADDONS_PATH_2=/srv/odoo/client-addons
EXTRA_ADDONS_PATH_3=/home/deploy/private-addons
EXTRA_ADDONS_PATH_4=
EXTRA_ADDONS_PATH_5=
```

Each non-empty path is mounted read-only at `/mnt/extra-addons-N` and is
already on Odoo's `addons_path` (`odoo/config/odoo.conf`). Empty slots
mount an internal placeholder dir, so leaving them blank never breaks
`docker compose up`. `install.sh` and `start.sh` warn if a non-empty path
doesn't exist on the host.

**Limit is five** because Docker Compose can't conditionally mount an
unbounded list from env vars. Need more? Add the extra
`- ${EXTRA_ADDONS_PATH_6:-./odoo/.placeholder-addons}:/mnt/extra-addons-6:ro`
line to the `odoo` service in `docker-compose.yml` and append
`/mnt/extra-addons-6` to `addons_path` in `odoo/config/odoo.conf`.
