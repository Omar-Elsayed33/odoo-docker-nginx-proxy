#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────
# install.sh — one-time setup for a fresh clone
#
# Run this once after `git clone` (and re-run idempotently any time
# you want to re-bootstrap missing files). Does NOT start the stack —
# call `./scripts/start.sh` after this finishes.
#
# Steps:
#   1. Verify prerequisites (docker, compose, openssl, bash).
#   2. Copy .env.example → .env if missing; refuse to overwrite.
#   3. Auto-fill placeholder passwords in .env with `openssl rand`.
#   4. Generate self-signed TLS certs if nginx/certs/ is empty
#      (internal-proxy modes only — skipped when PROXY_DRIVER=external).
#   4b. Validate any non-empty EXTRA_ADDONS_PATH_1..5 exist on the host.
#   5. Generate pgbouncer/userlist.txt from .env.
#   6. Validate `docker compose config`.
#
# Existing files are left alone — re-running won't clobber a real cert,
# a real password, or a hand-edited userlist.
#
# Usage:
#   ./scripts/install.sh
#   ./scripts/install.sh --force        # answer yes to all prompts
# ─────────────────────────────────────────────────────────────────────
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

FORCE_FLAG=""
for arg in "$@"; do
    case "$arg" in --force|-f|--yes|-y) FORCE_FLAG="$arg" ;; esac
done

# ─── 1. Prerequisites ────────────────────────────────────────────────
log_step "Checking prerequisites"
require_command docker
require_command openssl
require_command bash
docker compose version >/dev/null 2>&1 || fatal "docker compose plugin not installed"
log_success "docker, compose, openssl, bash all present"

# ─── 2. .env ─────────────────────────────────────────────────────────
log_step "Configuring .env"
if [[ -f "$ENV_FILE" ]]; then
    log_info ".env already exists — leaving it alone"
else
    cp "$REPO_ROOT/.env.example" "$ENV_FILE"
    log_success "created .env from .env.example"
fi

# ─── 3. Replace placeholder passwords ────────────────────────────────
fill_placeholder() {
    local var="$1"
    local placeholder_pattern="$2"
    local current
    current="$(grep -E "^${var}=" "$ENV_FILE" | head -n1 | cut -d= -f2- || true)"
    if [[ "$current" =~ $placeholder_pattern ]]; then
        local generated
        generated="$(openssl rand -base64 32 | tr -d '\n/+=' | head -c 40)"
        # Use a sed-friendly delimiter (|) since passwords don't usually contain it.
        # macOS sed needs `-i ''`; GNU sed accepts `-i`. Use a tempfile for portability.
        local tmp="${ENV_FILE}.tmp"
        sed "s|^${var}=.*|${var}=${generated}|" "$ENV_FILE" > "$tmp" && mv "$tmp" "$ENV_FILE"
        log_success "generated random ${var}"
    else
        log_info "${var} already customised — leaving it alone"
    fi
}

log_step "Replacing placeholder secrets in .env"
fill_placeholder POSTGRES_PASSWORD '^change-me'
fill_placeholder ODOO_ADMIN_PASSWD '^change-me'

# ─── 4. TLS certs ────────────────────────────────────────────────────
# Only the BUNDLED nginx (internal proxy modes) terminates TLS and
# needs certs here. In external-proxy mode your own nginx owns the
# certificate, so we skip this step entirely.
if proxy_is_internal; then
    log_step "Provisioning TLS certificates (PROXY_DRIVER=internal)"
    CERT="$REPO_ROOT/nginx/certs/fullchain.pem"
    KEY="$REPO_ROOT/nginx/certs/privkey.pem"
    if [[ -f "$CERT" && -f "$KEY" ]]; then
        log_info "certificates already present in nginx/certs/ — leaving them alone"
    else
        # Add APP_DOMAIN to the cert SAN when set (local domain / prod),
        # so the self-signed cert matches the hostname you browse to.
        APP_DOMAIN="$(read_env_var APP_DOMAIN '')"
        SAN="DNS:localhost,DNS:odoo.local,IP:127.0.0.1"
        [[ -n "$APP_DOMAIN" ]] && SAN="DNS:${APP_DOMAIN},${SAN}"
        log_info "generating self-signed cert (valid 365 days) for SAN: $SAN"
        openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
            -keyout "$KEY" \
            -out    "$CERT" \
            -subj   "/CN=${APP_DOMAIN:-localhost}" \
            -addext "subjectAltName=${SAN}" \
            >/dev/null 2>&1
        chmod 600 "$KEY"
        log_success "self-signed cert written to nginx/certs/"
        log_warn   "browsers will warn about trust — that's expected for self-signed"
        log_warn   "replace with a real cert before exposing to the internet"
    fi
else
    log_step "Skipping TLS certs (PROXY_DRIVER=external)"
    log_info "your external nginx owns the certificate — see docs → Deployment modes"
fi

# ─── 4b. Validate external addons paths ──────────────────────────────
log_step "Checking external addons paths (EXTRA_ADDONS_PATH_1..5)"
ADDONS_OK=1
for n in 1 2 3 4 5; do
    p="$(read_env_var "EXTRA_ADDONS_PATH_${n}" '')"
    [[ -z "$p" ]] && continue
    if [[ -d "$p" ]]; then
        log_info "EXTRA_ADDONS_PATH_${n} → $p (exists)"
    else
        log_warn "EXTRA_ADDONS_PATH_${n} → $p does NOT exist — Docker would create it as an empty dir on 'up'"
        ADDONS_OK=0
    fi
done
(( ADDONS_OK == 1 )) || log_warn "fix the path(s) above or clear the variable in .env before starting"

# ─── 5. PgBouncer userlist ───────────────────────────────────────────
log_step "Generating pgbouncer/userlist.txt"
USERLIST="$REPO_ROOT/pgbouncer/userlist.txt"
# Treat empty as missing — a zero-byte userlist.txt is what's left
# behind when generate-userlist.sh aborts mid-write (placeholder
# password rejection, etc.) and breaks PgBouncer auth silently.
if [[ -s "$USERLIST" ]]; then
    log_info "userlist.txt already exists and is non-empty — leaving it alone"
    log_info "run ./pgbouncer/generate-userlist.sh manually if you rotate POSTGRES_PASSWORD"
else
    [[ -e "$USERLIST" ]] && log_warn "userlist.txt is empty — regenerating"
    bash "$REPO_ROOT/pgbouncer/generate-userlist.sh" "$ENV_FILE"
fi

# ─── 6. Validate compose ─────────────────────────────────────────────
log_step "Validating docker-compose.yml"
if compose config --quiet 2>/dev/null; then
    log_success "compose config is valid"
else
    log_warn "compose config reported issues — review:"
    compose config 1>/dev/null  # surface the errors
fi

# ─── Done ────────────────────────────────────────────────────────────
printf '\n'
log_success "install complete"
printf '\n'
printf '  %sNext steps:%s\n'        "$C_BOLD" "$C_RESET"
printf '    1. Review %s.env%s — confirm PROXY_DRIVER / COMPOSE_PROFILES match your mode.\n' "$C_BOLD" "$C_RESET"
printf '    2. %s./scripts/start.sh%s\n' "$C_BOLD" "$C_RESET"
if proxy_is_internal; then
    printf '    3. Open %shttps://%s/%s in a browser (accept the self-signed warning).\n' \
        "$C_BOLD" "$(read_env_var APP_DOMAIN "$(read_env_var APP_HOST localhost)")" "$C_RESET"
else
    printf '    3. Point your external nginx at %s127.0.0.1:%s%s (HTTP) and %s127.0.0.1:%s%s (websocket).\n' \
        "$C_BOLD" "$(read_env_var ODOO_HTTP_PORT 8069)" "$C_RESET" \
        "$C_BOLD" "$(read_env_var ODOO_LONGPOLLING_PORT 8072)" "$C_RESET"
    printf '       See docs → "Deployment modes → External nginx" for a sample server block.\n'
fi
printf '\n'
