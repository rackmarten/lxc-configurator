#!/usr/bin/env bash

# Authorizes a dedicated SSH key that can do one thing on the guest: a clean
# poweroff. The key's authorized_keys line is restricted to a forced command,
# `sudo -n /usr/local/sbin/lifeboat-poweroff`, and a sudoers drop-in lets the
# user run that helper (with no arguments) and nothing else without a
# password. Meant for an emergency shutdown run from another machine that
# should not hold a key with a shell on every guest: any login with the key
# powers the guest off, so never use it for health checks.

# shellcheck disable=SC2034  # MODULE_* metadata is read externally by lib/module.sh after sourcing this file.
MODULE_NAME="poweroff-key"
MODULE_DESCRIPTION="Authorize an SSH key that can only power the guest off"
MODULE_SUPPORTS_DRY_RUN=true
MODULE_REQUIRES_ROOT=true
MODULE_DEPENDS=()

POWEROFF_KEY_HELPER="/usr/local/sbin/lifeboat-poweroff"
# sudo reads sudoers.d in lexical order and the last matching rule wins, so
# the name sorts after the usual ones: a later "<user> ALL=(ALL) ALL" drop-in
# would otherwise ask for a password again.
POWEROFF_KEY_SUDOERS="/etc/sudoers.d/zz-lifeboat-poweroff"
POWEROFF_KEY_OPTIONS="restrict,command=\"sudo -n ${POWEROFF_KEY_HELPER}\""

# The helper prints a marker line first, so the caller can tell "poweroff
# queued" from "ssh worked but sudo didn't", then queues the poweroff without
# waiting for it (--no-block), so the SSH session ends with exit 0 before
# sshd is stopped.
# shellcheck disable=SC2016  # ${SUDO_USER} and $(hostname) are expanded by the helper on the guest.
POWEROFF_KEY_HELPER_CONTENT='#!/bin/sh
# Installed by lxc-configurator'"'"'s poweroff-key module. The poweroff key'"'"'s
# forced command runs this through sudo: a clean poweroff, nothing else.
set -eu
logger -t lifeboat-poweroff "clean poweroff requested by ${SUDO_USER:-root} through the poweroff key" 2>/dev/null || true
echo "lifeboat-poweroff: powering off $(hostname)"
exec systemctl --no-block poweroff'

# One public key line: type, base64 blob, optional comment. No options (the
# module adds its own) and printable ASCII only, since it ends up verbatim
# in authorized_keys.
_poweroff_key_validate() {
    local key="${1:-}"
    # [ -~] is a byte range only in the C locale; under a UTF-8 locale it
    # follows collation order and no longer matches plain letters.
    local LC_ALL=C
    local pattern='^(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa) [A-Za-z0-9+/]+={0,3}( [ -~]*)?$'

    [[ "${key}" =~ ${pattern} ]]
}

# The sudoers drop-in: the helper with no arguments ("" forbids any), as
# root, without a password, for <user> only.
_poweroff_key_sudoers_content() {
    local user="${1:-}"

    printf '%s\n' \
        "# Installed by lxc-configurator's poweroff-key module: ${user} may run the" \
        "# poweroff helper (no arguments) without a password, nothing else." \
        "${user} ALL=(root) NOPASSWD: ${POWEROFF_KEY_HELPER} \"\""
}

# Prints <authorized_keys content> with the restricted line for <key> added.
# Returns 1 (content unchanged, nothing printed) when it is already there,
# and 3 when the key's blob is already authorized some other way (without
# the restriction, or with other options): replacing that line could take
# away the access someone relies on, and keeping it would leave the key
# unrestricted, so that is for a human to sort out.
_poweroff_key_merge() {
    local current="${1:-}"
    local key="${2:-}"
    local type blob rest
    read -r type blob rest <<< "${key}"
    local want="${POWEROFF_KEY_OPTIONS} ${type} ${blob}"
    local line found=0 other=0

    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ " ${line} " == *" ${blob} "* ]] || continue
        if [[ "${line}" == "${want}" || "${line}" == "${want} "* ]]; then
            found=1
        else
            other=1
        fi
    done <<< "${current}"

    ((other)) && return 3
    ((found)) && return 1

    if [[ -n "${current}" ]]; then
        printf '%s\n' "${current%$'\n'}"
    fi
    printf '%s\n' "${POWEROFF_KEY_OPTIONS} ${key}"
}

# Writes <content> to <file> as root:root <mode> unless it already holds
# exactly that. A sudoers file is checked with visudo before it is moved
# into place, so a broken one never reaches /etc/sudoers.d.
_poweroff_key_install_file() {
    local ctid="${1:-}"
    local file="${2:-}"
    local mode="${3:-}"
    local content="${4:-}"
    local check="${5:-}"
    local current=""

    if guest_file_exists "${ctid}" "${file}"; then
        current="$(guest_file_read "${ctid}" "${file}")" || current=""
    fi
    if [[ "${current}" == "${content}" ]]; then
        guest_exec "${ctid}" chown root:root "${file}" &&
            guest_exec "${ctid}" chmod "${mode}" "${file}" || return 1
        log_info "${file} is already in place."
        return 0
    fi

    # sudo skips files in sudoers.d whose name contains a dot, so the staged
    # copy is inert even if a failed run leaves it behind.
    local staged="${file}.new"
    if ! guest_file_write "${ctid}" "${staged}" "${content}" ||
        ! guest_exec "${ctid}" chown root:root "${staged}" ||
        ! guest_exec "${ctid}" chmod "${mode}" "${staged}"; then
        log_error "Failed to write ${staged} in LXC ${ctid}."
        return 1
    fi
    if [[ "${check}" == sudoers ]] && ! guest_exec "${ctid}" visudo -c -q -f "${staged}" >/dev/null 2>&1; then
        guest_exec "${ctid}" rm -f -- "${staged}"
        log_error "visudo rejects the staged ${file} in LXC ${ctid}; nothing was installed."
        return 1
    fi
    if ! guest_exec "${ctid}" mv -f -- "${staged}" "${file}"; then
        log_error "Failed to move ${staged} to ${file} in LXC ${ctid}."
        return 1
    fi
    log_success "Installed ${file}."
}

configure_poweroff_key() {
    local ctid="${1:-}"
    shift || true

    if [[ "${1:-}" == "--help" ]]; then
        configure_poweroff_key_help
        return 1
    fi

    declare -A options=()
    option_parse options "user,key" "$@"

    if [[ -z "${ctid}" ]]; then
        log_error "Poweroff key configuration requires a CTID."
        return 2
    fi

    local user_name key
    user_name="$(option_require options user USER_NAME '')"
    key="$(option_get options key POWEROFF_SSH_KEY '')"

    [[ "${user_name}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fatal "Invalid username '${user_name}'."
    if [[ -z "${key}" ]]; then
        log_error "POWEROFF_SSH_KEY is not set (the public key of the poweroff key, one line)."
        return 2
    fi
    _poweroff_key_validate "${key}" ||
        fatal "POWEROFF_SSH_KEY is not a single public key line (type, key, optional comment, no options)."

    log_info "Configuring the poweroff key for '${user_name}' in LXC ${ctid}..."

    if ! guest_exec "${ctid}" id "${user_name}" >/dev/null 2>&1; then
        log_error "User '${user_name}' does not exist in LXC ${ctid}; run the user module first."
        return 1
    fi
    if ! guest_command_exists "${ctid}" systemctl; then
        log_error "LXC ${ctid} has no systemctl; the poweroff helper needs systemd."
        return 1
    fi
    if ! guest_command_exists "${ctid}" sudo; then
        guest_install_packages "${ctid}" sudo || return 1
    fi

    local home auth current="" merged rc=0
    home="$(guest_user_home "${ctid}" "${user_name}")"
    [[ -n "${home}" ]] || fatal "Could not determine the home directory of '${user_name}'."
    auth="${home}/.ssh/authorized_keys"

    if dry_run_enabled; then
        log_info "[DRY-RUN] Would install ${POWEROFF_KEY_HELPER} (0755): a logged 'systemctl --no-block poweroff'."
        log_info "[DRY-RUN] Would install ${POWEROFF_KEY_SUDOERS} (0440, checked with visudo):"
        _poweroff_key_sudoers_content "${user_name}"
        log_info "[DRY-RUN] Would add to ${auth}, keeping every other line:"
        printf '%s %s\n' "${POWEROFF_KEY_OPTIONS}" "${key}"
        return 0
    fi

    _poweroff_key_install_file "${ctid}" "${POWEROFF_KEY_HELPER}" 0755 "${POWEROFF_KEY_HELPER_CONTENT}" || return 1
    _poweroff_key_install_file "${ctid}" "${POWEROFF_KEY_SUDOERS}" 0440 \
        "$(_poweroff_key_sudoers_content "${user_name}")" sudoers || return 1

    # Both belong to the user, and root reads, writes and chowns them here,
    # so a symlink (to /etc/shadow, say) is refused rather than followed.
    if guest_exec "${ctid}" test -L "${home}/.ssh" || guest_exec "${ctid}" test -L "${auth}"; then
        log_error "${home}/.ssh or ${auth} in LXC ${ctid} is a symlink; left unchanged."
        return 1
    fi
    guest_exec "${ctid}" install -d -m 700 -o "${user_name}" -g "${user_name}" "${home}/.ssh" || return 1
    if guest_file_exists "${ctid}" "${auth}"; then
        current="$(guest_file_read "${ctid}" "${auth}")" || {
            log_error "Failed to read ${auth} in LXC ${ctid}."
            return 1
        }
    fi
    merged="$(_poweroff_key_merge "${current}" "${key}")" || rc=$?
    case "${rc}" in
        0)
            if ! guest_file_write "${ctid}" "${auth}" "${merged}" ||
                ! guest_exec "${ctid}" chmod 600 "${auth}" ||
                ! guest_exec "${ctid}" chown "${user_name}:${user_name}" "${auth}"; then
                log_error "Failed to write ${auth} in LXC ${ctid}."
                return 1
            fi
            log_success "Added the restricted poweroff key to ${auth}."
            ;;
        1)
            log_info "${auth} already has the restricted poweroff key."
            ;;
        *)
            log_error "${auth} in LXC ${ctid} already authorizes this key without the poweroff restriction; use a dedicated key, or remove that line by hand. Left unchanged."
            return 1
            ;;
    esac

    log_success "Poweroff key configured for '${user_name}' in LXC ${ctid}."
}

configure_poweroff_key_help() {
    cat <<'EOF'
Usage: ./configurator.sh module poweroff-key <ctid> [options]

Authorizes a dedicated SSH key for the user that can only power the guest
off cleanly: its authorized_keys line is
  restrict,command="sudo -n /usr/local/sbin/lifeboat-poweroff" <key>
and /etc/sudoers.d/zz-lifeboat-poweroff lets the user run that helper (no
arguments) as root without a password. The helper logs the request and
runs 'systemctl --no-block poweroff'. Every other authorized_keys line is
kept. Any login with the key powers the guest off, so never use it for
health checks.

The user module rewrites authorized_keys from SSH_PUBLIC_KEY, which drops
this line: run poweroff-key again after it.

Options:
  --user <name>   Override USER_NAME.
  --key <line>    Override POWEROFF_SSH_KEY (one public key line).
EOF
}
