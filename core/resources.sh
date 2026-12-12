#!/usr/bin/env bash
# Omega_Proxy — проверка ресурсов VPS и настройка swap перед сборкой компонентов (начало Пункта 2)

# shellcheck disable=SC2034
OMEGA_BUILD_GOMAXPROCS=0

resources_check_and_prepare_swap() {
    local ram_mb swap_mb disk_mb
    ram_mb="$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
    swap_mb="$(awk '/SwapTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
    disk_mb="$(df -Pm / | awk 'NR==2 {print $4}')"

    ui_header "Проверка ресурсов VPS перед установкой Omega_Proxy"
    printf '  Оперативная память (RAM): %d МБ\n' "$ram_mb"
    printf '  Текущий swap:             %d МБ\n' "$swap_mb"
    printf '  Свободно на диске (/):    %d МБ\n\n' "$disk_mb"

    if (( ram_mb < 2048 )); then
        # shellcheck disable=SC2034
        OMEGA_BUILD_GOMAXPROCS=1
        log_info "resources" "Для RAM < 2 ГБ сборка Go-компонентов будет выполняться с GOMAXPROCS=1."
    else
        # shellcheck disable=SC2034
        OMEGA_BUILD_GOMAXPROCS=0
        log_success "resources" "Объём RAM достаточен (${ram_mb} МБ), дополнительный swap не требуется."
        return 0
    fi

    if (( swap_mb >= 1024 )); then
        log_success "resources" "В системе уже активен swap (${swap_mb} МБ) — достаточно для безопасной сборки."
        return 0
    fi

    log_warning "resources" "На VPS менее 2 ГБ RAM и отсутствует достаточный swap. Сборка Caddy (xcaddy), tproxy-server и AmneziaWG DKMS может быть прервана OOM-killer."

    if (( disk_mb < 4096 )); then
        log_warning "resources" "Свободного места на диске (${disk_mb} МБ) недостаточно для безопасного создания 2 ГБ swap (нужно >= 4096 МБ)."
        return 0
    fi

    if ! ui_confirm "Создать защищённый файл подкачки /swapfile (2 ГБ, права 0600, vm.swappiness=10)?" "Y"; then
        log_warning "resources" "Создание swap пропущено по выбору пользователя. Сохраняется риск OOM при сборке."
        return 0
    fi

    if [[ -e /swapfile ]]; then
        log_warning "resources" "Файл /swapfile уже существует, но не активен. Проверьте его вручную."
        return 1
    fi

    log_info "resources" "Создание /swapfile размером 2 ГБ..."
    if ! fallocate -l 2G /swapfile 2>/dev/null; then
        dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
    fi
    chmod 0600 /swapfile
    chown root:root /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile

    if ! grep -Eq '^[[:space:]]*/swapfile[[:space:]]+' /etc/fstab; then
        printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
    fi

    cat > /etc/sysctl.d/99-omega-swap.conf <<'EOF'
# Omega_Proxy — щадящее использование swap
vm.swappiness = 10
EOF
    chmod 0644 /etc/sysctl.d/99-omega-swap.conf
    sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true

    local new_swap
    new_swap="$(awk '/SwapTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
    state_update_jq '.system.swap_configured = true | .system.swap_mb = ($s | tonumber)' --arg s "$new_swap"
    log_success "resources" "Файл подкачки /swapfile активирован (${new_swap} МБ, vm.swappiness=10)."
}
