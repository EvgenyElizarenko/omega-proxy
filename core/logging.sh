#!/usr/bin/env bash
# Omega_Proxy — структурированное логирование (5 уровней), фильтрация секретов, 7-п. отчёт об ошибке

OMEGA_DEBUG="${OMEGA_DEBUG:-0}"
OMEGA_LOG_INITIALIZED=0

log_init() {
    local admin_group="${1:-root}"
    mkdir -p "$OMEGA_LOG_DIR"
    chmod 0750 "$OMEGA_LOG_DIR"
    chown "root:${admin_group}" "$OMEGA_LOG_DIR" 2>/dev/null || chown root:root "$OMEGA_LOG_DIR"

    if [[ ! -f "$OMEGA_LOG_FILE" ]]; then
        install -m 0640 -o root -g root /dev/null "$OMEGA_LOG_FILE"
    fi
    chmod 0640 "$OMEGA_LOG_FILE"
    chown "root:${admin_group}" "$OMEGA_LOG_FILE" 2>/dev/null || chown root:root "$OMEGA_LOG_FILE"
    OMEGA_LOG_INITIALIZED=1
}

# Редактирование потенциальных секретов перед записью в лог
log_redact() {
    local input="$1"
    printf '%s' "$input" | sed -E \
        -e 's/(password|passwd|secret|token|credential|key)[[:space:]]*[:=][[:space:]]*[^[:space:],;"]+/\1=[REDACTED]/Ig' \
        -e 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[UUID-REDACTED]/g' \
        -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----[^-]*-----END [A-Z ]*PRIVATE KEY-----/[PRIVATE-KEY-REDACTED]/g' \
        -e 's/\b[0-9a-fA-F]{32,}\b/[HEX-REDACTED]/g' \
        -e 's|tt://\?[A-Za-z0-9_=-]+|tt://?[TT-URI-REDACTED]|g'
}

_log_write() {
    local level="$1"
    local module="$2"
    local raw_msg="$3"
    local msg ts color reset="\033[0m"

    msg="$(log_redact "$raw_msg")"
    ts="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

    case "$level" in
        INFO)    color="\033[0;36m" ;;
        SUCCESS) color="\033[0;32m" ;;
        WARNING) color="\033[0;33m" ;;
        ERROR)   color="\033[0;31m" ;;
        DEBUG)   color="\033[0;90m" ;;
        *)       color="\033[0m" ;;
    esac

    if [[ "$OMEGA_LOG_INITIALIZED" -eq 1 && -w "$OMEGA_LOG_FILE" ]]; then
        printf '[%s] [%s] [%s] %s\n' "$ts" "$level" "$module" "$msg" >> "$OMEGA_LOG_FILE"
    fi

    if [[ "$level" == "DEBUG" && "$OMEGA_DEBUG" != "1" ]]; then
        return 0
    fi

    if [[ "$level" == "ERROR" || "$level" == "WARNING" ]]; then
        printf '%b[%s]%b %s\n' "$color" "$level" "$reset" "$msg" >&2
    else
        printf '%b[%s]%b %s\n' "$color" "$level" "$reset" "$msg"
    fi
}

log_info()    { _log_write "INFO"    "${1:-core}" "${2:-}"; }
log_success() { _log_write "SUCCESS" "${1:-core}" "${2:-}"; }
log_warning() { _log_write "WARNING" "${1:-core}" "${2:-}"; }
log_error()   { _log_write "ERROR"   "${1:-core}" "${2:-}"; }
log_debug()   { _log_write "DEBUG"   "${1:-core}" "${2:-}"; }

# 7-пунктовый структурированный отчёт об ошибке (п. 14 ТЗ)
log_error_report() {
    local stage="$1"
    local operation="$2"
    local reason="$3"
    local changes="$4"
    local rollback_status="$5"
    local system_state="$6"
    local recovery_steps="$7"

    local report
    report="$(cat <<EOF
========================================================================
ОШИБКА ВЫПОЛНЕНИЯ OMEGA_PROXY
========================================================================
1. Этап:                    ${stage}
2. Операция:                ${operation}
3. Установленная причина:   ${reason}
4. Выполненные изменения:   ${changes}
5. Автоматический откат:    ${rollback_status}
6. Текущее состояние ОС:    ${system_state}
7. Действия восстановления: ${recovery_steps}
========================================================================
EOF
)"
    printf '\033[0;31m%s\033[0m\n' "$(log_redact "$report")" >&2
    if [[ "$OMEGA_LOG_INITIALIZED" -eq 1 && -w "$OMEGA_LOG_FILE" ]]; then
        printf '%s\n' "$(log_redact "$report")" >> "$OMEGA_LOG_FILE"
    fi
}

setup_logrotate() {
    local admin_group="${1:-root}"
    cat > /etc/logrotate.d/omega-proxy <<EOF
${OMEGA_LOG_FILE} {
    weekly
    rotate 8
    compress
    delaycompress
    missingok
    notifempty
    create 0640 root ${admin_group}
}
EOF
    chmod 0644 /etc/logrotate.d/omega-proxy
}
