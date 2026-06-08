#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────
# start.sh — bring the stack up and wait until everything is healthy
#
# Idempotent: starting an already-running stack just re-applies any
# config changes and waits for health.
#
# Usage:
#   ./scripts/start.sh              # all services
#   ./scripts/start.sh odoo         # just one service (and its deps)
#   ./scripts/start.sh --no-wait    # don't block on healthchecks
# ─────────────────────────────────────────────────────────────────────
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

WAIT=1
SERVICES=()
for arg in "$@"; do
    case "$arg" in
        --no-wait) WAIT=0 ;;
        --help|-h)
            sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) SERVICES+=("$arg") ;;
    esac
done

# ─── Preflight ───────────────────────────────────────────────────────
log_step "Preflight checks"
require_env_file
require_command docker

# Confirm the things install.sh would have created.
# TLS certs are only needed when the BUNDLED nginx terminates TLS.
if proxy_is_internal; then
    [[ -f "$REPO_ROOT/nginx/certs/fullchain.pem" ]] \
        || fatal "TLS certs missing — run ./scripts/install.sh (PROXY_DRIVER=internal)"
else
    log_info "PROXY_DRIVER=external — bundled nginx stays off; skipping TLS cert check"
fi
[[ -f "$REPO_ROOT/pgbouncer/userlist.txt" ]] \
    || fatal "pgbouncer/userlist.txt missing — run ./scripts/install.sh"

# ─── Up ──────────────────────────────────────────────────────────────
log_step "Starting stack"
if (( ${#SERVICES[@]} > 0 )); then
    compose up -d "${SERVICES[@]}"
else
    compose up -d
fi

# ─── Wait for health ─────────────────────────────────────────────────
if (( WAIT == 1 )); then
    log_step "Waiting for services to become healthy"
    # Mode-aware order: db → pgbouncer → odoo (→ nginx only internally).
    # is_running guards each one, so a service excluded by the active
    # mode/profile is simply skipped.
    for svc in $(stack_services); do
        if is_running "$svc"; then
            log_info "waiting for $svc..."
            wait_healthy "$svc" 180
            log_success "$svc healthy"
        fi
    done
fi

# ─── Summary ─────────────────────────────────────────────────────────
printf '\n'
log_success "stack is up"
printf '\n'
compose ps
printf '\n'

if proxy_is_internal; then
    # Build the access URL from the mode's host/domain + scheme + port.
    SCHEME="$(read_env_var PROXY_SCHEME https)"
    HOST="$(read_env_var APP_DOMAIN "$(read_env_var APP_HOST localhost)")"
    if [[ "$SCHEME" == "https" ]]; then
        PORT="$(read_env_var APP_HTTPS_PORT 443)"
        DEFAULT_PORT=443
    else
        PORT="$(read_env_var APP_HTTP_PORT 80)"
        DEFAULT_PORT=80
    fi
    if [[ "$PORT" == "$DEFAULT_PORT" ]]; then
        URL="${SCHEME}://${HOST}/"
    else
        URL="${SCHEME}://${HOST}:${PORT}/"
    fi
    printf '  Open %s%s%s in a browser to reach Odoo.\n' "$C_BOLD" "$URL" "$C_RESET"
else
    # External-proxy mode: nginx is not in this stack. Tell the operator
    # exactly where Odoo is listening so they can wire up their proxy.
    printf '  %sExternal-proxy mode%s — the bundled nginx is OFF. Point your nginx at:\n' "$C_BOLD" "$C_RESET"
    printf '    /            → %sodoo:8069%s  (or %s127.0.0.1:%s%s on the host)\n' \
        "$C_BOLD" "$C_RESET" "$C_BOLD" "$(read_env_var ODOO_HTTP_PORT 8069)" "$C_RESET"
    printf '    /websocket   → %sodoo:8072%s  (or %s127.0.0.1:%s%s on the host)\n' \
        "$C_BOLD" "$C_RESET" "$C_BOLD" "$(read_env_var ODOO_LONGPOLLING_PORT 8072)" "$C_RESET"
    printf '    /longpolling/→ %sodoo:8072%s  (same upstream)\n' "$C_BOLD" "$C_RESET"
    printf '  Sample server block: docs → "Deployment modes → External nginx".\n'
fi
printf '  Tail logs with: %s./scripts/logs.sh%s\n' "$C_BOLD" "$C_RESET"
printf '\n'
