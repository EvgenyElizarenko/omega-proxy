#!/usr/bin/env bash
# Omega_Proxy — транзакционное применение изменений (staging + snapshot + trap-откат + health-check)

TX_ACTIVE=0
TX_OP=""
TX_STAGE_DIR=""
TX_BACKUP_ID=""
TX_SERVICES=()

tx_begin() {
    local op_name="$1"
    shift || true

    if [[ "$TX_ACTIVE" -eq 1 ]]; then
        log_error "tx" "Попытка открыть вложенную транзакцию '${op_name}' при активной '${TX_OP}'."
        return 1
    fi

    TX_OP="$op_name"
    TX_SERVICES=("$@")
    mkdir -p "$OMEGA_RUN_DIR" && chmod 0750 "$OMEGA_RUN_DIR"
    TX_STAGE_DIR="$(mktemp -d "${OMEGA_RUN_DIR}/stage.${op_name}.XXXXXX")" || return 1
    [[ -n "$TX_STAGE_DIR" && -d "$TX_STAGE_DIR" ]] || { log_error "tx" "Не удалось создать staging-каталог транзакции."; return 1; }
    chmod 0700 "$TX_STAGE_DIR"
    TX_BACKUP_ID=""

    if ! backup_create "pre-${op_name}" TX_BACKUP_ID; then
        rm -rf "$TX_STAGE_DIR"
        TX_STAGE_DIR=""
        log_error "tx" "Не удалось создать снимок перед транзакцией '${op_name}'. Операция прервана."
        return 1
    fi

    TX_ACTIVE=1
    log_info "tx" "Транзакция '${TX_OP}' открыта (staging: ${TX_STAGE_DIR}, снимок: ${TX_BACKUP_ID})."
}

tx_stage_dir() {
    printf '%s' "$TX_STAGE_DIR"
}

tx_commit() {
    if [[ "$TX_ACTIVE" -ne 1 ]]; then
        return 0
    fi
    rm -rf "$TX_STAGE_DIR"
    log_success "tx" "Транзакция '${TX_OP}' успешно зафиксирована."
    TX_ACTIVE=0
    TX_OP=""
    TX_STAGE_DIR=""
    TX_BACKUP_ID=""
    TX_SERVICES=()
}

tx_rollback() {
    local reason="${1:-Непредвиденная ошибка выполнения}"
    if [[ "$TX_ACTIVE" -ne 1 ]]; then
        return 0
    fi

    local op="$TX_OP"
    local bak="$TX_BACKUP_ID"
    local svcs=("${TX_SERVICES[@]}")

    log_warning "tx" "Запуск автоматического отката транзакции '${op}' (причина: ${reason})..."
    rm -rf "$TX_STAGE_DIR"

    local rb_status="Выполнен успешно (снимок ${bak})"
    if [[ -n "$bak" ]]; then
        if ! backup_restore "$bak"; then
            rb_status="ОШИБКА ВОССТАНОВЛЕНИЯ из снимка ${bak}"
        else
            systemctl daemon-reload 2>/dev/null || true
            if (( ${#svcs[@]} > 0 )); then
                local svc unit
                for svc in "${svcs[@]}"; do
                    unit="${svc%.service}.service"
                    if systemctl cat "$unit" >/dev/null 2>&1; then
                        systemctl enable "$unit" >/dev/null 2>&1 || true
                        systemctl restart "$unit" 2>/dev/null || true
                    fi
                done
                if systemctl cat nftables.service >/dev/null 2>&1; then
                    systemctl restart nftables.service 2>/dev/null || true
                fi
            elif declare -F backup_restart_restored_services >/dev/null 2>&1; then
                backup_restart_restored_services
            fi
        fi
    else
        rb_status="Снимок отсутствовал — очищен только staging"
    fi

    TX_ACTIVE=0
    TX_OP=""
    TX_STAGE_DIR=""
    TX_BACKUP_ID=""
    TX_SERVICES=()

    log_error_report \
        "Транзакция: ${op}" \
        "Применение изменений инфраструктуры" \
        "$reason" \
        "Временный staging очищен; изменённые конфигурации откачены" \
        "$rb_status" \
        "Восстановлено предыдущее рабочее состояние" \
        "Проверьте /var/log/omega-proxy/omega-proxy.log и устраните причину перед повтором."
}

tx_verify_service() {
    local svc="$1"
    local retries="${2:-5}"
    local i
    for (( i = 1; i <= retries; i++ )); do
        if systemctl is-active --quiet "${svc}.service"; then
            return 0
        fi
        sleep 1
    done
    log_error "tx" "Служба '${svc}.service' не перешла в состояние active."
    journalctl -u "${svc}.service" -n 20 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
    return 1
}

tx_verify_tcp_port() {
    local port="$1"
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\])${port}$"
}

tx_verify_udp_port() {
    local port="$1"
    ss -ulnH 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\])${port}$"
}

tx_verify_unix_socket() {
    local sock="$1"
    [[ -S "$sock" ]]
}
