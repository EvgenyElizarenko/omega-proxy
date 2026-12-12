#!/usr/bin/env bash
# Omega_Proxy — атомарное управление JSON-состоянием (jq)

state_ensure_dirs() {
    local admin_group="${1:-root}"
    mkdir -p "$OMEGA_ETC_DIR" "$OMEGA_SECRETS_DIR" "$OMEGA_KEYS_DIR" \
             "$OMEGA_STATE_DIR" "$OMEGA_BACKUP_DIR" "$OMEGA_WWW_DIR"

    chmod 0750 "$OMEGA_ETC_DIR" "$OMEGA_STATE_DIR"
    chmod 0700 "$OMEGA_SECRETS_DIR" "$OMEGA_KEYS_DIR" "$OMEGA_BACKUP_DIR"
    chmod 0755 /var/www "$OMEGA_WWW_DIR"
    chown root:root /var/www

    chown root:root "$OMEGA_ETC_DIR" "$OMEGA_SECRETS_DIR" "$OMEGA_KEYS_DIR" \
                    "$OMEGA_STATE_DIR" "$OMEGA_BACKUP_DIR" "$OMEGA_WWW_DIR"
    chown "root:${admin_group}" "$OMEGA_STATE_DIR" 2>/dev/null || true
}

state_init_file() {
    command -v jq >/dev/null 2>&1 || return 0

    if [[ -f "$OMEGA_STATE_FILE" ]] && jq empty "$OMEGA_STATE_FILE" >/dev/null 2>&1; then
        local admin_group
        admin_group="$(jq -r '.init.admin_user // empty' "$OMEGA_STATE_FILE" 2>/dev/null || true)"
        state_ensure_dirs "${admin_group:-root}"
        return 0
    fi

    state_ensure_dirs "root"

    local now tmp
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp="$(mktemp "${OMEGA_STATE_DIR}/.state.XXXXXX")"
    chmod 0640 "$tmp"

    jq -n \
        --argjson schema "$OMEGA_SCHEMA_VERSION" \
        --arg ver "$OMEGA_VERSION" \
        --arg now "$now" \
        '{
            schema_version: $schema,
            omega_version: $ver,
            created_at: $now,
            updated_at: $now,
            init: {
                status: "not_started",
                admin_user: "",
                ssh_port: 22,
                ipv6_disabled: false,
                reboot_required: false,
                postboot_verified: false,
                postboot_report: "",
                completed_steps: []
            },
            proxy: {
                installed: false,
                components: {}
            }
        }' > "$tmp"

    jq empty "$tmp"
    mv -f "$tmp" "$OMEGA_STATE_FILE"
    chown root:root "$OMEGA_STATE_FILE"
    chmod 0640 "$OMEGA_STATE_FILE"
}

state_get() {
    local jq_expr="$1"
    local default_val="${2:-}"

    if ! command -v jq >/dev/null 2>&1 || [[ ! -f "$OMEGA_STATE_FILE" ]]; then
        printf '%s' "$default_val"
        return 0
    fi

    local val
    val="$(jq -r "${jq_expr} // empty" "$OMEGA_STATE_FILE" 2>/dev/null || true)"
    if [[ -z "$val" ]]; then
        printf '%s' "$default_val"
    else
        printf '%s' "$val"
    fi
}

state_update_jq() {
    local jq_filter="$1"
    shift
    command -v jq >/dev/null 2>&1 || return 1
    state_init_file

    local now tmp admin_group
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    admin_group="$(state_get '.init.admin_user' 'root')"
    [[ -n "$admin_group" ]] || admin_group="root"

    tmp="$(mktemp "${OMEGA_STATE_DIR}/.state.XXXXXX")"
    chmod 0640 "$tmp"

    if ! jq --arg now "$now" "$@" "(${jq_filter}) | .updated_at = \$now" "$OMEGA_STATE_FILE" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi

    if ! jq empty "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        return 1
    fi

    chown "root:${admin_group}" "$tmp" 2>/dev/null || chown root:root "$tmp"
    chmod 0640 "$tmp"
    mv -f "$tmp" "$OMEGA_STATE_FILE"
}

state_mark_init_step() {
    local step_name="$1"
    state_update_jq 'if (.init.completed_steps | index($step)) then . else .init.completed_steps += [$step] end' \
        --arg step "$step_name"
}

state_has_init_step() {
    local step_name="$1"
    if ! command -v jq >/dev/null 2>&1 || [[ ! -f "$OMEGA_STATE_FILE" ]]; then
        return 1
    fi
    jq -e --arg step "$step_name" '.init.completed_steps | index($step) != null' "$OMEGA_STATE_FILE" >/dev/null 2>&1
}
