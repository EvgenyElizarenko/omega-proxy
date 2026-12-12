#!/usr/bin/env bash
# Omega_Proxy — Этап 5.4: AmneziaWG 3.1 (DKMS, PPA signed-by, MTU 1280, nftables NAT/MSS, kernel/postinst.d watchdog)

_awg_check_kernel_version() {
    local kver
    kver="$(uname -r | awk -F'-' '{print $1}')"
    if ! dpkg --compare-versions "$kver" ge "6.7"; then
        log_error "amneziawg" "Для AmneziaWG 3.1 требуется ядро Linux >= 6.7 (текущее: $(uname -r))."
        return 1
    fi
    log_info "amneziawg" "Версия ядра подходит для AmneziaWG 3.1: $(uname -r)."
}

# Подключение deb-src репозиториев ОС (требуется для сборки amneziawg-dkms на современных ядрах)
_awg_ensure_deb_src() {
    if apt-cache showsrc linux >/dev/null 2>&1; then
        log_debug "amneziawg" "Репозитории deb-src для исходников ядра уже активны."
        return 0
    fi

    local src_list="/etc/apt/sources.list.d/omega-deb-src.list"
    if [[ "$OMEGA_OS_ID" == "debian" && "$OMEGA_OS_CODENAME" == "trixie" ]]; then
        cat > "$src_list" <<'EOF'
deb-src https://deb.debian.org/debian trixie main
deb-src https://deb.debian.org/debian-security trixie-security main
deb-src https://deb.debian.org/debian trixie-updates main
EOF
    elif [[ "$OMEGA_OS_ID" == "ubuntu" && "$OMEGA_OS_CODENAME" == "noble" ]]; then
        cat > "$src_list" <<'EOF'
deb-src http://archive.ubuntu.com/ubuntu noble main restricted universe
deb-src http://archive.ubuntu.com/ubuntu noble-updates main restricted universe
deb-src http://security.ubuntu.com/ubuntu noble-security main restricted universe
EOF
    else
        log_warning "amneziawg" "Не удалось автоматически сформировать deb-src для ${OMEGA_OS_ID}/${OMEGA_OS_CODENAME}."
        return 0
    fi

    chmod 0644 "$src_list"
    log_info "amneziawg" "Включены официальные репозитории deb-src (${src_list})."
}

# Подключение официального PPA ppa:amnezia/ppa с проверкой полного 40-символьного отпечатка GPG (без apt-key)
_awg_configure_ppa() {
    if ! command -v gpg >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends gnupg ca-certificates >/dev/null
    fi

    mkdir -p /etc/apt/keyrings
    chmod 0755 /etc/apt/keyrings

    if [[ ! -s "$OMEGA_AWG_KEYRING" ]]; then
        local stage_dir key_url fprs pub_cnt
        stage_dir="$(mktemp -d "${OMEGA_RUN_DIR}/awg-gpg.XXXXXX")"
        chmod 0700 "$stage_dir"

        key_url="https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${OMEGA_AWG_PPA_FPR}"
        log_info "amneziawg" "Загрузка официального GPG-ключа ppa:amnezia/ppa (HTTPS IPv4)..."
        if ! curl -4fsSL --retry 3 --connect-timeout 15 "$key_url" -o "${stage_dir}/amnezia.asc"; then
            rm -rf "$stage_dir"
            log_error "amneziawg" "Не удалось загрузить GPG-ключ ppa:amnezia/ppa с keyserver.ubuntu.com."
            return 1
        fi

        pub_cnt="$(gpg --show-keys --with-colons "${stage_dir}/amnezia.asc" 2>/dev/null | awk -F: '$1 == "pub" {c++} END {print c+0}')"
        fprs="$(gpg --show-keys --with-colons "${stage_dir}/amnezia.asc" 2>/dev/null | awk -F: '$1 == "fpr" {print toupper($10)}')"

        if [[ "$pub_cnt" -ne 1 ]] || ! grep -Fqx "$OMEGA_AWG_PPA_FPR" <<< "$fprs"; then
            rm -rf "$stage_dir"
            log_error "amneziawg" "ОШИБКА ПРОВЕРКИ GPG-ключа ppa:amnezia/ppa! Отпечаток не совпадает с ${OMEGA_AWG_PPA_FPR}."
            return 1
        fi

        gpg --dearmor --yes -o "${stage_dir}/amnezia-ppa.gpg" "${stage_dir}/amnezia.asc"
        install -m 0644 -o root -g root "${stage_dir}/amnezia-ppa.gpg" "$OMEGA_AWG_KEYRING"
        rm -rf "$stage_dir"
        log_success "amneziawg" "Отпечаток GPG-ключа ppa:amnezia/ppa (${OMEGA_AWG_PPA_FPR}) подтверждён."
    fi

    cat > /etc/apt/sources.list.d/amnezia-ppa.list <<EOF
deb [signed-by=${OMEGA_AWG_KEYRING}] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu noble main
EOF
    chmod 0644 /etc/apt/sources.list.d/amnezia-ppa.list
}

# Установка пакетов и сборка модуля ядра AmneziaWG через DKMS
amneziawg_install_packages() {
    _awg_check_kernel_version || return 1

    if command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1 && modinfo amneziawg >/dev/null 2>&1; then
        log_info "amneziawg" "Модуль ядра amneziawg и утилиты awg-tools уже установлены — пропуск установки пакетов."
        modprobe amneziawg 2>/dev/null || true
        return 0
    fi

    _awg_ensure_deb_src
    _awg_configure_ppa || return 1

    log_info "amneziawg" "Обновление индексов APT и установка linux-headers-$(uname -r) + DKMS..."
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::ForceIPv4=true update -qq

    local krel hdr_pkg
    krel="$(uname -r)"
    hdr_pkg="linux-headers-${krel}"

    if ! DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::ForceIPv4=true -y install --no-install-recommends \
        "$hdr_pkg" dkms build-essential bc dpkg-dev; then
        log_error "amneziawg" "Не удалось установить заголовки ядра (${hdr_pkg}) и пакеты сборки DKMS."
        return 1
    fi

    log_info "amneziawg" "Установка amneziawg-dkms и amneziawg-tools (сборка модуля ядра займёт 1–2 минуты)..."
    if ! DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::ForceIPv4=true -y install --no-install-recommends amneziawg-dkms amneziawg-tools; then
        log_error "amneziawg" "Сбой установки или сборки amneziawg-dkms! Проверьте /var/lib/dkms/amneziawg/*/build/make.log."
        return 1
    fi

    if ! modprobe amneziawg; then
        log_error "amneziawg" "Модуль ядра amneziawg не загрузился через modprobe!"
        return 1
    fi

    local dkms_st awg_ver kmod_ver
    dkms_st="$(dkms status amneziawg -k "$krel" 2>/dev/null || true)"
    if [[ "$dkms_st" != *"installed"* ]]; then
        log_error "amneziawg" "DKMS не подтвердил статус 'installed' для ядра ${krel}: ${dkms_st:-<пусто>}"
        return 1
    fi

    awg_ver="$(awg --version 2>&1 | head -n1 || echo "unknown")"
    kmod_ver="$(modinfo -F version amneziawg 2>/dev/null || echo "unknown")"
    state_update_jq '.components.amneziawg = {tools_version: $tv, kmod_version: $kv, kernel: $kr, dkms: "installed"}' \
        --arg tv "$awg_ver" --arg kv "$kmod_ver" --arg kr "$krel"
    log_success "amneziawg" "AmneziaWG установлен и загружен в ядро ${krel} (kmod=${kmod_ver}, ${awg_ver})."
}

# Выбор UDP-порта для AmneziaWG (случайный или ручной, с защитой от конфликтов)
_awg_choose_port() {
    local existing_port
    existing_port="$(secrets_get '.amneziawg.port')"
    if [[ -n "$existing_port" ]]; then
        printf '%s' "$existing_port"
        return 0
    fi

    local ssh_port def_port raw_port
    ssh_port="$(state_get '.init.ssh_port' '22')"
    while true; do
        def_port=$(( 16#$(openssl rand -hex 2) % 35001 + 20000 ))
        [[ "$def_port" -ne "$ssh_port" && "$def_port" -ne 443 && "$def_port" -ne 80 ]] && break
    done

    printf '\n%bНастройка UDP-порта AmneziaWG 3.1%b\n' "$UI_BOLD" "$UI_RESET" >&2
    printf '  Рекомендуемый случайный порт: %b%d/udp%b\n' "$UI_CYAN" "$def_port" "$UI_RESET" >&2
    while true; do
        printf '%bВведите UDP-порт [1024-65535, Enter = %d]: %b' "$UI_BOLD" "$def_port" "$UI_RESET" >&2
        IFS= read -r raw_port || return 1
        raw_port="${raw_port:-$def_port}"
        if [[ ! "$raw_port" =~ ^[0-9]+$ ]] || (( raw_port < 1024 || raw_port > 65535 )); then
            log_warning "amneziawg" "Порт должен быть числом от 1024 до 65535." >&2
            continue
        fi
        if [[ "$raw_port" -eq "$ssh_port" || "$raw_port" -eq 443 || "$raw_port" -eq 80 ]]; then
            log_warning "amneziawg" "Порт ${raw_port} уже занят службами Omega_Proxy. Выберите другой." >&2
            continue
        fi
        printf '%s' "$raw_port"
        return 0
    done
}

# Включение IPv4-форвардинга для туннеля awg0
_awg_configure_sysctl() {
    cat > /etc/sysctl.d/99-omega-awg-forward.conf <<'EOF'
# Omega_Proxy — маршрутизация IPv4-трафика для AmneziaWG 3.1 (IPv6 остаётся отключён)
net.ipv4.ip_forward = 1
net.ipv4.conf.all.src_valid_mark = 1
EOF
    chmod 0644 /etc/sysctl.d/99-omega-awg-forward.conf
    sysctl -p /etc/sysctl.d/99-omega-awg-forward.conf >/dev/null
    if [[ "$(sysctl -n net.ipv4.ip_forward)" != "1" ]]; then
        log_error "amneziawg" "Не удалось активировать net.ipv4.ip_forward = 1."
        return 1
    fi
    log_success "amneziawg" "IPv4 forwarding активирован (net.ipv4.ip_forward = 1)."
}

# Настройка nftables: UDP-порт (input) + forward/MSS clamping (forward) + IPv4 masquerade (nat)
_awg_configure_firewall() {
    local awg_port="$1"
    local wan_if="${OMEGA_PRIMARY_IFACE:-}"
    local stage_dir="$2"

    if [[ -z "$wan_if" ]]; then
        wan_if="$(ip -4 route show default 2>/dev/null | awk '/default/ {print $5; exit}')"
    fi
    if [[ -z "$wan_if" ]]; then
        log_error "amneziawg" "Не удалось определить внешний сетевой интерфейс (WAN) для nftables."
        return 1
    fi

    mkdir -p "$OMEGA_NFT_DIR" "${OMEGA_NFT_DIR}/forward" "${OMEGA_NFT_DIR}/tables"
    chmod 0750 "$OMEGA_NFT_DIR" "${OMEGA_NFT_DIR}/forward" "${OMEGA_NFT_DIR}/tables"

    # 1. Разрешаем входящий UDP-порт AmneziaWG в chain input
    cat > "${OMEGA_NFT_DIR}/30-amneziawg.nft" <<EOF
# Omega_Proxy — входящий UDP-порт AmneziaWG 3.1
udp dport ${awg_port} accept
EOF
    chmod 0640 "${OMEGA_NFT_DIR}/30-amneziawg.nft"

    # 2. Разрешаем транзит awg0 <-> WAN и TCP MSS clamping в chain forward
    cat > "${OMEGA_NFT_DIR}/forward/30-amneziawg.nft" <<EOF
# Omega_Proxy — форвардинг и MSS clamping для AmneziaWG 3.1 (MTU 1280)
iifname "${OMEGA_AWG_IFACE}" oifname "${wan_if}" accept
iifname "${wan_if}" oifname "${OMEGA_AWG_IFACE}" ct state established,related accept
iifname "${OMEGA_AWG_IFACE}" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
oifname "${OMEGA_AWG_IFACE}" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
EOF
    chmod 0640 "${OMEGA_NFT_DIR}/forward/30-amneziawg.nft"

    # 3. IPv4 NAT (masquerade) в отдельной таблице
    cat > "${OMEGA_NFT_DIR}/tables/30-amneziawg-nat.nft" <<EOF
# Omega_Proxy — IPv4 masquerade для подсети AmneziaWG (${OMEGA_AWG_SUBNET})
table ip omega_nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr ${OMEGA_AWG_SUBNET} oifname "${wan_if}" masquerade
    }
}
EOF
    chmod 0640 "${OMEGA_NFT_DIR}/tables/30-amneziawg-nat.nft"

    # 4. Безопасно подключаем include forward/*.nft и tables/*.nft в /etc/nftables.conf (через staging)
    local st_nft="${stage_dir}/nftables.conf"
    cp -a "$OMEGA_NFT_CONF" "$st_nft"

    if ! grep -Fq 'include "/etc/nftables.d/*.nft"' "$st_nft" \
        && ! grep -Fq 'include "/etc/nftables.d/30-amneziawg.nft"' "$st_nft"; then
        awk '
            /chain input[[:space:]]*\{/ { in_in=1 }
            in_in && /include "\/etc\/nftables\.d\/20-proxy\.nft"/ {
                print
                print "        include \"/etc/nftables.d/30-amneziawg.nft\""
                in_in=0
                inserted=1
                next
            }
            in_in && /^[[:space:]]*\}/ && !inserted {
                print "        include \"/etc/nftables.d/30-amneziawg.nft\""
                in_in=0
                inserted=1
            }
            { print }
        ' "$st_nft" > "${st_nft}.tmp"
        mv -f "${st_nft}.tmp" "$st_nft"
    fi

    if ! grep -Fq 'include "/etc/nftables.d/forward/*.nft"' "$st_nft"; then
        awk '
            /chain forward[[:space:]]*\{/ { in_fwd=1 }
            in_fwd && /^[[:space:]]*\}/ {
                print "        include \"/etc/nftables.d/forward/*.nft\""
                in_fwd=0
            }
            { print }
        ' "$st_nft" > "${st_nft}.tmp"
        mv -f "${st_nft}.tmp" "$st_nft"
    fi

    if ! grep -Fq 'include "/etc/nftables.d/tables/*.nft"' "$st_nft"; then
        printf '\ninclude "/etc/nftables.d/tables/*.nft"\n' >> "$st_nft"
    fi

    if ! nft -c -f "$st_nft"; then
        log_error "amneziawg" "Проверка синтаксиса nftables (nft -c -f) провалена!"
        rm -f "${OMEGA_NFT_DIR}/30-amneziawg.nft" "${OMEGA_NFT_DIR}/forward/30-amneziawg.nft" "${OMEGA_NFT_DIR}/tables/30-amneziawg-nat.nft"
        return 1
    fi

    install -m 0640 -o root -g root "$st_nft" "$OMEGA_NFT_CONF"
    systemctl reload nftables.service
    if systemctl is-active --quiet fail2ban.service; then
        systemctl restart fail2ban.service
    fi
    log_success "amneziawg" "Правила nftables (UDP ${awg_port}, forward, MSS clamping, IPv4 NAT) применены и Fail2ban синхронизирован."
}

# Генерация /etc/amnezia/amneziawg/awg0.conf в staging с учётом поддержки параметров AWG 3.1
_awg_render_config() {
    local stage_dir="$1"
    local awg_port="$2"

    secrets_ensure_amneziawg "$awg_port" || return 1

    local help_txt has_hp=0 has_rt=0 has_cpa=0
    help_txt="$(awg set --help 2>&1 || true)"
    grep -Fq 'header-protection-key' <<< "$help_txt" && has_hp=1
    grep -Fq 'random-trailers' <<< "$help_txt" && has_rt=1
    grep -Fq 'content-padding-addition' <<< "$help_txt" && has_cpa=1

    if [[ "$has_hp" -ne 1 ]]; then
        log_error "amneziawg" "Установленная версия awg-tools не поддерживает HeaderProtectionKey (требуется AmneziaWG 3.1)!"
        return 1
    fi

    local srv_priv cli_pub psk jc jmin jmax s1 s2 s3 s4 h1 h2 h3 h4 hp_key cpa
    srv_priv="$(secrets_get '.amneziawg.server_private_key')"
    cli_pub="$(secrets_get '.amneziawg.client_public_key')"
    psk="$(secrets_get '.amneziawg.preshared_key')"
    jc="$(secrets_get '.amneziawg.jc')"
    jmin="$(secrets_get '.amneziawg.jmin')"
    jmax="$(secrets_get '.amneziawg.jmax')"
    s1="$(secrets_get '.amneziawg.s1')"
    s2="$(secrets_get '.amneziawg.s2')"
    s3="$(secrets_get '.amneziawg.s3')"
    s4="$(secrets_get '.amneziawg.s4')"
    h1="$(secrets_get '.amneziawg.h1')"
    h2="$(secrets_get '.amneziawg.h2')"
    h3="$(secrets_get '.amneziawg.h3')"
    h4="$(secrets_get '.amneziawg.h4')"
    hp_key="$(secrets_get '.amneziawg.header_protection_key')"
    cpa="$(secrets_get '.amneziawg.content_padding_addition')"

    local st_conf="${stage_dir}/awg0.conf"
    (
        umask 077
        cat > "$st_conf" <<EOF
# Omega_Proxy — AmneziaWG 3.1 Server Configuration (${OMEGA_AWG_IFACE})
[Interface]
Address = ${OMEGA_AWG_SERVER_IP}
ListenPort = ${awg_port}
PrivateKey = ${srv_priv}
MTU = 1280
Jc = ${jc}
Jmin = ${jmin}
Jmax = ${jmax}
S1 = ${s1}
S2 = ${s2}
S3 = ${s3}
S4 = ${s4}
H1 = ${h1}
H2 = ${h2}
H3 = ${h3}
H4 = ${h4}
HeaderProtectionKey = ${hp_key}
EOF
        if [[ "$has_rt" -eq 1 ]]; then
            printf 'RandomTrailers = on\n' >> "$st_conf"
        fi
        if [[ "$has_cpa" -eq 1 && -n "$cpa" ]]; then
            printf 'ContentPaddingAddition = %s\n' "$cpa" >> "$st_conf"
        fi
        cat >> "$st_conf" <<EOF

[Peer]
# default-client
PublicKey = ${cli_pub}
PresharedKey = ${psk}
AllowedIPs = ${OMEGA_AWG_CLIENT_IP}
EOF
    )

    state_update_jq '.components.amneziawg.protocol = "3.1" | .components.amneziawg.random_trailers = ($rt == "1") | .components.amneziawg.content_padding = ($cp == "1")' \
        --arg rt "$has_rt" --arg cp "$has_cpa"
    log_info "amneziawg" "Конфигурация AmneziaWG 3.1 подготовлена (port=${awg_port}/udp, MTU=1280, HeaderProtection=1, RandomTrailers=${has_rt}, ContentPadding=${has_cpa})."
}

# Сторожевой хук ядра /etc/kernel/postinst.d/99-omega-awg-dkms-check (защита от поломок DKMS)
_awg_install_kernel_watchdog() {
    mkdir -p /etc/kernel/postinst.d
    cat > "$OMEGA_AWG_DKMS_HOOK" <<EOF
#!/usr/bin/env bash
# Omega_Proxy — проверка успешной сборки DKMS модуля amneziawg при установке нового ядра
set -u

NEW_KERNEL="\${1:-}"
[ -z "\$NEW_KERNEL" ] && exit 0
command -v dkms >/dev/null 2>&1 || exit 0

DKMS_OUT="\$(dkms status amneziawg -k "\$NEW_KERNEL" 2>/dev/null || true)"
case "\$DKMS_OUT" in
    *installed*)
        rm -f /etc/update-motd.d/99-omega-awg-warning 2>/dev/null || true
        exit 0
        ;;
    *)
        echo "[OMEGA_PROXY WARNING] DKMS модуль amneziawg НЕ собрался для нового ядра \${NEW_KERNEL}!" >&2
        echo "[OMEGA_PROXY WARNING] НЕ перезагружайте сервер до проверки /var/lib/dkms/amneziawg/*/build/make.log!" >&2
        mkdir -p /etc/update-motd.d
        cat > /etc/update-motd.d/99-omega-awg-warning <<WARN_EOF
#!/bin/sh
echo "========================================================================"
echo "WARNING [Omega_Proxy]: amneziawg DKMS NOT built for kernel \${NEW_KERNEL}!"
echo "Check /var/lib/dkms/amneziawg/*/build/make.log before rebooting."
echo "========================================================================"
WARN_EOF
        chmod 0755 /etc/update-motd.d/99-omega-awg-warning
        if command -v jq >/dev/null 2>&1 && [ -f "${OMEGA_STATE_FILE}" ]; then
            TMP_ST="\$(mktemp "${OMEGA_STATE_DIR}/.state.awg.XXXXXX")"
            if jq --arg k "\$NEW_KERNEL" '.components.amneziawg.dkms_broken_kernel = \$k' "${OMEGA_STATE_FILE}" > "\$TMP_ST"; then
                mv -f "\$TMP_ST" "${OMEGA_STATE_FILE}"
            else
                rm -f "\$TMP_ST"
            fi
        fi
        exit 0
        ;;
esac
EOF
    chmod 0755 "$OMEGA_AWG_DKMS_HOOK"
    chown root:root "$OMEGA_AWG_DKMS_HOOK"
    log_success "amneziawg" "Установлен сторожевой хук ядра DKMS (${OMEGA_AWG_DKMS_HOOK})."
}

# Полная транзакционная установка и запуск AmneziaWG 3.1
amneziawg_install_and_configure() {
    amneziawg_install_packages || return 1

    local awg_port
    awg_port="$(_awg_choose_port)" || return 1

    tx_begin "install-amneziawg" "awg-quick@${OMEGA_AWG_IFACE}" || return 1
    local st_dir
    st_dir="$(tx_stage_dir)"

    if ! _awg_render_config "$st_dir" "$awg_port"; then
        tx_rollback "Ошибка подготовки конфигурации AmneziaWG 3.1"
        return 1
    fi

    if ! _awg_configure_sysctl; then
        tx_rollback "Ошибка включения IPv4 forwarding"
        return 1
    fi

    if ! _awg_configure_firewall "$awg_port" "$st_dir"; then
        tx_rollback "Ошибка настройки правил nftables для AmneziaWG 3.1"
        return 1
    fi

    mkdir -p "$OMEGA_AWG_DIR"
    chown root:root "$OMEGA_AWG_DIR"
    chmod 0700 "$OMEGA_AWG_DIR"

    # Останавливаем интерфейс, если уже поднят (идемпотентный перезапуск)
    if ip link show "$OMEGA_AWG_IFACE" >/dev/null 2>&1; then
        systemctl stop "awg-quick@${OMEGA_AWG_IFACE}.service" 2>/dev/null || awg-quick down "$OMEGA_AWG_IFACE" 2>/dev/null || true
    fi

    install -m 0600 -o root -g root "${st_dir}/awg0.conf" "$OMEGA_AWG_CONF"
    systemctl enable "awg-quick@${OMEGA_AWG_IFACE}.service" >/dev/null 2>&1

    if ! systemctl start "awg-quick@${OMEGA_AWG_IFACE}.service"; then
        journalctl -u "awg-quick@${OMEGA_AWG_IFACE}.service" -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        awg-quick down "$OMEGA_AWG_IFACE" 2>/dev/null || true
        tx_rollback "Сбой запуска awg-quick@${OMEGA_AWG_IFACE}.service"
        return 1
    fi

    if ! tx_verify_service "awg-quick@${OMEGA_AWG_IFACE}" 5 \
        || ! ip link show "$OMEGA_AWG_IFACE" >/dev/null 2>&1 \
        || ! tx_verify_udp_port "$awg_port"; then
        awg-quick down "$OMEGA_AWG_IFACE" 2>/dev/null || true
        tx_rollback "Health-check интерфейса ${OMEGA_AWG_IFACE} или порта ${awg_port}/UDP не пройден"
        return 1
    fi

    _awg_install_kernel_watchdog
    tx_commit

    state_update_jq '.proxy.components.amneziawg = "installed" | .components.amneziawg.port = ($p | tonumber)' --arg p "$awg_port"
    log_success "amneziawg" "AmneziaWG 3.1 (${OMEGA_AWG_IFACE}, ${awg_port}/udp, MTU 1280, IPv4 NAT) успешно установлен, запущен и проверен."
}
