#!/usr/bin/env bash
# add_host.sh — Register a new host and optionally bootstrap it with CA signing.
#
# Bootstrap flow (--bootstrap):
#   1. Fetch host's ed25519 public key via ssh-keyscan
#   2. Sign it with the host CA (produces a host certificate)
#   3. Upload user CA pubkey + host cert to the server
#   4. Configure sshd (TrustedUserCAKeys, HostCertificate) and reload
#
# Requires an initial connection (password or --bootstrap-key). The bootstrap
# user needs sudo on the remote host.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

check_deps yq ssh-keygen ssh-keyscan

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Register a new SSH host in the fleet inventory.

Options:
  --name NAME              SSH alias (unique, used in ssh_config)
  --address ADDR           IP address or hostname
  --user USER              Default SSH user          (default: deploy)
  --port PORT              SSH port                  (default: 22)
  --group GROUP            Host group/role            (default: ungrouped)
  --bootstrap              Connect and configure sshd via CA signing
  --bootstrap-key PATH     Private key for bootstrap connection
  --bootstrap-user USER    Bootstrap user if different from --user
  -h, --help               Show this help

All options can be omitted for interactive prompting.
EOF
    exit 0
}

NAME="" ADDRESS="" USER="deploy" PORT="22" GROUP=""
BOOTSTRAP=false BOOTSTRAP_KEY="" BOOTSTRAP_USER=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --name)           NAME="$2";           shift 2 ;;
        --address)        ADDRESS="$2";        shift 2 ;;
        --user)           USER="$2";           shift 2 ;;
        --port)           PORT="$2";           shift 2 ;;
        --group)          GROUP="$2";          shift 2 ;;
        --bootstrap)      BOOTSTRAP=true;      shift   ;;
        --bootstrap-key)  BOOTSTRAP_KEY="$2";  shift 2 ;;
        --bootstrap-user) BOOTSTRAP_USER="$2"; shift 2 ;;
        -h|--help)        usage ;;
        *)                die "Unknown option: $1" ;;
    esac
done

# Interactive prompts for any missing required values.
prompt() {
    local -n _ref="$1"
    local prompt="$2" default="$3"
    if [[ -z "${_ref}" ]]; then
        read -rp "${prompt}${default:+ [${default}]}: " val
        _ref="${val:-$default}"
    fi
}

prompt NAME    "Host name (SSH alias)"      ""
prompt ADDRESS "Address (IP or hostname)"   ""
prompt GROUP   "Group/role"                 "ungrouped"
prompt USER    "SSH user"                   "$USER"
prompt PORT    "SSH port"                   "$PORT"

[[ -z "$NAME" ]]    && die "Host name is required."
[[ -z "$ADDRESS" ]] && die "Address is required."

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
    die "Invalid port: ${PORT}"
fi

# ---- Validate ----

log_step "Validating"

if host_exists "$NAME"; then
    die "Host '${NAME}' already exists in inventory."
fi

log_info "Checking ${ADDRESS}:${PORT} ..."
if timeout 5 bash -c ">/dev/tcp/${ADDRESS}/${PORT}" 2>/dev/null; then
    log_info "Reachable."
else
    log_warn "Cannot reach ${ADDRESS}:${PORT} — continuing anyway."
fi

# ---- Write inventory ----

log_step "Adding to inventory"

yq eval -i \
    ".hosts += [{\"name\": \"${NAME}\", \"address\": \"${ADDRESS}\", \"user\": \"${USER}\", \"port\": ${PORT}, \"group\": \"${GROUP}\"}]" \
    "${INVENTORY_FILE}"

log_info "Host '${NAME}' added to ${INVENTORY_FILE}"

# ---- Bootstrap ----

if [[ "$BOOTSTRAP" != "true" ]]; then
    echo ""
    log_info "Next steps:"
    echo "  git add inventory/hosts.yaml && git commit -m 'fleet: add host ${NAME}'"
    echo "  scripts/setup_ssh.sh"
    exit 0
fi

log_step "Bootstrapping ${NAME}"

[[ ! -f "${CA_HOST_KEY}" ]] && \
    die "Host CA not found at ${CA_HOST_KEY}. Run setup_ssh.sh first to create CAs."
[[ ! -f "${CA_USER_KEY}.pub" ]] && \
    die "User CA not found at ${CA_USER_KEY}.pub. Run setup_ssh.sh first."

BUSER="${BOOTSTRAP_USER:-$USER}"
SSH_OPTS=(-o StrictHostKeyChecking=no -p "$PORT")
SCP_OPTS=(-o StrictHostKeyChecking=no -P "$PORT")
if [[ -n "$BOOTSTRAP_KEY" ]]; then
    SSH_OPTS+=(-i "$BOOTSTRAP_KEY")
    SCP_OPTS+=(-i "$BOOTSTRAP_KEY")
fi

# 1. Fetch host public key.
log_info "Fetching host key from ${ADDRESS} ..."
WORKDIR=$(mktemp -d)
trap 'rm -rf "${WORKDIR}"' EXIT

ssh-keyscan -p "$PORT" -t ed25519 "$ADDRESS" 2>/dev/null \
    | awk '{print $2, $3}' > "${WORKDIR}/ssh_host_ed25519_key.pub"

[[ ! -s "${WORKDIR}/ssh_host_ed25519_key.pub" ]] && \
    die "Could not fetch ed25519 host key from ${ADDRESS}. Is sshd running?"

# 2. Sign host key.
log_info "Signing host key (identity: ${NAME}.fleet, principals: ${NAME},${ADDRESS}) ..."
ssh-keygen -s "${CA_HOST_KEY}" \
    -I "${NAME}.fleet" \
    -h \
    -n "${NAME},${ADDRESS}" \
    -V +52w \
    "${WORKDIR}/ssh_host_ed25519_key.pub"

HOST_CERT="${WORKDIR}/ssh_host_ed25519_key-cert.pub"
[[ ! -f "${HOST_CERT}" ]] && die "Host certificate generation failed."

# 3. Upload CA user pubkey + host cert.
log_info "Uploading CA pubkey and host certificate to ${NAME} ..."
scp "${SCP_OPTS[@]}" \
    "${CA_USER_KEY}.pub" \
    "${HOST_CERT}" \
    "${BUSER}@${ADDRESS}:/tmp/"

# 4. Configure sshd on remote.
log_info "Configuring sshd on ${NAME} ..."
ssh "${SSH_OPTS[@]}" "${BUSER}@${ADDRESS}" 'bash -s' <<'REMOTE'
set -euo pipefail

sudo install -o root -g root -m 644 /tmp/ca_user_key.pub                    /etc/ssh/ca_user_key.pub
sudo install -o root -g root -m 644 /tmp/ssh_host_ed25519_key-cert.pub      /etc/ssh/ssh_host_ed25519_key-cert.pub

SSHD=/etc/ssh/sshd_config

# Idempotently set a key-value pair in sshd_config.
set_or_add() {
    local key="$1" val="$2"
    if grep -qE "^#?[[:space:]]*${key}[[:space:]]" "${SSHD}"; then
        sudo sed -i -E "s|^#?[[:space:]]*${key}[[:space:]].*|${key} ${val}|" "${SSHD}"
    else
        printf '\n%s %s\n' "${key}" "${val}" | sudo tee -a "${SSHD}" >/dev/null
    fi
}

set_or_add TrustedUserCAKeys /etc/ssh/ca_user_key.pub
set_or_add HostCertificate   /etc/ssh/ssh_host_ed25519_key-cert.pub

if ! sudo sshd -t; then
    echo "ERROR: sshd config test failed — manual review required." >&2
    exit 1
fi

if command -v systemctl &>/dev/null && systemctl is-active --quiet sshd 2>/dev/null; then
    sudo systemctl reload sshd
elif command -v service &>/dev/null; then
    sudo service ssh reload
else
    sudo kill -HUP "$(cat /var/run/sshd.pid)"
fi

echo "sshd configured and reloaded."
REMOTE

log_info "Bootstrap complete for '${NAME}'."

echo ""
log_info "Next steps:"
echo "  git add inventory/hosts.yaml && git commit -m 'fleet: add host ${NAME}'"
echo "  scripts/setup_ssh.sh   # refreshes known_hosts pattern + ssh_config"
echo "  ssh ${NAME}            # test the connection"
