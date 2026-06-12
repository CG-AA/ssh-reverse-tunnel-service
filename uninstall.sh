#!/usr/bin/env bash
# Removes everything install.sh created on THIS machine. Gateway-side cleanup
# (the authorized_keys line, the port registry row) cannot be done from here —
# reminders are printed at the end.
#
# The tunnel key pair is kept by default (reinstall-friendly); pass
# --purge-key to delete it too.
#
# Usage:
#   sudo ./uninstall.sh [--user NAME] [--purge-key]
set -euo pipefail

UNIT_NAME=ssh-reverse-tunnel.service
UNIT_DST=/etc/systemd/system/${UNIT_NAME}
DROPIN_DIR=/etc/systemd/system/${UNIT_NAME}.d
ENV_DST=/etc/default/ssh-reverse-tunnel

log_step() { printf '\n==> %s\n' "$*"; }
log_info() { printf '    %s\n' "$*"; }
die()      { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: sudo ./uninstall.sh [options]

Options:
  --user NAME   local user the service ran as (default: $SUDO_USER) — only
                used to locate the key pair when the env file is gone
  --purge-key   also delete the tunnel key pair (kept by default)
  -h, --help    show this help
EOF
    exit 0
}

TUNNEL_USER="${TUNNEL_USER:-${SUDO_USER:-}}"
PURGE_KEY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --user)      TUNNEL_USER=$2; shift 2 ;;
        --purge-key) PURGE_KEY=1; shift ;;
        -h|--help)   usage ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "run with sudo"

# Read the installed config BEFORE deleting it: it has the exact key path and
# gateway for the reminders below. Fall back to install.sh's derived default.
TUNNEL_KEY='' TUNNEL_REMOTE=''
if [ -f "$ENV_DST" ]; then
    TUNNEL_KEY=$(sed -n 's/^TUNNEL_KEY=//p' "$ENV_DST")
    TUNNEL_REMOTE=$(sed -n 's/^TUNNEL_REMOTE=//p' "$ENV_DST")
fi
if [ -z "$TUNNEL_KEY" ] && [ -n "$TUNNEL_USER" ]; then
    if USER_ENT=$(getent passwd "$TUNNEL_USER"); then
        TUNNEL_KEY="$(printf '%s' "$USER_ENT" | cut -d: -f6)/.ssh/tunnel_$(hostname -s)_ed25519"
    fi
fi

log_step "Stopping and disabling $UNIT_NAME"
if [ -f "$UNIT_DST" ]; then
    systemctl disable --now "$UNIT_NAME" || true
    log_info "stopped + disabled"
else
    log_info "unit file not present — nothing to stop"
fi

log_step "Removing installed files"
for f in "$UNIT_DST" "$ENV_DST"; do
    if [ -e "$f" ]; then
        rm -f "$f"
        log_info "removed $f"
    fi
done
if [ -d "$DROPIN_DIR" ]; then
    rm -rf "$DROPIN_DIR"
    log_info "removed $DROPIN_DIR"
fi
systemctl daemon-reload
systemctl reset-failed "$UNIT_NAME" 2>/dev/null || true

log_step "Tunnel key"
if [ "$PURGE_KEY" -eq 1 ]; then
    if [ -n "$TUNNEL_KEY" ] && [ -f "$TUNNEL_KEY" ]; then
        rm -f "$TUNNEL_KEY" "$TUNNEL_KEY.pub"
        log_info "removed $TUNNEL_KEY (+ .pub)"
    else
        log_info "no key found at ${TUNNEL_KEY:-<unknown — pass --user>} — nothing to purge"
    fi
else
    log_info "kept: ${TUNNEL_KEY:-<unknown>} (use --purge-key to remove)"
fi

log_step "Manual gateway-side cleanup (this script cannot do it for you):"
GW=${TUNNEL_REMOTE:-tunneler@<gateway>}
log_info "1. remove this machine's line from ~${GW%%@*}/.ssh/authorized_keys on ${GW#*@}"
log_info "2. free this machine's port row in your PORTS.md registry"
