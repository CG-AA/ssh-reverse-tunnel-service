#!/usr/bin/env bash
# Idempotent installer for the SSH reverse tunnel (Ubuntu-based hosts).
#
# Self-contained: scp -r this directory to the target machine and run with
# sudo. Re-running is safe — the unit and User= drop-in are always rewritten
# (derived state); the env file, key, and known_hosts entries are preserved.
#
# Usage:
#   sudo ./install.sh --user alice --gateway tunneler@gw.example --port 2223 \
#        [--gateway-ssh-port 22] [--forward localhost:22] [--bind-addr 127.0.0.1] \
#        [--skip-keyscan] [--no-enable]
#
# Claim the --port in PORTS.md BEFORE running — two clients on the same
# gateway port collide silently.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT_NAME=ssh-reverse-tunnel.service
UNIT_DST=/etc/systemd/system/${UNIT_NAME}
DROPIN_DIR=/etc/systemd/system/${UNIT_NAME}.d
ENV_DST=/etc/default/ssh-reverse-tunnel

log_step() { printf '\n==> %s\n' "$*"; }
log_info() { printf '    %s\n' "$*"; }
die()      { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: sudo ./install.sh --gateway USER@HOST --port N [options]

Required:
  --gateway USER@HOST    gateway account (e.g. tunneler@gw.example)
  --port N               gateway-side tunnel port — claim it in PORTS.md first

Options:
  --user NAME            local user the service runs as (default: $SUDO_USER)
  --gateway-ssh-port N   port the gateway's sshd listens on (default: 22)
  --forward HOST:PORT    local endpoint to expose (default: localhost:22)
  --bind-addr ADDR       bind address on the gateway (default: 127.0.0.1 —
                         reach it via ProxyJump through the gateway; 0.0.0.0
                         exposes the port publicly and needs GatewayPorts
                         clientspecified on the gateway)
  --skip-keyscan         don't seed known_hosts (gateway unreachable right now)
  --no-enable            install everything but don't enable/start the service
  -h, --help             show this help
EOF
    exit 0
}

# --- defaults (env-overridable), then flag parsing ---------------------------
TUNNEL_USER="${TUNNEL_USER:-${SUDO_USER:-}}"
TUNNEL_GATEWAY="${TUNNEL_GATEWAY:-}"
TUNNEL_GW_PORT="${TUNNEL_GW_PORT:-}"
GATEWAY_SSH_PORT="${GATEWAY_SSH_PORT:-22}"
TUNNEL_FORWARD="${TUNNEL_FORWARD:-localhost:22}"
BIND_ADDR="${BIND_ADDR:-127.0.0.1}"
SKIP_KEYSCAN=0
NO_ENABLE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --user)             TUNNEL_USER=$2; shift 2 ;;
        --gateway)          TUNNEL_GATEWAY=$2; shift 2 ;;
        --port)             TUNNEL_GW_PORT=$2; shift 2 ;;
        --gateway-ssh-port) GATEWAY_SSH_PORT=$2; shift 2 ;;
        --forward)          TUNNEL_FORWARD=$2; shift 2 ;;
        --bind-addr)        BIND_ADDR=$2; shift 2 ;;
        --skip-keyscan)     SKIP_KEYSCAN=1; shift ;;
        --no-enable)        NO_ENABLE=1; shift ;;
        -h|--help)          usage ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac
done

# --- validation ---------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -n "$TUNNEL_USER" ] || die "--user required (or run via sudo so SUDO_USER is set)"
[ -n "$TUNNEL_GATEWAY" ] || die "--gateway user@host required"
case "$TUNNEL_GATEWAY" in
    *@*) ;;
    *) die "--gateway must be user@host, got: $TUNNEL_GATEWAY" ;;
esac
case "$TUNNEL_GW_PORT" in
    ''|*[!0-9]*) die "--port must be a number — claim one in PORTS.md first" ;;
esac
case "$GATEWAY_SSH_PORT" in
    ''|*[!0-9]*) die "--gateway-ssh-port must be a number" ;;
esac
USER_ENT=$(getent passwd "$TUNNEL_USER") || die "user $TUNNEL_USER does not exist"
USER_HOME=$(printf '%s' "$USER_ENT" | cut -d: -f6)
USER_GROUP=$(id -gn "$TUNNEL_USER")
GW_HOST=${TUNNEL_GATEWAY#*@}
KEY_PATH="$USER_HOME/.ssh/tunnel_$(hostname -s)_ed25519"

# --- 1. openssh client ----------------------------------------------------------
log_step "Checking OpenSSH client"
for tool in ssh ssh-keygen ssh-keyscan; do
    command -v "$tool" >/dev/null 2>&1 \
        || die "$tool not found — apt-get install -y openssh-client, then re-run"
done
log_info "ok: $(ssh -V 2>&1)"

# --- 2. unit + User= drop-in (always rewritten: derived state) ------------------
log_step "Installing systemd unit and User= drop-in"
install -m 0644 "$SCRIPT_DIR/ssh-reverse-tunnel.service" "$UNIT_DST"
install -d -m 0755 "$DROPIN_DIR"
printf '[Service]\nUser=%s\n' "$TUNNEL_USER" > "$DROPIN_DIR/10-user.conf"
chmod 0644 "$DROPIN_DIR/10-user.conf"
log_info "$UNIT_DST"
log_info "$DROPIN_DIR/10-user.conf (User=$TUNNEL_USER)"

# --- 3. env file (preserved if present) ----------------------------------------
log_step "Configuring $ENV_DST"
if [ ! -f "$ENV_DST" ]; then
    sed -e "s|^TUNNEL_BIND=.*|TUNNEL_BIND=${BIND_ADDR}:${TUNNEL_GW_PORT}|" \
        -e "s|^TUNNEL_FORWARD=.*|TUNNEL_FORWARD=${TUNNEL_FORWARD}|" \
        -e "s|^TUNNEL_PORT=.*|TUNNEL_PORT=${GATEWAY_SSH_PORT}|" \
        -e "s|^TUNNEL_KEY=.*|TUNNEL_KEY=${KEY_PATH}|" \
        -e "s|^TUNNEL_REMOTE=.*|TUNNEL_REMOTE=${TUNNEL_GATEWAY}|" \
        "$SCRIPT_DIR/ssh-reverse-tunnel.env.example" > "$ENV_DST"
    chown root:root "$ENV_DST"
    chmod 0600 "$ENV_DST"
    log_info "written (root:root 0600)"
else
    log_info "exists — preserved (edit manually if values changed)"
fi

# --- 4. tunnel key (generated only if missing) ----------------------------------
log_step "Tunnel key"
install -d -m 0700 -o "$TUNNEL_USER" -g "$USER_GROUP" "$USER_HOME/.ssh"
if [ -f "$KEY_PATH" ]; then
    log_info "exists: $KEY_PATH"
else
    runuser -u "$TUNNEL_USER" -- ssh-keygen -t ed25519 -N '' \
        -f "$KEY_PATH" -C "$(hostname -s)-tunnel"
    log_info "generated: $KEY_PATH"
fi

# --- 5. known_hosts seeding ------------------------------------------------------
# StrictHostKeyChecking=yes + the unit's ProtectHome=read-only sandbox mean the
# service can never learn the gateway host key itself — seed it here.
if [ "$SKIP_KEYSCAN" -eq 1 ]; then
    log_step "Skipping known_hosts seeding (--skip-keyscan)"
    log_info "seed it later: ssh-keyscan -p $GATEWAY_SSH_PORT -H $GW_HOST >> $USER_HOME/.ssh/known_hosts"
else
    log_step "Seeding known_hosts"
    KNOWN_HOSTS="$USER_HOME/.ssh/known_hosts"
    if [ ! -f "$KNOWN_HOSTS" ]; then
        touch "$KNOWN_HOSTS"
        chown "$TUNNEL_USER:$USER_GROUP" "$KNOWN_HOSTS"
        chmod 0644 "$KNOWN_HOSTS"
    fi
    # Host spec must match what the ssh client will look up (port-qualified
    # for non-22); ssh-keygen -F also matches the hashed entries -H writes.
    if [ "$GATEWAY_SSH_PORT" = 22 ]; then
        HOST_SPEC=$GW_HOST
    else
        HOST_SPEC="[$GW_HOST]:$GATEWAY_SSH_PORT"
    fi
    if ssh-keygen -F "$HOST_SPEC" -f "$KNOWN_HOSTS" >/dev/null; then
        log_info "gateway already known"
    else
        SCAN=$(ssh-keyscan -p "$GATEWAY_SSH_PORT" -H "$GW_HOST" 2>/dev/null) || true
        [ -n "${SCAN:-}" ] || die "ssh-keyscan got nothing from $GW_HOST:$GATEWAY_SSH_PORT (gateway unreachable? re-run later, or use --skip-keyscan and seed manually)"
        printf '%s\n' "$SCAN" >> "$KNOWN_HOSTS"
        log_info "gateway host key added"
    fi
fi

# --- 6. enable --------------------------------------------------------------------
log_step "systemd"
systemctl daemon-reload
if [ "$NO_ENABLE" -eq 1 ]; then
    log_info "run when ready: systemctl enable --now $UNIT_NAME"
else
    systemctl enable --now "$UNIT_NAME"
    log_info "enabled; the service retries every 10s until the gateway accepts the key"
fi

# --- 7. operator handoff ------------------------------------------------------------
log_step "Paste this line into ~${TUNNEL_GATEWAY%%@*}/.ssh/authorized_keys ON THE GATEWAY:"
# permitlisten pins the key to its claimed port; permitopen pins outbound
# forwards to a dead end (gateway discard port) — the key is listen-only and
# cannot be used to jump/pivot through the gateway.
printf '\nrestrict,port-forwarding,permitlisten="%s",permitopen="127.0.0.1:9" %s\n\n' \
    "$TUNNEL_GW_PORT" "$(cat "${KEY_PATH}.pub")"
log_info "Then verify:  local  : systemctl status $UNIT_NAME"
log_info "              gateway: ss -tlnp | grep :$TUNNEL_GW_PORT"
if [ "$BIND_ADDR" = 127.0.0.1 ]; then
    log_info "              reach  : ssh -J <you>@$GW_HOST -p $TUNNEL_GW_PORT $TUNNEL_USER@127.0.0.1"
else
    log_info "              reach  : ssh -p $TUNNEL_GW_PORT $TUNNEL_USER@$GW_HOST"
fi

log_step "Client ~/.ssh/config snippet (on the machine you connect FROM):"
if [ "$BIND_ADDR" = 127.0.0.1 ]; then
    cat <<EOF

Host $(hostname -s)
    HostName 127.0.0.1
    Port $TUNNEL_GW_PORT
    User $TUNNEL_USER
    IdentityFile ~/.ssh/<your key for $(hostname -s)>
    ProxyJump <your-gateway-alias>

EOF
    log_info "ProxyJump needs YOUR OWN account on $GW_HOST — the tunnel key is"
    log_info "listen-only (permitopen) and cannot be used as a jump host."
else
    cat <<EOF

Host $(hostname -s)
    HostName $GW_HOST
    Port $TUNNEL_GW_PORT
    User $TUNNEL_USER
    IdentityFile ~/.ssh/<your key for $(hostname -s)>

EOF
fi
log_info "Record port $TUNNEL_GW_PORT for $(hostname -s) in PORTS.md (this kit's port registry)"
