#!/usr/bin/env bash
# Omega_Proxy — системные проверки (ОС, ресурсы, ядро, сеть, IPv4/IPv6, целостность)

OMEGA_OS_ID=""
OMEGA_OS_VERSION=""
OMEGA_OS_CODENAME=""
OMEGA_ARCH=""
OMEGA_KERNEL=""
OMEGA_PRIMARY_IPV4=""
# shellcheck disable=SC2034
OMEGA_HAS_IPV6=0

check_root_privileges() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_error "checks" "Скрипт должен выполняться с правами администратора (через sudo или root)."
        exit 1
    fi
}

check_supported_os() {
    if [[ ! -r /etc/os-release ]]; then
        log_error "checks" "Не найден /etc/os-release — невозможно определить ОС."
        return 1
    fi

    # Безопасное извлечение без source произвольного файла
    OMEGA_OS_ID="$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2}' /etc/os-release)"
    OMEGA_OS_VERSION="$(awk -F= '$1=="VERSION_ID"{gsub(/"/,"",$2); print $2}' /etc/os-release)"
    OMEGA_OS_CODENAME="$(awk -F= '$1=="VERSION_CODENAME"{gsub(/"/,"",$2); print $2}' /etc/os-release)"

    if [[ "$OMEGA_OS_ID" == "debian" && ( "$OMEGA_OS_VERSION" == "13" || "$OMEGA_OS_CODENAME" == "trixie" ) ]]; then
        log_info "checks" "ОС подтверждена: Debian 13 (${OMEGA_OS_CODENAME:-trixie})."
        return 0
    fi

    if [[ "$OMEGA_OS_ID" == "ubuntu" && "$OMEGA_OS_VERSION" == "24.04" ]]; then
        log_info "checks" "ОС подтверждена: Ubuntu 24.04 LTS (${OMEGA_OS_CODENAME:-noble})."
        return 0
    fi

    log_error "checks" "Неподдерживаемая ОС: ${OMEGA_OS_ID} ${OMEGA_OS_VERSION} (${OMEGA_OS_CODENAME}). Поддерживаются только Debian 13 и Ubuntu 24.04 LTS."
    return 1
}

check_arch_and_kernel() {
    local machine
    machine="$(uname -m)"
    case "$machine" in
        x86_64)  OMEGA_ARCH="amd64" ;;
        aarch64) OMEGA_ARCH="arm64" ;;
        *)
            log_error "checks" "Неподдерживаемая архитектура CPU: ${machine}. Поддерживаются x86_64 и aarch64."
            return 1
            ;;
    esac
    OMEGA_KERNEL="$(uname -r)"
    log_info "checks" "Архитектура: ${machine} (${OMEGA_ARCH}), ядро: ${OMEGA_KERNEL}."
}

check_resources() {
    local ram_mb disk_mb
    ram_mb="$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
    disk_mb="$(df -Pm / | awk 'NR==2 {print $4}')"

    log_info "checks" "Ресурсы системы: RAM=${ram_mb} МБ, свободно на /=${disk_mb} МБ."

    if (( ram_mb < OMEGA_MIN_RAM_MB )); then
        log_error "checks" "Недостаточно оперативной памяти (${ram_mb} МБ). Требуется не менее ${OMEGA_MIN_RAM_MB} МБ."
        return 1
    elif (( ram_mb < OMEGA_WARN_RAM_MB )); then
        log_warning "checks" "Низкий объём RAM (${ram_mb} МБ). Рекомендуется от ${OMEGA_WARN_RAM_MB} МБ для стабильной работы полного стека."
    fi

    if (( disk_mb < OMEGA_MIN_DISK_MB )); then
        log_error "checks" "Недостаточно свободного места на диске (${disk_mb} МБ). Требуется не менее ${OMEGA_MIN_DISK_MB} МБ."
        return 1
    fi
}

check_network_and_ip() {
    local default_dev
    default_dev="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"

    if [[ -n "$default_dev" ]]; then
        OMEGA_PRIMARY_IPV4="$(ip -4 -o addr show dev "$default_dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
    fi

    if [[ -z "$OMEGA_PRIMARY_IPV4" ]]; then
        log_warning "checks" "Глобальный IPv4-адрес на основном интерфейсе не обнаружен."
    else
        log_info "checks" "Основной интерфейс: ${default_dev}, IPv4: ${OMEGA_PRIMARY_IPV4}."
    fi

    # Проверка доступности DNS и внешней сети по IPv4
    if getent ahostsv4 deb.debian.org >/dev/null 2>&1 || getent ahostsv4 archive.ubuntu.com >/dev/null 2>&1; then
        log_info "checks" "DNS и сетевая связность IPv4 доступны."
    else
        log_error "checks" "Не удалось выполнить DNS-разрешение по IPv4. Проверьте сеть и /etc/resolv.conf."
        return 1
    fi

    # Проверка наличия активного IPv6 в системе
    # shellcheck disable=SC2034
    OMEGA_HAS_IPV6=0
    if [[ -d /proc/sys/net/ipv6 ]]; then
        local all_dis def_dis lo_dis active_v6
        all_dis="$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)"
        def_dis="$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null || echo 1)"
        lo_dis="$(cat /proc/sys/net/ipv6/conf/lo/disable_ipv6 2>/dev/null || echo 1)"
        active_v6="$(ip -6 addr show 2>/dev/null | grep -c 'inet6 ' || true)"
        if [[ "$all_dis" != "1" || "$def_dis" != "1" || "$lo_dis" != "1" || "$active_v6" -gt 0 ]]; then
            # shellcheck disable=SC2034
            OMEGA_HAS_IPV6=1
            log_warning "checks" "В системе обнаружен активный IPv6 (адресов: ${active_v6}). Будет отключён на Этапе 1."
        else
            log_info "checks" "IPv6 в системе уже отключён."
        fi
    else
        log_info "checks" "Стек IPv6 отсутствует в ядре (/proc/sys/net/ipv6 не существует)."
    fi
}

check_port_in_use() {
    local port="$1"
    ss -tulnH 2>/dev/null | awk '{print $5}' | grep -Eq "(:|\])${port}$"
}

verify_script_integrity() {
    local root_dir="$1"
    local sums_file="${root_dir}/SHA256SUMS"

    if declare -F _omega_verify_loaded_manifest >/dev/null 2>&1; then
        if ! _omega_verify_loaded_manifest "$root_dir"; then
            log_error_report \
                "Инициализация" \
                "Проверка целостности SHA-256 загруженных модулей ${OMEGA_APP_NAME}" \
                "Несовпадение контрольных сумм одного из модулей в ${root_dir} со встроенным манифестом" \
                "Изменения не вносились" \
                "Не требуется" \
                "Выполнение остановлено для защиты от запуска модифицированного кода" \
                "Удалите повреждённый модуль в ${root_dir} и перезапустите omega-proxy.sh для повторной загрузки с GitHub."
            return 1
        fi
    fi

    if [[ ! -f "$sums_file" ]]; then
        log_debug "checks" "Локальный манифест ${sums_file} отсутствует — используется проверка встроенного манифеста."
        return 0
    fi

    if grep -Eq ' [ *](patch|docs|scripts)/| [ *]RELEASE\.txt$' "$sums_file" && [[ ! -d "${root_dir}/patch" ]]; then
        log_debug "checks" "Обнаружен полный манифест репозитория без каталога patch/ — проверка выполнена по встроенному манифесту."
        return 0
    fi

    if ! ( cd "$root_dir" && sha256sum -c --strict --quiet "$sums_file" ); then
        log_error_report \
            "Инициализация" \
            "Проверка целостности SHA-256 файлов ${OMEGA_APP_NAME}" \
            "Несовпадение контрольных сумм или повреждение одного из файлов в ${root_dir}" \
            "Изменения не вносились" \
            "Не требуется" \
            "Выполнение остановлено для защиты от запуска модифицированного кода" \
            "Проверьте целостность файлов через (cd ${root_dir} && sha256sum -c SHA256SUMS) и восстановите оригинал."
        return 1
    fi

    log_debug "checks" "Проверка целостности SHA-256 пройдена успешно."
    return 0
}
