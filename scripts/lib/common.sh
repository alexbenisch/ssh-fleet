#!/usr/bin/env bash
# Shared variables and functions for ssh-fleet scripts.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

INVENTORY_FILE="${REPO_ROOT}/inventory/hosts.yaml"
BUILD_DIR="${REPO_ROOT}/build"
CA_DIR="${REPO_ROOT}/ca"
CA_USER_KEY="${CA_DIR}/ca_user_key"
CA_HOST_KEY="${CA_DIR}/ca_host_key"

FLEET_KEY="${HOME}/.ssh/id_ed25519_fleet"
FLEET_CERT="${HOME}/.ssh/id_ed25519_fleet-cert.pub"
FLEET_CONFIG="${HOME}/.ssh/fleet_ssh_config"
SSH_CONFIG="${HOME}/.ssh/config"
KNOWN_HOSTS="${HOME}/.ssh/known_hosts"

RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { echo -e "${BLUE}[----]${NC}  $*"; }

die() { log_error "$*"; exit 1; }

check_deps() {
    local missing=()
    for cmd in "$@"; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    [[ ${#missing[@]} -gt 0 ]] && die "Missing required tools: ${missing[*]}"
}

host_exists() {
    local name="$1"
    yq eval ".hosts[] | select(.name == \"${name}\") | .name" "${INVENTORY_FILE}" 2>/dev/null \
        | grep -q "^${name}$"
}

host_field() {
    local name="$1" field="$2"
    yq eval ".hosts[] | select(.name == \"${name}\") | .${field}" "${INVENTORY_FILE}"
}
