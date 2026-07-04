#!/usr/bin/env bash
# setup_ssh.sh — Initialize local SSH access for the fleet.
#
# Creates CA keys if missing, generates and signs a fleet user key,
# updates known_hosts with the host CA's @cert-authority entry, renders
# the ssh_config, and adds the Include line to ~/.ssh/config.
#
# Safe to re-run at any time (idempotent). Run after adding new hosts.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

CERT_VALIDITY="+52w"

main() {
    check_deps ssh-keygen yq python3

    if ! python3 -c "import yaml" 2>/dev/null; then
        die "PyYAML not installed. Run: pip install pyyaml"
    fi

    mkdir -p "${BUILD_DIR}" "${HOME}/.ssh"
    chmod 700 "${HOME}/.ssh"

    step_ca_keys
    step_fleet_key
    step_sign_user_key
    step_known_hosts
    step_render_config
    step_ssh_config_include

    echo ""
    log_info "Setup complete."
    echo "  Fleet key:   ${FLEET_KEY}"
    echo "  Certificate: ${FLEET_CERT}"
    echo "  SSH config:  ${FLEET_CONFIG}"
    echo ""

    if yq eval '.hosts | length' "${INVENTORY_FILE}" 2>/dev/null | grep -q '^0$'; then
        log_warn "No hosts in inventory yet. Run: scripts/add_host.sh"
    else
        log_info "Test a connection:  ssh <host-name>"
    fi
}

step_ca_keys() {
    log_step "CA keys"
    mkdir -p "${CA_DIR}"

    for keyfile in "${CA_USER_KEY}" "${CA_HOST_KEY}"; do
        local label
        label=$(basename "${keyfile}")
        if [[ ! -f "${keyfile}" ]]; then
            log_warn "Generating ${keyfile} ..."
            log_warn "IMPORTANT: encrypt this private key with SOPS/age before committing."
            ssh-keygen -t ed25519 -f "${keyfile}" -C "${label}" -N ""
            log_info "${label} created."
        else
            log_info "${label} exists."
        fi
    done
}

step_fleet_key() {
    log_step "Fleet user key"

    if [[ ! -f "${FLEET_KEY}" ]]; then
        log_info "Generating ${FLEET_KEY} ..."
        ssh-keygen -t ed25519 -f "${FLEET_KEY}" -C "$(whoami)@fleet" -N ""
        log_info "Fleet key created."
    else
        log_info "Fleet key exists."
    fi
}

step_sign_user_key() {
    log_step "Signing fleet user key (validity: ${CERT_VALIDITY})"

    # Build principal list from all unique users in inventory.
    local principals
    principals=$(yq eval '[.hosts[].user] | unique | join(",")' "${INVENTORY_FILE}" 2>/dev/null || true)
    principals="${principals:-deploy}"
    [[ "$principals" == "null" ]] && principals="deploy"

    log_info "Principals: ${principals}"

    ssh-keygen -s "${CA_USER_KEY}" \
        -I "$(whoami)@fleet" \
        -n "${principals}" \
        -V "${CERT_VALIDITY}" \
        "${FLEET_KEY}.pub"

    local valid_line
    valid_line=$(ssh-keygen -Lf "${FLEET_CERT}" | grep -i "valid:" | xargs)
    log_info "Certificate: ${valid_line}"
}

step_known_hosts() {
    log_step "known_hosts @cert-authority entry"

    [[ ! -f "${KNOWN_HOSTS}" ]] && { touch "${KNOWN_HOSTS}"; chmod 600 "${KNOWN_HOSTS}"; }

    # Generate pattern from inventory: name,address pairs for every host.
    local patterns
    patterns=$(yq eval '[.hosts[] | [.name, .address]] | flatten | join(",")' \
        "${INVENTORY_FILE}" 2>/dev/null || true)
    patterns="${patterns:-}"
    [[ "$patterns" == "null" ]] && patterns=""
    [[ -z "$patterns" ]] && patterns="*.fleet"

    # Remove any existing @cert-authority lines belonging to this CA
    # (matched by the base64 key material — stable across regenerations).
    local ca_b64
    ca_b64=$(awk '{print $3}' "${CA_HOST_KEY}.pub")

    local tmp
    tmp=$(mktemp)
    grep -v "${ca_b64}" "${KNOWN_HOSTS}" > "${tmp}" || true
    mv "${tmp}" "${KNOWN_HOSTS}"

    # Append fresh entry.
    local ca_key_line
    ca_key_line=$(awk '{print $2, $3}' "${CA_HOST_KEY}.pub")
    printf '@cert-authority %s %s\n' "${patterns}" "${ca_key_line}" >> "${KNOWN_HOSTS}"

    log_info "Pattern: ${patterns}"
}

step_render_config() {
    log_step "Rendering fleet_ssh_config"

    python3 "${SCRIPT_DIR}/render_ssh_config.py" \
        --inventory "${INVENTORY_FILE}" \
        --key       "${FLEET_KEY}" \
        --output    "${FLEET_CONFIG}"
}

step_ssh_config_include() {
    log_step "~/.ssh/config Include"

    [[ ! -f "${SSH_CONFIG}" ]] && { touch "${SSH_CONFIG}"; chmod 600 "${SSH_CONFIG}"; }

    local include_line="Include ${FLEET_CONFIG}"

    if grep -qF "${include_line}" "${SSH_CONFIG}" 2>/dev/null; then
        log_info "Include already present."
        return
    fi

    # Include must appear before any Host block to take effect for all hosts.
    local tmp
    tmp=$(mktemp)
    { printf '%s\n\n' "${include_line}"; cat "${SSH_CONFIG}"; } > "${tmp}"
    mv "${tmp}" "${SSH_CONFIG}"
    log_info "Include added to ${SSH_CONFIG}"
}

main "$@"
