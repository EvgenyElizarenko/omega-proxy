#!/usr/bin/env bash
# Omega_Proxy — эксклюзивная блокировка экземпляра (flock) и защита временного каталога

lock_acquire() {
    mkdir -p "$OMEGA_RUN_DIR"
    chmod 0700 "$OMEGA_RUN_DIR"
    chown root:root "$OMEGA_RUN_DIR"

    exec 200>"$OMEGA_LOCK_FILE"
    chmod 0600 "$OMEGA_LOCK_FILE"
    if ! flock -n 200; then
        log_error "lock" "Обнаружен другой запущенный экземпляр ${OMEGA_APP_NAME}. Одновременный запуск запрещён."
        exit 1
    fi
    printf '%d\n' "$$" >&200
}

lock_release() {
    if [[ -e /proc/$$/fd/200 ]]; then
        flock -u 200 2>/dev/null || true
        exec 200>&- 2>/dev/null || true
    fi
}
