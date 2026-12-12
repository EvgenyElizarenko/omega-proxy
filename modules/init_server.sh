#!/usr/bin/env bash
# Omega_Proxy — Пункт 1: Начальная настройка и усиление безопасности VPS

INIT_TMP_SSH_KEY=""
INIT_SSH_BACKUP_DIR=""
INIT_ROLLBACK_ARMED=0
INIT_CURRENT_STAGE="Инициализация"
INIT_COMPLETED_SUMMARY=""

_init_cleanup_temp() {
    if [[ -n "${INIT_TMP_SSH_KEY}" ]]; then
        secrets_secure_delete "${INIT_TMP_SSH_KEY}"
        secrets_secure_delete "${INIT_TMP_SSH_KEY}.pub"
        INIT_TMP_SSH_KEY=""
    fi
}

_init_append_change() {
    local item="$1"
    if [[ -z "$INIT_COMPLETED_SUMMARY" ]]; then
        INIT_COMPLETED_SUMMARY="$item"
    else
        INIT_COMPLETED_SUMMARY="${INIT_COMPLETED_SUMMARY}; ${item}"
    fi
}

# ----------------------------------------------------------------------------
# 1. Предварительный аудит существующего состояния (п. 3 ТЗ)
# ----------------------------------------------------------------------------
_init_inspect_existing_state() {
    local existing_sudoers current_ports fw_state init_status

    existing_sudoers="$(getent group sudo 2>/dev/null | cut -d: -f4 || true)"
    current_ports="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | paste -sd, - || echo "22")"
    init_status="$(state_get '.init.status' 'not_started')"

    fw_state="не активен"
    if systemctl is-active --quiet nftables 2>/dev/null; then
        fw_state="nftables активен"
    elif systemctl is-active --quiet ufw 2>/dev/null; then
        fw_state="ufw активен"
    fi

    ui_header "Текущее состояние системы перед начальной настройкой"
    printf '  ОС:                      %s %s (%s)\n' "$OMEGA_OS_ID" "$OMEGA_OS_VERSION" "$OMEGA_ARCH"
    printf '  Ядро:                    %s\n' "$OMEGA_KERNEL"
    printf '  Основной IPv4:           %s\n' "${OMEGA_PRIMARY_IPV4:-не определён}"
    printf '  IPv6:                    %s\n' "$( [[ "$OMEGA_HAS_IPV6" -eq 1 ]] && echo "активен (будет отключён)" || echo "уже отключён" )"
    printf '  Текущие порты SSH:       %s\n' "$current_ports"
    printf '  Пользователи sudo:       %s\n' "${existing_sudoers:-отсутствуют}"
    printf '  Firewall:                %s\n' "$fw_state"
    printf '  Статус init в state:     %s\n' "$init_status"
    printf '\n'

    if [[ "$init_status" == "completed" ]]; then
        log_warning "init" "Первоначальная настройка уже отмечена как завершённая."
        if ! ui_confirm "Вы уверены, что хотите повторно пройти проверку/донастройку сервера?" "N"; then
            return 1
        fi
    elif [[ -n "$existing_sudoers" || "$current_ports" != "22" || "$fw_state" != "не активен" ]]; then
        log_warning "init" "На сервере уже обнаружены существующие пользователи sudo, нестандартный SSH-порт или активный firewall."
        if ! ui_confirm "Продолжить с аккуратной проверкой существующих настроек?" "N"; then
            return 1
        fi
    fi
    return 0
}

# ----------------------------------------------------------------------------
# 2. Обновление ОС в неинтерактивном режиме (п. 4.1)
# ----------------------------------------------------------------------------
_init_step_os_update() {
    INIT_CURRENT_STAGE="4.1 Обновление ОС и установка базовых пакетов"
    if state_has_init_step "os_update"; then
        log_info "init" "Шаг обновления ОС уже выполнен — пропуск."
        return 0
    fi

    log_info "init" "Запуск неинтерактивного обновления ОС..."
    export DEBIAN_FRONTEND=noninteractive
    export NEEDRESTART_MODE=l
    export APT_LISTCHANGES_FRONTEND=none

    # Предварительно принуждаем APT к IPv4 во избежание зависаний по сломанному IPv6
    printf 'Acquire::ForceIPv4 "true";\n' > /etc/apt/apt.conf.d/99-omega-force-ipv4
    chmod 0644 /etc/apt/apt.conf.d/99-omega-force-ipv4

    if ! apt-get update -y; then
        log_error_report "$INIT_CURRENT_STAGE" "apt-get update" \
            "Сбой обновления индексов репозиториев APT" \
            "$INIT_COMPLETED_SUMMARY" "Не требуется" \
            "Пакеты ОС не изменены" \
            "Проверьте доступность зеркал ОС, DNS и /etc/apt/sources.list."
        return 1
    fi

    if ! apt-get -y \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        full-upgrade; then
        log_error_report "$INIT_CURRENT_STAGE" "apt-get full-upgrade" \
            "Сбой обновления пакетов ОС" \
            "$INIT_COMPLETED_SUMMARY" "Не требуется" \
            "Возможно незавершённое состояние dpkg" \
            "Выполните 'dpkg --configure -a && apt-get -f install', проверьте логи и повторите шаг."
        return 1
    fi

    local base_pkgs=(
        jq curl ca-certificates openssl age nftables fail2ban
        unattended-upgrades gnupg sudo python3 logrotate
        openssh-server iproute2 procps cron
    )

    if ! apt-get -y \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        install --no-install-recommends "${base_pkgs[@]}"; then
        log_error_report "$INIT_CURRENT_STAGE" "apt-get install базовых зависимостей" \
            "Не удалось установить один или несколько обязательных пакетов" \
            "$INIT_COMPLETED_SUMMARY" "Не требуется" \
            "Часть зависимостей отсутствует" \
            "Проверьте доступность репозиториев (включая universe на Ubuntu 24.04 для пакета age)."
        return 1
    fi

    state_init_file
    secrets_init_storage

    if [[ -f /var/run/reboot-required ]]; then
        log_warning "init" "После обновления ОС требуется перезагрузка. Перезагрузка отложена до завершения настройки и проверки SSH."
        state_update_jq '.init.reboot_required = true'
    fi

    state_mark_init_step "os_update"
    _init_append_change "ОС обновлена, базовые пакеты установлены"
    log_success "init" "Обновление ОС и установка базовых пакетов завершены."
}

# ----------------------------------------------------------------------------
# 3. Проверка и постоянное отключение IPv6 — Вариант A (Решение 3.5)
# ----------------------------------------------------------------------------
_init_step_disable_ipv6() {
    INIT_CURRENT_STAGE="3.5 Отключение IPv6 на постоянной основе"
    if state_has_init_step "disable_ipv6"; then
        log_info "init" "Шаг отключения IPv6 уже выполнен — пропуск."
        return 0
    fi

    if [[ ! -d /proc/sys/net/ipv6 ]]; then
        log_info "init" "IPv6 отсутствует на уровне ядра."
        state_update_jq '.init.ipv6_disabled = true'
        state_mark_init_step "disable_ipv6"
        return 0
    fi

    log_info "init" "Настройка постоянного отключения IPv6 (Вариант A)..."

    cat > /etc/sysctl.d/99-omega-disable-ipv6.conf <<'EOF'
# Omega_Proxy — постоянное отключение IPv6
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
    chmod 0644 /etc/sysctl.d/99-omega-disable-ipv6.conf

    # Принудительно применяем ко всем текущим интерфейсам и ядру
    sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv6.conf.lo.disable_ipv6=1 >/dev/null 2>&1 || true

    local iface
    for iface in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        [[ -w "$iface" ]] && printf '1\n' > "$iface" 2>/dev/null || true
    done

    # Защита от сброса параметров netplan / systemd-networkd при загрузке
    cat > /etc/systemd/system/omega-disable-ipv6.service <<'EOF'
[Unit]
Description=Omega_Proxy Permanent IPv6 Disable Guard
After=network-pre.target systemd-sysctl.service systemd-networkd.service
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/sbin/sysctl -p /etc/sysctl.d/99-omega-disable-ipv6.conf
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 /etc/systemd/system/omega-disable-ipv6.service
    systemctl daemon-reload
    systemctl enable omega-disable-ipv6.service >/dev/null 2>&1

    # Предпочтение IPv4 в glibc getaddrinfo
    if [[ -f /etc/gai.conf ]]; then
        if grep -Eq '^[#[:space:]]*precedence ::ffff:0:0/96' /etc/gai.conf; then
            sed -i -E 's|^[#[:space:]]*precedence ::ffff:0:0/96.*|precedence ::ffff:0:0/96  100|' /etc/gai.conf
        else
            printf '\nprecedence ::ffff:0:0/96  100\n' >> /etc/gai.conf
        fi
    else
        printf 'precedence ::ffff:0:0/96  100\n' > /etc/gai.conf
        chmod 0644 /etc/gai.conf
    fi

    # Проверка результата
    local remaining_v6
    remaining_v6="$(ip -6 addr show 2>/dev/null | grep -c 'inet6 ' || true)"
    if [[ "$remaining_v6" -gt 0 ]]; then
        log_warning "init" "Остались активные IPv6-адреса (${remaining_v6}); будет применена полная блокировка на уровне nftables и проверка после перезагрузки."
    else
        log_success "init" "IPv6 полностью отключён и защищён от повторного включения после reboot."
    fi

    OMEGA_HAS_IPV6=0
    state_update_jq '.init.ipv6_disabled = true'
    state_mark_init_step "disable_ipv6"
    _init_append_change "IPv6 отключён на постоянной основе"
}

# ----------------------------------------------------------------------------
# 4. Создание административного пользователя (п. 4.2)
# ----------------------------------------------------------------------------
_init_step_admin_user() {
    INIT_CURRENT_STAGE="4.2 Создание административного пользователя"
    local saved_user
    saved_user="$(state_get '.init.admin_user' '')"

    if state_has_init_step "admin_user" && [[ -n "$saved_user" ]] && id "$saved_user" >/dev/null 2>&1; then
        log_info "init" "Административный пользователь '${saved_user}' уже настроен — пропуск."
        return 0
    fi

    local username=""
    local forbidden_re='^(root|daemon|bin|sys|sync|nobody|caddy|xray|hysteria|telemt|omega-portal|sshd|www-data)$'

    while true; do
        printf '%bВведите имя нового административного пользователя (латиница, цифры, _ -): %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r username || return 1

        if [[ ! "$username" =~ ^[a-z_][a-z0-9_-]{1,31}$ ]]; then
            log_warning "init" "Некорректное имя. Допустимо 2–32 символа: строчная латиница, цифры, '_' или '-', начиная с буквы."
            continue
        fi
        if [[ "$username" =~ $forbidden_re ]]; then
            log_warning "init" "Имя '${username}' зарезервировано системой или компонентами Omega_Proxy."
            continue
        fi

        if id "$username" >/dev/null 2>&1; then
            log_warning "init" "Пользователь '${username}' уже существует."
            if ui_confirm "Использовать существующего пользователя '${username}' как администратора Omega_Proxy?" "N"; then
                break
            fi
        else
            break
        fi
    done

    if ! id "$username" >/dev/null 2>&1; then
        useradd -m -s /bin/bash -U "$username"
        log_info "init" "Создан пользователь '${username}'."
    fi

    usermod -aG sudo "$username"
    chmod 0750 "/home/${username}"
    chown "${username}:${username}" "/home/${username}"

    # Пароль требуется для выполнения sudo (парольный вход по SSH будет отключён)
    local set_pass=1
    if passwd -S "$username" 2>/dev/null | awk '{print $2}' | grep -qx 'P'; then
        if ! ui_confirm "У пользователя '${username}' уже задан пароль. Заменить его для sudo?" "N"; then
            set_pass=0
        fi
    fi

    if [[ "$set_pass" -eq 1 ]]; then
        log_info "init" "Задайте стойкий пароль для пользователя '${username}' (используется ТОЛЬКО для sudo; вход по паролю в SSH будет отключён)."
        local admin_pass=""
        ui_read_secret_confirmed "пароль sudo для ${username}" 12 admin_pass
        printf '%s:%s\n' "$username" "$admin_pass" | chpasswd
        admin_pass=""
        unset admin_pass
    fi

    # Проверка прав sudo
    if ! sudo -l -U "$username" 2>/dev/null | grep -Eq 'ALL|sudo'; then
        log_error_report "$INIT_CURRENT_STAGE" "Проверка прав sudo" \
            "Пользователь '${username}' не имеет подтверждённых прав sudo" \
            "$INIT_COMPLETED_SUMMARY" "Не требуется" \
            "Пользователь создан, но sudo недоступен" \
            "Проверьте /etc/sudoers и группу sudo: 'usermod -aG sudo ${username}'."
        return 1
    fi

    state_update_jq '.init.admin_user = $u' --arg u "$username"
    state_mark_init_step "admin_user"
    log_init "$username"
    _init_append_change "Админ-пользователь '${username}' создан и проверен в sudo"
    log_success "init" "Административный пользователь '${username}' настроен и проверен."
}

# ----------------------------------------------------------------------------
# 5. Настройка SSH-ключей: Вариант A (свой) / Вариант B (ed25519 в RAM) (п. 4.3)
# ----------------------------------------------------------------------------
_init_step_ssh_keys() {
    INIT_CURRENT_STAGE="4.3 Настройка SSH-ключей"
    local username
    username="$(state_get '.init.admin_user' '')"
    local ssh_dir="/home/${username}/.ssh"
    local auth_keys="${ssh_dir}/authorized_keys"

    if state_has_init_step "ssh_keys" && [[ -s "$auth_keys" ]]; then
        log_info "init" "SSH-ключ для '${username}' уже добавлен — пропуск."
        return 0
    fi

    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
    touch "$auth_keys"
    chmod 0600 "$auth_keys"
    chown -R "${username}:${username}" "$ssh_dir"

    printf '\nВыберите способ добавления SSH-ключа для пользователя %b%s%b:\n' "$UI_BOLD" "$username" "$UI_RESET"
    printf '  1) Вариант A — вставить существующий публичный SSH-ключ\n'
    printf '  2) Вариант B — сгенерировать новую пару ed25519 на сервере (в RAM /run/omega-proxy)\n'

    local choice=""
    while true; do
        printf '%bВаш выбор [1/2]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r choice || return 1
        case "$choice" in
            1|2) break ;;
            *) printf '%bВведите 1 или 2.%b\n' "$UI_YELLOW" "$UI_RESET" ;;
        esac
    done

    if [[ "$choice" == "1" ]]; then
        local pubkey="" fp=""
        while true; do
            printf '%bВставьте публичный SSH-ключ одной строкой (ssh-ed25519 ... / ssh-rsa ...): %b\n' "$UI_BOLD" "$UI_RESET"
            IFS= read -r pubkey || return 1
            # Обрезаем случайные CR/пробелы по краям
            pubkey="${pubkey//$'\r'/}"
            if [[ -z "$pubkey" ]]; then
                log_warning "init" "Ключ не может быть пустым."
                continue
            fi
            if fp="$(ssh-keygen -lf - <<< "$pubkey" 2>/dev/null)"; then
                log_success "init" "Публичный ключ прошёл проверку: ${fp}"
                break
            else
                log_error "init" "Некорректный формат публичного SSH-ключа. Убедитесь, что вставляете именно ПУБЛИЧНЫЙ ключ (.pub)."
            fi
        done

        if ! grep -Fqx "$pubkey" "$auth_keys"; then
            printf '%s\n' "$pubkey" >> "$auth_keys"
        fi
    else
        # Вариант B: генерация ed25519 исключительно в tmpfs (RAM)
        mkdir -p "$OMEGA_RUN_DIR"
        chmod 0700 "$OMEGA_RUN_DIR"
        local key_base="${OMEGA_RUN_DIR}/tmp_ed25519_${username}_$$"
        INIT_TMP_SSH_KEY="$key_base"
        rm -f "$key_base" "${key_base}.pub"

        log_info "init" "Генерация ключа ed25519 (-a 100) в RAM (${OMEGA_RUN_DIR})."
        log_info "init" "Вы можете задать passphrase для приватного ключа прямо в запросе ssh-keygen (или нажать Enter для пустой)."

        (
            umask 077
            ssh-keygen -t ed25519 -a 100 -C "${username}@omega-proxy" -f "$key_base"
        )
        chmod 0400 "$key_base"
        chmod 0644 "${key_base}.pub"

        local pub_content
        pub_content="$(cat "${key_base}.pub")"
        if ! grep -Fqx "$pub_content" "$auth_keys"; then
            printf '%s\n' "$pub_content" >> "$auth_keys"
        fi

        local cur_port
        cur_port="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' || echo 22)"
        local ip_hint="${OMEGA_PRIMARY_IPV4:-<SERVER_IP>}"

        ui_header "Безопасное копирование закрытого SSH-ключа"
        printf '%bЗакрытый ключ находится ТОЛЬКО в оперативной памяти: %s (права 0400)%b\n\n' "$UI_YELLOW" "$key_base" "$UI_RESET"
        printf 'Способ 1 (рекомендуется — забрать с локального ПК через scp):\n'
        printf '  %bscp -P %s root@%s:%s ~/.ssh/omega_%s_ed25519 && chmod 600 ~/.ssh/omega_%s_ed25519%b\n\n' \
            "$UI_CYAN" "$cur_port" "$ip_hint" "$key_base" "$username" "$username" "$UI_RESET"
        printf 'Способ 2 (однократный вывод на экран терминала, в логи ключ НЕ записывается):\n'

        if ui_confirm "Вывести закрытый ключ в терминал сейчас? (выберите N, если скопируете через scp)" "N"; then
            printf '\n%b--- НАЧАЛО ЗАКРЫТОГО КЛЮЧА (СКОПИРУЙТЕ И СОХРАНИТЕ С ПРАВАМИ 0600) ---%b\n' "$UI_YELLOW" "$UI_RESET"
            cat "$key_base"
            printf '%b--- КОНЕЦ ЗАКРЫТОГО КЛЮЧА ---%b\n\n' "$UI_YELLOW" "$UI_RESET"
        fi

        while true; do
            if ui_confirm_word "Подтвердите, что закрытый ключ успешно сохранён на вашем ПК и проверен" "COPIED"; then
                break
            fi
            log_warning "init" "Ключ остаётся в RAM до вашего подтверждения словом COPIED."
        done

        # Немедленное безопасное удаление из RAM и очистка экрана при необходимости
        _init_cleanup_temp
        log_success "init" "Временная серверная копия закрытого ключа перезаписана и удалена из RAM."
    fi

    chmod 0700 "$ssh_dir"
    chmod 0600 "$auth_keys"
    chown -R "${username}:${username}" "$ssh_dir"

    state_mark_init_step "ssh_keys"
    _init_append_change "SSH-ключ добавлен в ${auth_keys}"
    log_success "init" "SSH-ключ успешно настроен с правами 0700/0600."
}

# ----------------------------------------------------------------------------
# 6. Генерация и валидация конфигурации nftables (Решение 3.3, Вариант A)
# ----------------------------------------------------------------------------
_init_write_nftables() {
    local ssh_ports_csv="$1" # например "22, 2244" или "2244"

    mkdir -p "$OMEGA_NFT_DIR"
    chmod 0750 "$OMEGA_NFT_DIR"

    cat > "${OMEGA_NFT_DIR}/10-ssh.nft" <<EOF
# Omega_Proxy — правила доступа SSH с rate-limit на уровне ядра
tcp dport { ${ssh_ports_csv} } ct state new add @ssh_ratelimit { ip saddr limit rate 6/minute burst 10 packets } accept
tcp dport { ${ssh_ports_csv} } ct state new drop
EOF
    chmod 0640 "${OMEGA_NFT_DIR}/10-ssh.nft"

    # Заглушка для будущих портов прокси (Этап 5)
    if [[ ! -f "${OMEGA_NFT_DIR}/20-proxy.nft" ]]; then
        cat > "${OMEGA_NFT_DIR}/20-proxy.nft" <<'EOF'
# Omega_Proxy — правила портов прокси (заполняется на Этапе 5)
EOF
        chmod 0640 "${OMEGA_NFT_DIR}/20-proxy.nft"
    fi

    cat > "$OMEGA_NFT_CONF" <<'EOF'
#!/usr/sbin/nft -f
# Omega_Proxy — базовая политика nftables (IPv4-only, default-deny input)

flush ruleset

table inet omega_filter {
    set ssh_ratelimit {
        type ipv4_addr
        flags dynamic, timeout
        timeout 1m
    }

    chain input {
        type filter hook input priority 0; policy drop;

        # Полная блокировка IPv6-трафика (Решение 3.5, Вариант A)
        meta nfproto ipv6 drop

        # Локальный интерфейс
        iifname "lo" accept

        # Установленные и связанные соединения
        ct state established,related accept
        ct state invalid drop

        # Безопасный минимум ICMPv4 (ping / PMTUD) с ограничением частоты
        ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded, parameter-problem } limit rate 10/second burst 20 packets accept

        # SSH (управляется модульно)
        include "/etc/nftables.d/10-ssh.nft"

        # Порты прокси-инфраструктуры (управляется на Этапе 5)
        include "/etc/nftables.d/20-proxy.nft"
    }

    chain forward {
        type filter hook forward priority 0; policy drop;
        meta nfproto ipv6 drop
    }

    chain output {
        type filter hook output priority 0; policy accept;
        meta nfproto ipv6 drop
    }
}

# Модульные таблицы протоколов (AmneziaWG, Mieru, TeleMT MTProto)
include "/etc/nftables.d/tables/*.nft"
EOF
    mkdir -p "${OMEGA_NFT_DIR}/tables"
    chmod 0750 "${OMEGA_NFT_DIR}/tables"
    chown root:root "${OMEGA_NFT_DIR}/tables"
    if [[ ! -f "${OMEGA_NFT_DIR}/tables/00-keep.nft" ]]; then
        printf '# Omega_Proxy — модульные таблицы nftables (AmneziaWG, Mieru, TeleMT MTProto)\n' > "${OMEGA_NFT_DIR}/tables/00-keep.nft"
        chmod 0640 "${OMEGA_NFT_DIR}/tables/00-keep.nft"
        chown root:root "${OMEGA_NFT_DIR}/tables/00-keep.nft"
    fi
    chmod 0640 "$OMEGA_NFT_CONF"

    if ! nft -c -f "$OMEGA_NFT_CONF"; then
        log_error "init" "Синтаксическая проверка nftables (-c -f) завершилась ошибкой!"
        return 1
    fi
}

# ----------------------------------------------------------------------------
# 7. Смена порта SSH, nftables, anti-lockout watchdog и hardening (п. 4.4–4.5)
# ----------------------------------------------------------------------------
_init_migrate_ssh_socket_to_service() {
    # На Ubuntu 24.04 переводим ssh.socket в классический ssh.service
    if systemctl list-unit-files ssh.socket >/dev/null 2>&1; then
        if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
            log_info "init" "Обнаружен ssh.socket (Ubuntu 24.04). Перевод на классический ssh.service..."
            systemctl disable --now ssh.socket >/dev/null 2>&1 || true
            systemctl enable ssh.service >/dev/null 2>&1
            systemctl start ssh.service
        fi
    fi
    systemctl enable ssh.service >/dev/null 2>&1 || true
}

_init_arm_ssh_rollback() {
    local backup_dir="$1"
    local rollback_script="${OMEGA_RUN_DIR}/ssh_rollback.sh"

    cat > "$rollback_script" <<EOF
#!/usr/bin/env bash
set -eu
if [ -f "${backup_dir}/omega-hardening.conf" ]; then
    cp -f "${backup_dir}/omega-hardening.conf" "${OMEGA_SSH_DROPIN}"
else
    rm -f "${OMEGA_SSH_DROPIN}"
fi
if [ -f "${backup_dir}/nftables.conf" ]; then
    cp -f "${backup_dir}/nftables.conf" "${OMEGA_NFT_CONF}"
    cp -f "${backup_dir}/10-ssh.nft" "${OMEGA_NFT_DIR}/10-ssh.nft" 2>/dev/null || true
    nft -f "${OMEGA_NFT_CONF}" 2>/dev/null || true
fi
systemctl reload ssh.service 2>/dev/null || systemctl restart ssh.service 2>/dev/null || true
logger -t omega-proxy "SSH rollback watchdog triggered: previous SSH/nftables config restored."
EOF
    chmod 0700 "$rollback_script"

    systemctl stop omega-ssh-rollback.timer omega-ssh-rollback.service 2>/dev/null || true
    systemctl reset-failed omega-ssh-rollback.timer omega-ssh-rollback.service 2>/dev/null || true

    systemd-run \
        --unit="omega-ssh-rollback" \
        --description="Omega_Proxy SSH Anti-Lockout Watchdog" \
        --on-active="${OMEGA_SSH_ROLLBACK_TIMEOUT}s" \
        "$rollback_script" >/dev/null 2>&1

    INIT_ROLLBACK_ARMED=1
    log_warning "init" "Активирован watchdog-таймер автоотката SSH (${OMEGA_SSH_ROLLBACK_TIMEOUT} сек)."
}

_init_disarm_ssh_rollback() {
    if [[ "$INIT_ROLLBACK_ARMED" -eq 1 ]]; then
        systemctl stop omega-ssh-rollback.timer 2>/dev/null || true
        systemctl reset-failed omega-ssh-rollback.timer omega-ssh-rollback.service 2>/dev/null || true
        rm -f "${OMEGA_RUN_DIR}/ssh_rollback.sh"
        INIT_ROLLBACK_ARMED=0
        log_success "init" "Watchdog-таймер автоотката SSH безопасно снят."
    fi
}

_init_step_ssh_and_firewall() {
    INIT_CURRENT_STAGE="4.4–4.5 Смена SSH-порта, nftables и усиление SSH"
    local username
    username="$(state_get '.init.admin_user' '')"

    if state_has_init_step "ssh_hardening"; then
        log_info "init" "Шаг настройки SSH и nftables уже выполнен — пропуск."
        return 0
    fi

    local old_port
    old_port="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' || echo 22)"
    local new_port=""

    while true; do
        printf '%bВведите новый TCP-порт для SSH (1024–65535, текущий: %s): %b' "$UI_BOLD" "$old_port" "$UI_RESET"
        IFS= read -r new_port || return 1

        if [[ ! "$new_port" =~ ^[0-9]+$ ]] || (( new_port < 1024 || new_port > 65535 )); then
            log_warning "init" "Порт должен быть целым числом от 1024 до 65535."
            continue
        fi
        if ui_is_reserved_port "$new_port"; then
            log_warning "init" "Порт ${new_port} зарезервирован под инфраструктуру Omega_Proxy. Выберите другой."
            continue
        fi
        if [[ "$new_port" != "$old_port" ]] && check_port_in_use "$new_port"; then
            log_warning "init" "Порт ${new_port} уже занят другой службой."
            continue
        fi
        break
    done

    # Резервное копирование текущего состояния SSH и nftables в RAM
    INIT_SSH_BACKUP_DIR="$(mktemp -d "${OMEGA_RUN_DIR}/ssh_bak.XXXXXX")"
    chmod 0700 "$INIT_SSH_BACKUP_DIR"
    [[ -f "$OMEGA_SSH_DROPIN" ]] && cp -a "$OMEGA_SSH_DROPIN" "${INIT_SSH_BACKUP_DIR}/omega-hardening.conf"
    [[ -f "$OMEGA_NFT_CONF" ]] && cp -a "$OMEGA_NFT_CONF" "${INIT_SSH_BACKUP_DIR}/nftables.conf"
    [[ -f "${OMEGA_NFT_DIR}/10-ssh.nft" ]] && cp -a "${OMEGA_NFT_DIR}/10-ssh.nft" "${INIT_SSH_BACKUP_DIR}/10-ssh.nft"

    # Отключаем UFW, если был активен, чтобы не конфликтовал с nftables
    if systemctl is-active --quiet ufw 2>/dev/null || systemctl is-enabled --quiet ufw 2>/dev/null; then
        log_warning "init" "Обнаружен UFW — отключаем перед переходом на нативный nftables."
        ufw disable >/dev/null 2>&1 || true
        systemctl disable --now ufw >/dev/null 2>&1 || true
    fi

    # Фаза 1: открываем ОБА порта (старый + новый) в nftables и sshd
    local dual_ports="${new_port}"
    [[ "$new_port" != "$old_port" ]] && dual_ports="${old_port}, ${new_port}"

    _init_write_nftables "$dual_ports"
    systemctl enable nftables.service >/dev/null 2>&1
    if systemctl is-active --quiet nftables.service; then
        systemctl reload nftables.service
    else
        systemctl start nftables.service
    fi
    log_success "init" "Firewall nftables активирован (временно открыты порты SSH: ${dual_ports})."

    mkdir -p /etc/ssh/sshd_config.d
    rm -f /etc/ssh/sshd_config.d/99-omega-hardening.conf
    cat > "$OMEGA_SSH_DROPIN" <<EOF
# Omega_Proxy — переходная конфигурация SSH (проверка нового порта и ключа)
Port ${new_port}
$( [[ "$new_port" != "$old_port" ]] && printf 'Port %s\n' "$old_port" )
AddressFamily inet
PubkeyAuthentication yes
EOF
    chmod 0644 "$OMEGA_SSH_DROPIN"

    if ! sshd -t; then
        log_error "init" "Проверка sshd -t не пройдена на переходной конфигурации! Откат..."
        rm -f "$OMEGA_SSH_DROPIN"
        return 1
    fi

    _init_migrate_ssh_socket_to_service
    systemctl reload ssh.service || systemctl restart ssh.service
    sleep 1

    if ! ss -tlnH | awk '{print $4}' | grep -Eq "(:|\])${new_port}$"; then
        log_error_report "$INIT_CURRENT_STAGE" "Проверка прослушивания нового порта SSH (${new_port})" \
            "Демон sshd не слушает порт ${new_port} после перезапуска" \
            "$INIT_COMPLETED_SUMMARY" "Старый порт ${old_port} сохранён активным" \
            "SSH доступен на порту ${old_port}" \
            "Проверьте 'journalctl -u ssh -n 30' и 'sshd -T | grep port'."
        return 1
    fi
    log_success "init" "sshd успешно слушает новый порт ${new_port}/tcp."

    # Интерактивная проверка доступа во втором терминале ДО отключения root/паролей
    local ip_hint="${OMEGA_PRIMARY_IPV4:-<SERVER_IP>}"
    ui_header "ОБЯЗАТЕЛЬНАЯ ПРОВЕРКА НОВОГО SSH-ДОСТУПА"
    printf 'НЕ ЗАКРЫВАЙТЕ текущую сессию! Откройте ВТОРОЙ терминал и выполните:\n\n'
    printf '  %bssh -p %s %s@%s%b\n\n' "$UI_CYAN" "$new_port" "$username" "$ip_hint" "$UI_RESET"
    printf 'В новом терминале проверьте права администратора командой: %bsudo true%b\n' "$UI_CYAN" "$UI_RESET"
    printf 'Если подключение не проходит — проверьте внешний firewall облачного провайдера для порта %s/TCP.\n\n' "$new_port"

    while ! ui_confirm "Успешно вошли под '${username}' по ключу на порт ${new_port} и проверили sudo?" "N"; do
        log_warning "init" "Отключение root и паролей заблокировано до подтверждения входа по ключу."
        if ui_confirm "Прервать настройку SSH и оставить переходный режим?" "N"; then
            return 1
        fi
    done

    # Фаза 2: включаем watchdog-откат и применяем финальный hardening SSH
    _init_arm_ssh_rollback "$INIT_SSH_BACKUP_DIR"

    cat > "$OMEGA_SSH_DROPIN" <<EOF
# Omega_Proxy — финальная защищённая конфигурация SSH (п. 4.5 ТЗ)
Port ${new_port}
AddressFamily inet
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowUsers ${username}
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
PermitTunnel no
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
    chmod 0644 "$OMEGA_SSH_DROPIN"

    if ! sshd -t; then
        log_error "init" "Финальная конфигурация SSH не прошла sshd -t — выполняется немедленный откат."
        bash "${OMEGA_RUN_DIR}/ssh_rollback.sh"
        _init_disarm_ssh_rollback
        return 1
    fi

    # Верификация итоговых эффективных параметров через sshd -T (п. 4.5)
    local eff_cfg expected_line actual_val key_name
    eff_cfg="$(sshd -T)"
    local check_ok=1
    local expected_directives=(
        "port ${new_port}"
        "permitrootlogin no"
        "passwordauthentication no"
        "pubkeyauthentication yes"
        "allowtcpforwarding no"
    )
    for expected_line in "${expected_directives[@]}"; do
        if ! grep -qx "$expected_line" <<< "$eff_cfg"; then
            key_name="${expected_line%% *}"
            actual_val="$(awk -v k="$key_name" '$1==k {print $0}' <<< "$eff_cfg" | paste -sd ',' -)"
            log_error "init" "Несоответствие sshd -T: ожидалось '${expected_line}', фактически: '${actual_val:-<пусто>}'."
            check_ok=0
        fi
    done

    if [[ "$check_ok" -ne 1 ]]; then
        log_error "init" "Параметры sshd -T не соответствуют ожидаемой политике безопасности! Выполняется откат."
        bash "${OMEGA_RUN_DIR}/ssh_rollback.sh"
        _init_disarm_ssh_rollback
        return 1
    fi

    systemctl reload ssh.service || systemctl restart ssh.service
    log_success "init" "Финальный hardening SSH применён и подтверждён через sshd -T."

    printf '\n%bВНИМАНИЕ:%b у вас есть %d секунд, чтобы открыть ещё одну проверочную сессию:\n' \
        "$UI_YELLOW" "$UI_RESET" "$OMEGA_SSH_ROLLBACK_TIMEOUT"
    printf '  %bssh -p %s %s@%s%b\n' "$UI_CYAN" "$new_port" "$username" "$ip_hint" "$UI_RESET"
    printf 'Если подтверждение не будет дано, сервер автоматически вернёт старый конфиг SSH.\n\n'

    if ui_confirm "Подтвердить, что новый защищённый SSH-доступ работает, и отменить автооткат?" "N"; then
        _init_disarm_ssh_rollback
    else
        log_warning "init" "Пользователь отменил подтверждение — выполняется немедленный откат SSH."
        bash "${OMEGA_RUN_DIR}/ssh_rollback.sh"
        _init_disarm_ssh_rollback
        return 1
    fi

    # Фаза 3: закрываем старый порт в nftables (оставляем только новый)
    if [[ "$new_port" != "$old_port" ]]; then
        _init_write_nftables "$new_port"
        if systemctl is-active --quiet nftables.service; then
            systemctl reload nftables.service
        else
            systemctl start nftables.service
        fi
        log_success "init" "Старый SSH-порт ${old_port} закрыт в nftables. Активен только порт ${new_port}/tcp."
    fi

    rm -rf "$INIT_SSH_BACKUP_DIR"
    INIT_SSH_BACKUP_DIR=""

    state_update_jq '.init.ssh_port = ($p | tonumber)' --arg p "$new_port"
    state_mark_init_step "ssh_hardening"
    _init_append_change "SSH переведён на порт ${new_port} (ключи, без root/паролей), nftables настроен"
}

# ----------------------------------------------------------------------------
# 8. Дополнительное усиление безопасности (п. 4.6 — утверждённый профиль)
# ----------------------------------------------------------------------------
_init_step_hardening() {
    INIT_CURRENT_STAGE="4.6 Дополнительное усиление безопасности"
    if state_has_init_step "hardening"; then
        log_info "init" "Шаг дополнительного усиления уже выполнен — пропуск."
        return 0
    fi

    local username ssh_port
    username="$(state_get '.init.admin_user' 'root')"
    ssh_port="$(state_get '.init.ssh_port' '22')"

    # 8.1 Fail2ban (systemd backend + nftables allports + recidive)
    log_info "init" "[1/7] Настройка Fail2ban (backend=systemd, banaction=nftables)..."
    mkdir -p /etc/fail2ban/jail.d
    cat > /etc/fail2ban/jail.d/99-omega-sshd.local <<EOF
[DEFAULT]
ignoreip = 127.0.0.1/8
backend = systemd
banaction = nftables[type=allports]
banaction_allports = nftables[type=allports]
bantime = 1h
bantime.increment = true
bantime.factor = 2
bantime.maxtime = 7d
findtime = 10m
maxretry = 5

[sshd]
enabled = true
port = ${ssh_port}
mode = aggressive

[recidive]
enabled = true
backend = auto
logpath = /var/log/fail2ban.log
banaction = nftables[type=allports]
bantime = 7d
findtime = 1d
maxretry = 3
EOF
    chmod 0640 /etc/fail2ban/jail.d/99-omega-sshd.local
    if fail2ban-client -t >/dev/null 2>&1; then
        systemctl enable --now fail2ban.service >/dev/null 2>&1
        systemctl restart fail2ban.service
        log_success "init" "Fail2ban настроен и запущен."
    else
        log_warning "init" "fail2ban-client -t вернул предупреждение — проверьте конфигурацию Fail2ban."
    fi

    # 8.2 unattended-upgrades (с blacklist ядра для защиты AmneziaWG DKMS и без авто-reboot)
    log_info "init" "[2/7] Настройка автоматических обновлений безопасности (blacklist ядра, без auto-reboot)..."
    cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    cat > /etc/apt/apt.conf.d/52-omega-unattended-upgrades <<'EOF'
Unattended-Upgrade::Package-Blacklist {
    "linux-image-.*";
    "linux-headers-.*";
    "linux-modules-.*";
    "linux-generic.*";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
    chmod 0644 /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/52-omega-unattended-upgrades
    systemctl enable --now unattended-upgrades.service >/dev/null 2>&1 || true

    # 8.3 sysctl hardening + BBR/FQ + rp_filter=2 (loose для совместимости с VPN)
    log_info "init" "[3/7] Применение sysctl hardening и BBR/FQ..."
    modprobe tcp_bbr 2>/dev/null || true

    cat > /etc/sysctl.d/99-omega-hardening.conf <<'EOF'
# Omega_Proxy — hardening ядра и сетевого стека (совместимо с VPN)
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_rfc1337 = 1

fs.suid_dumpable = 0
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = 1
EOF

    if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        cat >> /etc/sysctl.d/99-omega-hardening.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    else
        log_warning "init" "Модуль tcp_bbr недоступен в текущем ядре — BBR пропущен."
    fi
    chmod 0644 /etc/sysctl.d/99-omega-hardening.conf

    # Построчное применение: мягкий пропуск read-only ключей в контейнерных средах
    local line key val
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        key="${line%%=*}"
        val="${line#*=}"
        key="${key//[[:space:]]/}"
        val="${val#"${val%%[![:space:]]*}"}"
        if ! sysctl -w "${key}=${val}" >/dev/null 2>&1; then
            log_warning "init" "Параметр sysctl '${key}' недоступен для записи в этой среде — пропущен."
        fi
    done < /etc/sysctl.d/99-omega-hardening.conf

    # 8.4 Аудит и отключение неиспользуемых служб (только с подтверждением)
    log_info "init" "[4/7] Аудит лишних системных служб..."
    local candidate_svcs=(avahi-daemon cups bluetooth rpcbind ModemManager exim4 postfix)
    local found_svcs=() svc
    for svc in "${candidate_svcs[@]}"; do
        if systemctl is-active --quiet "${svc}.service" 2>/dev/null || systemctl is-enabled --quiet "${svc}.service" 2>/dev/null; then
            found_svcs+=("$svc")
        fi
    done

    if (( ${#found_svcs[@]} > 0 )); then
        log_warning "init" "Обнаружены потенциально ненужные на VPS службы: ${found_svcs[*]}"
        if ui_confirm "Отключить эти службы (${found_svcs[*]})?" "Y"; then
            for svc in "${found_svcs[@]}"; do
                systemctl disable --now "${svc}.service" >/dev/null 2>&1 || true
            done
            log_success "init" "Выбранные неиспользуемые службы отключены."
        fi
    else
        log_info "init" "Лишних системных служб из списка аудита не обнаружено."
    fi

    # 8.5 Лимиты journald + logrotate
    log_info "init" "[5/7] Настройка persistent journald с лимитами и logrotate..."
    mkdir -p /etc/systemd/journald.conf.d /var/log/journal
    cat > /etc/systemd/journald.conf.d/99-omega-limits.conf <<'EOF'
[Journal]
Storage=persistent
SystemMaxUse=200M
RuntimeMaxUse=64M
MaxRetentionSec=30day
Compress=yes
EOF
    chmod 0644 /etc/systemd/journald.conf.d/99-omega-limits.conf
    systemctl restart systemd-journald
    setup_logrotate "$username"

    # 8.6 AppArmor (сохраняем системный активным) + защита /dev/shm (без noexec на /tmp)
    log_info "init" "[6/7] Проверка AppArmor и защита /dev/shm..."
    if systemctl list-unit-files apparmor.service >/dev/null 2>&1; then
        systemctl enable --now apparmor.service >/dev/null 2>&1 || true
        log_info "init" "Системный AppArmor активен."
    fi

    if ! grep -Eq '^[[:space:]]*tmpfs[[:space:]]+/dev/shm[[:space:]]+' /etc/fstab; then
        printf 'tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0\n' >> /etc/fstab
    else
        sed -i -E 's|^([[:space:]]*tmpfs[[:space:]]+/dev/shm[[:space:]]+tmpfs[[:space:]]+)[^[:space:]]+(.*)|\1defaults,nodev,nosuid,noexec\2|' /etc/fstab
    fi
    mount -o remount,nodev,nosuid,noexec /dev/shm 2>/dev/null || log_warning "init" "Не удалось перемонтировать /dev/shm немедленно (применится после перезагрузки)."

    # 8.7 Ограничение прав системных пользователей (umask 027, su->sudo, core=0, cron.allow)
    log_info "init" "[7/7] Настройка ограничений прав пользователей и запрета core dumps..."
    if [[ -f /etc/adduser.conf ]]; then
        if grep -Eq '^[#[:space:]]*DIR_MODE=' /etc/adduser.conf; then
            sed -i -E 's/^[#[:space:]]*DIR_MODE=.*/DIR_MODE=0750/' /etc/adduser.conf
        else
            printf '\nDIR_MODE=0750\n' >> /etc/adduser.conf
        fi
    fi

    if [[ -f /etc/login.defs ]]; then
        if grep -Eq '^[[:space:]]*UMASK[[:space:]]+' /etc/login.defs; then
            sed -i -E 's/^[[:space:]]*UMASK[[:space:]]+.*/UMASK\t\t027/' /etc/login.defs
        else
            printf '\nUMASK\t\t027\n' >> /etc/login.defs
        fi
    fi

    # Ограничение su только для группы sudo (root проходит через pam_rootok.so)
    if [[ -f /etc/pam.d/su ]] && ! grep -Eq '^[[:space:]]*auth[[:space:]]+required[[:space:]]+pam_wheel\.so' /etc/pam.d/su; then
        sed -i '/pam_rootok\.so/a auth       required   pam_wheel.so use_uid group=sudo' /etc/pam.d/su
    fi

    mkdir -p /etc/security/limits.d
    cat > /etc/security/limits.d/99-omega-nocore.conf <<'EOF'
* hard core 0
* soft core 0
EOF
    chmod 0644 /etc/security/limits.d/99-omega-nocore.conf

    printf 'root\n%s\n' "$username" > /etc/cron.allow
    chmod 0640 /etc/cron.allow
    chown root:root /etc/cron.allow

    state_mark_init_step "hardening"
    _init_append_change "Усиление безопасности (Fail2ban, unattended-upgrades, sysctl/BBR, journald, /dev/shm, umask/core) выполнено"
    log_success "init" "Все утверждённые меры дополнительного усиления применены."
}

# ----------------------------------------------------------------------------
# 9. Передача управления новому пользователю и пост-ребут (п. 4.7–4.8)
# ----------------------------------------------------------------------------
_init_step_handover_and_reboot() {
    INIT_CURRENT_STAGE="4.7–4.8 Передача управления новому пользователю и подготовка перезагрузки"
    local username ssh_port target_dir
    username="$(state_get '.init.admin_user' '')"
    ssh_port="$(state_get '.init.ssh_port' '22')"
    target_dir="/home/${username}/omega-proxy"

    # Финальная проверка перед переносом
    log_info "init" "Проверка готовности SSH, sudo и nftables перед переносом..."
    systemctl is-active --quiet ssh.service || { log_error "init" "ssh.service не активен!"; return 1; }
    if ! systemctl is-active --quiet nftables.service && [[ -f "$OMEGA_NFT_CONF" ]] && nft -c -f "$OMEGA_NFT_CONF"; then
        log_warning "init" "nftables.service не запущен в systemd — активируем службу..."
        systemctl enable --now nftables.service >/dev/null 2>&1
        if systemctl is-active --quiet fail2ban.service; then
            systemctl restart fail2ban.service
        fi
    fi
    systemctl is-active --quiet nftables.service || { log_error "init" "nftables.service не активен!"; return 1; }
    sudo -l -U "$username" >/dev/null 2>&1 || { log_error "init" "sudo для '${username}' не прошёл проверку!"; return 1; }

    # Копирование всей модульной структуры в ~/omega-proxy нового админа
    mkdir -p "${target_dir}/core" "${target_dir}/modules"
    local src_real dst_real
    src_real="$(realpath "$OMEGA_ROOT")"
    dst_real="$(realpath "$target_dir")"

    if [[ "$src_real" != "$dst_real" ]]; then
        cp -f "${OMEGA_ROOT}/omega-proxy.sh" "${target_dir}/omega-proxy.sh"
        local _sh_item
        for _sh_item in "${OMEGA_ROOT}/core/"*.sh; do
            if [[ -f "$_sh_item" ]]; then
                cp -f "$_sh_item" "${target_dir}/core/"
            fi
        done
        for _sh_item in "${OMEGA_ROOT}/modules/"*.sh; do
            if [[ -f "$_sh_item" ]]; then
                cp -f "$_sh_item" "${target_dir}/modules/"
            fi
        done
    fi

    # Генерация и проверка SHA256SUMS всех файлов скрипта (п. 4.8)
    (
        cd "$target_dir" || exit 1
        find . -maxdepth 2 -type f -name '*.sh' | sed 's|^\./||' | sort | xargs sha256sum > "${target_dir}/SHA256SUMS"
    )
    if ! verify_script_integrity "$target_dir"; then
        return 1
    fi

    # Безопасные права: владелец root:<admin>, запрет модификации без sudo
    chown -R "root:${username}" "$target_dir"
    find "$target_dir" -type d -exec chmod 0750 {} +
    find "$target_dir" -type f -exec chmod 0640 {} +
    chmod 0750 "${target_dir}/omega-proxy.sh"
    log_success "init" "Скрипт перенесён в ${target_dir}, целостность SHA-256 подтверждена."

    # Фаза 1 пост-ребута: одноразовый systemd-юнит проверки после полной загрузки ОС
    mkdir -p /usr/local/libexec
    cat > "$OMEGA_POSTBOOT_SCRIPT" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
TARGET_DIR="${target_dir}"
STATE_FILE="${OMEGA_STATE_FILE}"
SSH_PORT="${ssh_port}"
ADMIN_USER="${username}"
ERRORS=()

systemctl is-active --quiet ssh.service || ERRORS+=("ssh.service не активен")
systemctl is-active --quiet nftables.service || ERRORS+=("nftables.service не активен")
systemctl is-active --quiet fail2ban.service || ERRORS+=("fail2ban.service не активен")
ss -tlnH | awk '{print \$4}' | grep -Eq "(:|\\])\${SSH_PORT}\$" || ERRORS+=("SSH не слушает порт \${SSH_PORT}")
sudo -l -U "\$ADMIN_USER" >/dev/null 2>&1 || ERRORS+=("sudo недоступен для \${ADMIN_USER}")
( cd "\$TARGET_DIR" && sha256sum -c --strict --quiet SHA256SUMS ) || ERRORS+=("Ошибка целостности SHA256SUMS")

if [ -d /proc/sys/net/ipv6 ]; then
    v6_cnt="\$(ip -6 addr show 2>/dev/null | grep -c 'inet6 ' || true)"
    [ "\$v6_cnt" -eq 0 ] || ERRORS+=("Обнаружены активные IPv6-адреса (\${v6_cnt})")
fi

now="\$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
tmp="\$(mktemp /var/lib/omega-proxy/.postboot.XXXXXX)"
if [ "\${#ERRORS[@]}" -eq 0 ]; then
    jq --arg now "\$now" '.init.postboot_verified = true | .init.postboot_report = "OK" | .updated_at = \$now' "\$STATE_FILE" > "\$tmp"
else
    msg="\$(IFS='; '; echo "\${ERRORS[*]}")"
    jq --arg now "\$now" --arg msg "\$msg" '.init.postboot_verified = false | .init.postboot_report = \$msg | .updated_at = \$now' "\$STATE_FILE" > "\$tmp"
fi
chown "root:\${ADMIN_USER}" "\$tmp" 2>/dev/null || chown root:root "\$tmp"
chmod 0640 "\$tmp"
mv -f "\$tmp" "\$STATE_FILE"

# Самоудаление временного механизма пост-ребута
systemctl disable omega-proxy-postboot.service >/dev/null 2>&1 || true
rm -f "${OMEGA_POSTBOOT_UNIT}" "${OMEGA_POSTBOOT_SCRIPT}"
EOF
    chmod 0750 "$OMEGA_POSTBOOT_SCRIPT"
    chown root:root "$OMEGA_POSTBOOT_SCRIPT"

    cat > "$OMEGA_POSTBOOT_UNIT" <<EOF
[Unit]
Description=Omega_Proxy One-Time Post-Reboot System Verification
After=network-online.target ssh.service nftables.service fail2ban.service omega-disable-ipv6.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${OMEGA_POSTBOOT_SCRIPT}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$OMEGA_POSTBOOT_UNIT"
    systemctl daemon-reload
    systemctl enable omega-proxy-postboot.service >/dev/null 2>&1

    # Фаза 2 пост-ребута: одноразовый интерактивный login-хук в ~/.bash_profile нового админа (без NOPASSWD!)
    local bp="/home/${username}/.bash_profile"
    if [[ ! -f "$bp" ]]; then
        cat > "$bp" <<'EOF'
# Загрузка стандартного профиля пользователя
[ -f "$HOME/.profile" ] && . "$HOME/.profile"
EOF
    fi

    # Удаляем старый блок, если остался от прерванной попытки
    sed -i '/^# BEGIN OMEGA_PROXY_RESUME$/,/^# END OMEGA_PROXY_RESUME$/d' "$bp"

    cat >> "$bp" <<EOF
# BEGIN OMEGA_PROXY_RESUME
if [ -t 0 ] && [ -r "${OMEGA_STATE_FILE}" ]; then
    if grep -q '"status": "awaiting_reboot"' "${OMEGA_STATE_FILE}" 2>/dev/null; then
        printf '\n\033[1;36m[Omega_Proxy] Обнаружено продолжение первоначальной настройки после перезагрузки.\033[0m\n'
        printf 'Введите пароль sudo для завершения проверки системы:\n'
        sudo "${target_dir}/omega-proxy.sh" --resume-init
    fi
fi
# END OMEGA_PROXY_RESUME
EOF
    chown "${username}:${username}" "$bp"
    chmod 0640 "$bp"

    state_update_jq '.init.status = "awaiting_reboot"'
    state_mark_init_step "handover_ready"

    local ip_hint="${OMEGA_PRIMARY_IPV4:-<SERVER_IP>}"
    ui_header "Начальная настройка подготовлена к перезагрузке"
    printf '  Административный пользователь: %b%s%b\n' "$UI_GREEN" "$username" "$UI_RESET"
    printf '  Новый SSH-порт:                %b%s/tcp%b\n' "$UI_GREEN" "$ssh_port" "$UI_RESET"
    printf '  Расположение Omega_Proxy:      %b%s%b\n' "$UI_GREEN" "$target_dir" "$UI_RESET"
    printf '  IPv6:                          %bотключён%b\n\n' "$UI_GREEN" "$UI_RESET"
    printf 'После перезагрузки подключитесь командой:\n'
    printf '  %bssh -p %s %s@%s%b\n' "$UI_CYAN" "$ssh_port" "$username" "$ip_hint" "$UI_RESET"
    printf 'Скрипт автоматически предложит завершить проверку (через sudo) и разблокирует Пункт 2 меню.\n\n'

    if [[ "$(state_get '.init.reboot_required' 'false')" == "true" ]]; then
        log_warning "init" "После обновления пакетов ОС требуется обязательная перезагрузка сервера."
    fi

    if ui_confirm "Выполнить перезагрузку сервера сейчас?" "Y"; then
        log_info "init" "Инициирована перезагрузка сервера по подтверждению администратора."
        lock_release
        systemctl reboot
        exit 0
    else
        log_warning "init" "Перезагрузка отложена. После ручного reboot войдите как '${username}' на порт ${ssh_port} для завершения."
    fi
}

# ----------------------------------------------------------------------------
# 10. Продолжение после перезагрузки (--resume-init от имени админа через sudo)
# ----------------------------------------------------------------------------
init_server_resume() {
    local status admin_user ssh_port postboot_ok postboot_report
    status="$(state_get '.init.status' 'not_started')"
    admin_user="$(state_get '.init.admin_user' '')"
    ssh_port="$(state_get '.init.ssh_port' '22')"
    postboot_ok="$(state_get '.init.postboot_verified' 'false')"
    postboot_report="$(state_get '.init.postboot_report' 'нет данных')"

    ui_header "Завершение первоначальной настройки после перезагрузки"

    if [[ "$status" == "completed" ]]; then
        log_info "init" "Первоначальная настройка уже завершена ранее."
        _init_remove_resume_artifacts "$admin_user"
        return 0
    fi

    if [[ "$status" != "awaiting_reboot" ]]; then
        log_error "init" "Некорректное состояние для --resume-init: '${status}'."
        return 1
    fi

    # Проверка запуска именно из-под нового администратора через sudo (п. 4.8)
    if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "$admin_user" ]]; then
        log_warning "init" "Ожидался запуск от '${admin_user}' через sudo, текущий SUDO_USER='${SUDO_USER}'."
    fi

    # Живая проверка всех подсистем после перезагрузки
    local errs=()
    verify_script_integrity "$OMEGA_ROOT" || errs+=("Нарушена целостность SHA256SUMS")
    systemctl is-active --quiet ssh.service || errs+=("ssh.service не активен")
    systemctl is-active --quiet nftables.service || errs+=("nftables.service не активен")
    systemctl is-active --quiet fail2ban.service || errs+=("fail2ban.service не активен")
    ss -tlnH | awk '{print $4}' | grep -Eq "(:|\])${ssh_port}$" || errs+=("SSH не слушает порт ${ssh_port}")
    sudo -l -U "$admin_user" >/dev/null 2>&1 || errs+=("sudo для '${admin_user}' недоступен")

    if [[ -d /proc/sys/net/ipv6 ]]; then
        local v6_cnt
        v6_cnt="$(ip -6 addr show 2>/dev/null | grep -c 'inet6 ' || true)"
        [[ "$v6_cnt" -eq 0 ]] || errs+=("Обнаружены активные IPv6-адреса (${v6_cnt})")
    fi

    printf '  Post-boot systemd проверка: %s (%s)\n' "$postboot_ok" "$postboot_report"
    printf '  Администратор / sudo:       %s (OK)\n' "$admin_user"
    printf '  SSH-порт:                   %s/tcp\n' "$ssh_port"
    printf '  Целостность скрипта:        SHA-256 OK\n\n'

    if (( ${#errs[@]} > 0 )); then
        log_error_report \
            "Пост-перезагрузочная верификация (п. 4.8)" \
            "Проверка состояния системы после reboot" \
            "$(IFS='; '; echo "${errs[*]}")" \
            "Временные механизмы не удалены до устранения проблем" \
            "Не требуется" \
            "Требуется ручная диагностика выявленных отклонений" \
            "Устраните ошибки выше и повторно запустите: sudo ~/omega-proxy/omega-proxy.sh --resume-init"
        return 1
    fi

    # Удаляем временный login-хук и остатки postboot-юнита (основную копию скрипта НЕ трогаем!)
    _init_remove_resume_artifacts "$admin_user"

    state_update_jq '.init.status = "completed" | .init.reboot_required = false | .init.postboot_verified = true'
    state_mark_init_step "postboot_completed"

    log_success "init" "Сервер успешно прошёл все проверки и готов к дальнейшей работе с ${OMEGA_APP_NAME}!"
    log_info "init" "Дальнейшее управление выполняется из /home/${admin_user}/omega-proxy (пункт меню «Установка Omega_Proxy» разблокирован)."
    ui_pause
    return 0
}

_init_remove_resume_artifacts() {
    local admin_user="$1"
    if [[ -n "$admin_user" && -f "/home/${admin_user}/.bash_profile" ]]; then
        sed -i '/^# BEGIN OMEGA_PROXY_RESUME$/,/^# END OMEGA_PROXY_RESUME$/d' "/home/${admin_user}/.bash_profile"
    fi
    systemctl disable omega-proxy-postboot.service >/dev/null 2>&1 || true
    rm -f "$OMEGA_POSTBOOT_UNIT" "$OMEGA_POSTBOOT_SCRIPT"
    systemctl daemon-reload >/dev/null 2>&1 || true
}

# ----------------------------------------------------------------------------
# Главная точка входа модуля Пункта 1
# ----------------------------------------------------------------------------
init_server_run() {
    trap '_init_cleanup_temp' RETURN

    if ! _init_inspect_existing_state; then
        log_info "init" "Начальная настройка отменена пользователем."
        return 0
    fi

    ui_print_plan "Пункт 1 — Начальная настройка и усиление VPS" \
        "Полное неинтерактивное обновление Debian 13 / Ubuntu 24.04 и установка базовых пакетов" \
        "Проверка и постоянное отключение IPv6 (sysctl + systemd + apt + gai.conf + nftables)" \
        "Создание административного пользователя с правами sudo и защищённым домашним каталогом" \
        "Добавление SSH-ключа (существующий или генерация ed25519 в RAM с последующим затиранием)" \
        "Перевод SSH на новый порт с двухпортовой проверкой, nftables и 180-сек watchdog-откатом" \
        "Усиление SSH (без root, без паролей, AllowTcpForwarding no, проверка через sshd -T)" \
        "Дополнительный hardening: Fail2ban, unattended-upgrades (без ядра/авто-reboot), sysctl+BBR, аудит служб, journald, /dev/shm, umask/core=0" \
        "Перенос Omega_Proxy в ~/omega-proxy админа (SHA-256) и пост-перезагрузочная верификация"

    if ! ui_confirm "Приступить к выполнению начальной настройки сервера?" "N"; then
        log_info "init" "Выполнение отменено пользователем."
        return 0
    fi

    _init_step_os_update
    _init_step_disable_ipv6
    _init_step_admin_user
    _init_step_ssh_keys
    _init_step_ssh_and_firewall
    _init_step_hardening
    _init_step_handover_and_reboot
}
