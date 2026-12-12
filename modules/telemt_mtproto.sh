#!/usr/bin/env bash
# shellcheck shell=bash
# Omega_Proxy — изолированный модуль TeleMT MTProto Proxy (Fake-TLS ee + Self-SNI-Steal)
# Полностью независим от TeleMT Web Proxy (telemt.service / tproxy-server.service / /usr/local/bin/telemt).

: "${OMEGA_TELEMT_MTPROTO_OPT_DIR:=/opt/telemt-mtproto}"
: "${OMEGA_TELEMT_MTPROTO_BIN:=/opt/telemt-mtproto/bin/telemt-mtproto}"
: "${OMEGA_TELEMT_MTPROTO_ETC_DIR:=/etc/telemt-mtproto}"
: "${OMEGA_TELEMT_MTPROTO_CONF:=/etc/telemt-mtproto/config.toml}"
: "${OMEGA_TELEMT_MTPROTO_VAR_DIR:=/var/lib/telemt-mtproto}"
: "${OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR:=/var/lib/telemt-mtproto/tlsfront}"
: "${OMEGA_TELEMT_MTPROTO_NFT_FILE:=/etc/nftables.d/tables/50-telemt-mtproto.nft}"
: "${OMEGA_TELEMT_MTPROTO_UNIT:=/etc/systemd/system/telemt-mtproto.service}"
: "${OMEGA_TELEMT_MTPROTO_USER:=telemt-mtproto}"
: "${OMEGA_TELEMT_MTPROTO_DEFAULT_PORT:=8443}"

TELEMT_MTPROTO_TMP_DIR=""

_telemt_mtproto_cleanup_tmp() {
    if [[ -n "${TELEMT_MTPROTO_TMP_DIR:-}" && -d "$TELEMT_MTPROTO_TMP_DIR" ]]; then
        rm -rf "$TELEMT_MTPROTO_TMP_DIR"
        TELEMT_MTPROTO_TMP_DIR=""
    fi
}

# Получение домена маскировки строго из роли TeleMT Web Proxy (подмена другим доменом запрещена)
_telemt_mtproto_get_sni_domain() {
    local dom=""
    local cfg_file="${OMEGA_CONFIG_FILE:-/etc/omega-proxy/config.json}"
    if [[ -f "$cfg_file" ]]; then
        dom="$(jq -r '.domains.roles.telemt // empty' "$cfg_file" 2>/dev/null)" || dom=""
    fi
    if [[ -z "$dom" ]]; then
        log_error "telemt-mtproto" "В config.json не найден домен TeleMT Web Proxy (.domains.roles.telemt). Самостоятельная подмена домена запрещена — сначала настройте TeleMT Web Proxy."
        return 1
    fi
    printf '%s' "$dom"
}

# Проверка доступности и отсутствия конфликтов TCP-порта (1025..65535)
_telemt_mtproto_port_is_available() {
    local port="$1"
    local allow_self="${2:-0}"

    if [[ ! "$port" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    if (( port < 1025 || port > 65535 )); then
        return 1
    fi

    local ssh_p="" awg_p="" m_tcp="" m_udp="" m_tcp_r="" m_udp_r="" self_p=""
    ssh_p="$(state_get '.init.ssh_port' '' 2>/dev/null)" || ssh_p=""
    awg_p="$(secrets_get '.amneziawg.port' 2>/dev/null)" || awg_p=""
    m_tcp="$(secrets_get '.mieru.tcp_port' 2>/dev/null)" || m_tcp=""
    m_udp="$(secrets_get '.mieru.udp_port' 2>/dev/null)" || m_udp=""
    m_tcp_r="$(secrets_get '.mieru.tcp_port_range' 2>/dev/null)" || m_tcp_r=""
    m_udp_r="$(secrets_get '.mieru.udp_port_range' 2>/dev/null)" || m_udp_r=""
    self_p="$(secrets_get '.telemt_mtproto.port' 2>/dev/null)" || self_p=""

    local reserved
    for reserved in 22 53 80 443 2019 2398 5355 8080 8081 9090 9091 10443 "$ssh_p" "$awg_p" "$m_tcp" "$m_udp"; do
        if [[ -n "$reserved" && "$reserved" != "null" && "$port" == "$reserved" ]]; then
            return 1
        fi
    done

    local r_spec rs re
    for r_spec in "$m_tcp_r" "$m_udp_r"; do
        if [[ "$r_spec" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            rs="${BASH_REMATCH[1]}"
            re="${BASH_REMATCH[2]}"
            if (( port >= rs && port <= re )); then
                return 1
            fi
        fi
    done

    if [[ "$allow_self" -eq 1 && -n "$self_p" && "$self_p" != "null" && "$port" == "$self_p" ]]; then
        return 0
    fi

    local listen_addrs=""
    listen_addrs="$(ss -tlnH 2>/dev/null | tr -s ' ' | cut -d' ' -f4)" || listen_addrs=""
    if grep -Eq ":${port}$" <<< "$listen_addrs"; then
        return 1
    fi
    return 0
}

_telemt_mtproto_pick_free_port() {
    if _telemt_mtproto_port_is_available "$OMEGA_TELEMT_MTPROTO_DEFAULT_PORT" 1; then
        printf '%s' "$OMEGA_TELEMT_MTPROTO_DEFAULT_PORT"
        return 0
    fi

    local tries cand
    for (( tries = 0; tries < 80; tries++ )); do
        cand=$(( 20000 + (RANDOM % 40000) ))
        if _telemt_mtproto_port_is_available "$cand" 0; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

# Выбор и сохранение TCP-порта (по умолчанию 8443)
_telemt_mtproto_choose_port() {
    local reconfigure="${1:-0}"
    local cur_port=""
    cur_port="$(secrets_get '.telemt_mtproto.port')"
    if [[ "$cur_port" == "null" ]]; then
        cur_port=""
    fi

    if [[ "$reconfigure" -ne 1 && -n "$cur_port" ]]; then
        if _telemt_mtproto_port_is_available "$cur_port" 1; then
            log_info "telemt-mtproto" "Используется сохранённый TCP-порт TeleMT MTProto: ${cur_port}."
            return 0
        fi
        log_warning "telemt-mtproto" "Сохранённый порт ${cur_port} занят — требуется выбор нового порта."
    fi

    local default_p="" input_p=""
    if ! default_p="$(_telemt_mtproto_pick_free_port)"; then
        log_error "telemt-mtproto" "Не удалось подобрать свободный TCP-порт для TeleMT MTProto."
        return 1
    fi

    while true; do
        printf '  TCP-порт для TeleMT MTProto (1025-65535) [%s]: ' "$default_p"
        if ! read -r input_p; then
            input_p="$default_p"
        fi
        input_p="${input_p:-$default_p}"
        if _telemt_mtproto_port_is_available "$input_p" 1; then
            break
        fi
        log_warning "telemt-mtproto" "Порт '${input_p}' некорректен, зарезервирован или уже занят. Укажите другой порт."
    done

    secrets_update_jq '.telemt_mtproto.port = ($p | tonumber)' --arg p "$input_p"
    log_info "telemt-mtproto" "Выбран выделенный TCP-порт TeleMT MTProto: ${input_p}."
}

_telemt_mtproto_ensure_user_and_dirs() {
    if ! id -u "$OMEGA_TELEMT_MTPROTO_USER" >/dev/null 2>&1; then
        useradd --system \
            --home-dir "$OMEGA_TELEMT_MTPROTO_VAR_DIR" \
            --no-create-home \
            --shell /usr/sbin/nologin \
            --user-group "$OMEGA_TELEMT_MTPROTO_USER"
        log_info "telemt-mtproto" "Создан системный пользователь '${OMEGA_TELEMT_MTPROTO_USER}' (без shell)."
    fi

    mkdir -p "${OMEGA_TELEMT_MTPROTO_OPT_DIR}/bin" \
             "$OMEGA_TELEMT_MTPROTO_ETC_DIR" \
             "$OMEGA_TELEMT_MTPROTO_VAR_DIR" \
             "$OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR"

    chown root:root "$OMEGA_TELEMT_MTPROTO_OPT_DIR" "${OMEGA_TELEMT_MTPROTO_OPT_DIR}/bin"
    chmod 0755 "$OMEGA_TELEMT_MTPROTO_OPT_DIR" "${OMEGA_TELEMT_MTPROTO_OPT_DIR}/bin"

    chown "root:${OMEGA_TELEMT_MTPROTO_USER}" "$OMEGA_TELEMT_MTPROTO_ETC_DIR"
    chmod 0750 "$OMEGA_TELEMT_MTPROTO_ETC_DIR"

    chown -R "${OMEGA_TELEMT_MTPROTO_USER}:${OMEGA_TELEMT_MTPROTO_USER}" "$OMEGA_TELEMT_MTPROTO_VAR_DIR"
    chmod 0750 "$OMEGA_TELEMT_MTPROTO_VAR_DIR" "$OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR"
}

# Загрузка и установка отдельного официального статического бинарника musl из telemt/telemt с проверкой SHA-256
telemt_mtproto_install_binary() {
    local force_reinstall="${1:-0}"
    if [[ "$force_reinstall" -ne 1 && -x "$OMEGA_TELEMT_MTPROTO_BIN" ]]; then
        local cur_ver="unknown"
        cur_ver="$("$OMEGA_TELEMT_MTPROTO_BIN" --version 2>/dev/null | head -n1)" || cur_ver="unknown"
        log_info "telemt-mtproto" "Бинарник TeleMT MTProto уже установлен (${cur_ver} -> ${OMEGA_TELEMT_MTPROTO_BIN}) — пропуск."
        return 0
    fi

    local arch="" asset_name=""
    arch="$(dpkg --print-architecture 2>/dev/null)" || arch="$(uname -m)"
    case "$arch" in
        amd64|x86_64)  asset_name="telemt-x86_64-linux-musl.tar.gz" ;;
        arm64|aarch64) asset_name="telemt-aarch64-linux-musl.tar.gz" ;;
        *)
            log_error "telemt-mtproto" "Неподдерживаемая архитектура: ${arch}."
            return 1
            ;;
    esac

    TELEMT_MTPROTO_TMP_DIR="$(mktemp -d /tmp/omega-telemt-mtproto-dl.XXXXXX)" || return 1
    chmod 0700 "$TELEMT_MTPROTO_TMP_DIR"
    local stage_dir="$TELEMT_MTPROTO_TMP_DIR"

    local release_json="" tag="" tar_url="" sha_url="" expected_sha="" actual_sha="" extracted_bin=""
    log_info "telemt-mtproto" "Получение данных о последнем официальном релизе telemt/telemt..."
    if ! release_json="$(curl -4fsSL --retry 3 --connect-timeout 15 --max-time 30 \
        "https://api.github.com/repos/telemt/telemt/releases/latest")"; then
        _telemt_mtproto_cleanup_tmp
        log_error "telemt-mtproto" "Не удалось получить метаданные релиза telemt/telemt."
        return 1
    fi

    tag="$(jq -r '.tag_name // empty' <<< "$release_json")"
    tar_url="$(jq -r --arg n "$asset_name" '
        .assets[]
        | select(.name == $n)
        | .browser_download_url
    ' <<< "$release_json")"
    tar_url="${tar_url%%$'\n'*}"

    sha_url="$(jq -r --arg n "${asset_name}.sha256" '
        .assets[]
        | select(.name == $n)
        | .browser_download_url
    ' <<< "$release_json")"
    sha_url="${sha_url%%$'\n'*}"

    if [[ -z "$tag" ]] ||
       [[ -z "$tar_url" ]] ||
       [[ -z "$sha_url" ]]; then
        _telemt_mtproto_cleanup_tmp
        log_error "telemt-mtproto" "В релизе '${tag:-unknown}' не найдены ассеты ${asset_name} и ${asset_name}.sha256."
        return 1
    fi

    log_info "telemt-mtproto" "Загрузка ${asset_name} (${tag}) и контрольной суммы SHA-256..."
    if ! curl -4fsSL --retry 3 --connect-timeout 15 --max-time 120 "$tar_url" -o "${stage_dir}/${asset_name}"; then
        _telemt_mtproto_cleanup_tmp
        log_error "telemt-mtproto" "Ошибка загрузки архива ${asset_name}."
        return 1
    fi
    if ! curl -4fsSL --retry 3 --connect-timeout 15 --max-time 30 "$sha_url" -o "${stage_dir}/${asset_name}.sha256"; then
        _telemt_mtproto_cleanup_tmp
        log_error "telemt-mtproto" "Ошибка загрузки файла контрольной суммы ${asset_name}.sha256."
        return 1
    fi

    expected_sha="$(tr '\t' ' ' < "${stage_dir}/${asset_name}.sha256" | cut -d' ' -f1 | tr -d '\r\n' | tr '[:upper:]' '[:lower:]')"
    actual_sha="$(sha256sum "${stage_dir}/${asset_name}" | cut -d' ' -f1 | tr '[:upper:]' '[:lower:]')"
    if [[ ! "$expected_sha" =~ ^[0-9a-f]{64}$ ]] ||
       [[ "$expected_sha" != "$actual_sha" ]]; then
        _telemt_mtproto_cleanup_tmp
        log_error "telemt-mtproto" "Контрольная сумма SHA-256 для ${asset_name} НЕ СОВПАДАЕТ (ожидалось: ${expected_sha:-empty}, получено: ${actual_sha:-empty})."
        return 1
    fi
    log_success "telemt-mtproto" "Контрольная сумма SHA-256 для ${asset_name} подтверждена."

    if ! tar -C "$stage_dir" -xzf "${stage_dir}/${asset_name}"; then
        _telemt_mtproto_cleanup_tmp
        log_error "telemt-mtproto" "Ошибка распаковки ${asset_name}."
        return 1
    fi

    extracted_bin="$(find "$stage_dir" -maxdepth 3 -type f -name 'telemt' | head -n1)" || extracted_bin=""
    if [[ -z "$extracted_bin" ]] ||
       [[ ! -f "$extracted_bin" ]]; then
        _telemt_mtproto_cleanup_tmp
        log_error "telemt-mtproto" "В архиве ${asset_name} не обнаружен исполняемый файл telemt."
        return 1
    fi

    mkdir -p "${OMEGA_TELEMT_MTPROTO_OPT_DIR}/bin"
    chown root:root "$OMEGA_TELEMT_MTPROTO_OPT_DIR" "${OMEGA_TELEMT_MTPROTO_OPT_DIR}/bin"
    chmod 0755 "$OMEGA_TELEMT_MTPROTO_OPT_DIR" "${OMEGA_TELEMT_MTPROTO_OPT_DIR}/bin"
    install -m 0755 -o root -g root "$extracted_bin" "$OMEGA_TELEMT_MTPROTO_BIN"
    _telemt_mtproto_cleanup_tmp

    local installed_ver=""
    if ! installed_ver="$("$OMEGA_TELEMT_MTPROTO_BIN" --version 2>/dev/null | head -n1)"; then
        log_error "telemt-mtproto" "Установленный бинарник ${OMEGA_TELEMT_MTPROTO_BIN} не проходит проверку --version."
        return 1
    fi

    log_success "telemt-mtproto" "Изолированный бинарник ${installed_ver} установлен в ${OMEGA_TELEMT_MTPROTO_BIN}."
}

# Генерация конфига /etc/telemt-mtproto/config.toml (строго Fake-TLS ee + Self-SNI-Steal)
_telemt_mtproto_render_config() {
    local dest_file="$1"
    local sni_domain="" m_secret="" m_port=""
    sni_domain="$(_telemt_mtproto_get_sni_domain)" || return 1
    m_secret="$(secrets_get '.telemt_mtproto.secret' | tr '[:upper:]' '[:lower:]')"
    m_port="$(secrets_get '.telemt_mtproto.port')"

    if [[ ! "$m_secret" =~ ^[0-9a-f]{32}$ ]]; then
        log_error "telemt-mtproto" "Некорректный формат секрета TeleMT MTProto (требуется 32 hex-символа)."
        return 1
    fi
    if [[ ! "$m_port" =~ ^[0-9]+$ ]]; then
        log_error "telemt-mtproto" "Не задан корректный порт TeleMT MTProto."
        return 1
    fi

    (
        umask 077
        cat > "$dest_file" <<EOF
# Omega_Proxy — изолированный TeleMT MTProto Proxy (Fake-TLS ee + Self-SNI-Steal)
# НЕ ИЗМЕНЯТЬ вручную: управляется модулем modules/telemt_mtproto.sh.

[general]
use_middle_proxy = true
fast_mode = true
log_level = "normal"

[general.modes]
classic = false
secure = false
tls = true

[general.links]
show = []

[network]
ipv4 = true
ipv6 = false
prefer = 4

[server]
port = ${m_port}
listen_addr_ipv4 = "0.0.0.0"
max_connections = 1024
client_mss = "tspu"
client_mss_bulk = "1400"

[server.api]
enabled = false

[[server.listeners]]
ip = "0.0.0.0"

[censorship]
tls_domain = "${sni_domain}"
mask = true
mask_host = "127.0.0.1"
mask_port = 443
unknown_sni_action = "mask"
tls_emulation = true
tls_front_dir = "${OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR}"

[access.users]
default = "${m_secret}"
EOF
    )
}

# Построение ee-секрета (ee + 32 hex + hex(sni_domain)) без записи в журналы
telemt_mtproto_build_ee_secret() {
    local sni_domain="" m_secret=""
    sni_domain="$(_telemt_mtproto_get_sni_domain 2>/dev/null)" || return 1
    m_secret="$(secrets_get '.telemt_mtproto.secret' | tr '[:upper:]' '[:lower:]')"
    if [[ ! "$m_secret" =~ ^[0-9a-f]{32}$ ]]; then
        return 1
    fi

    python3 - "$m_secret" "$sni_domain" <<'PYEOF'
import sys
sec_hex = sys.argv[1].lower()
dom_hex = sys.argv[2].encode("ascii").hex()
print(f"ee{sec_hex}{dom_hex}")
PYEOF
}

# Построение клиентских ссылок tg://proxy и https://t.me/proxy (разделены переводом строки)
# shellcheck disable=SC2120
telemt_mtproto_build_links() {
    local pub_ip="${1:-}"
    if [[ -z "$pub_ip" ]]; then
        pub_ip="$(jq -r '.server_ipv4 // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null)" || pub_ip=""
    fi
    local m_port="" ee_sec=""
    m_port="$(secrets_get '.telemt_mtproto.port')"
    ee_sec="$(telemt_mtproto_build_ee_secret)" || return 1
    if [[ -z "$pub_ip" || ! "$m_port" =~ ^[0-9]+$ ]]; then
        return 1
    fi

    printf 'tg://proxy?server=%s&port=%s&secret=%s\n' "$pub_ip" "$m_port" "$ee_sec"
    printf 'https://t.me/proxy?server=%s&port=%s&secret=%s\n' "$pub_ip" "$m_port" "$ee_sec"
}

_telemt_mtproto_install_systemd_unit() {
    cat > "$OMEGA_TELEMT_MTPROTO_UNIT" <<EOF
[Unit]
Description=Omega_Proxy TeleMT Standalone MTProto Proxy (Fake-TLS ee + Self-SNI-Steal)
After=network-online.target caddy.service
Wants=network-online.target caddy.service

[Service]
Type=simple
User=${OMEGA_TELEMT_MTPROTO_USER}
Group=${OMEGA_TELEMT_MTPROTO_USER}
WorkingDirectory=${OMEGA_TELEMT_MTPROTO_VAR_DIR}
ExecStart=${OMEGA_TELEMT_MTPROTO_BIN} ${OMEGA_TELEMT_MTPROTO_CONF}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
LimitCORE=0
UMask=0027

NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
ReadWritePaths=${OMEGA_TELEMT_MTPROTO_VAR_DIR}
ReadOnlyPaths=${OMEGA_TELEMT_MTPROTO_ETC_DIR}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$OMEGA_TELEMT_MTPROTO_UNIT"
    chown root:root "$OMEGA_TELEMT_MTPROTO_UNIT"
    systemctl daemon-reload
}

_telemt_mtproto_reload_firewall() {
    if ! nft -c -f "$OMEGA_NFT_CONF" >/dev/null 2>&1; then
        return 1
    fi
    if ! systemctl restart nftables.service; then
        return 1
    fi
    if systemctl is-active --quiet fail2ban.service 2>/dev/null; then
        if ! systemctl reload fail2ban.service >/dev/null 2>&1; then
            systemctl restart fail2ban.service >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

_telemt_mtproto_apply_firewall() {
    local m_port=""
    m_port="$(secrets_get '.telemt_mtproto.port')"
    if [[ ! "$m_port" =~ ^[0-9]+$ ]]; then
        log_error "telemt-mtproto" "Не задан TCP-порт TeleMT MTProto для открытия в nftables."
        return 1
    fi

    local nft_dir="" tmp_nft="" tmp_conf="" live_chain="" rule_str=""
    rule_str="tcp dport ${m_port} accept"
    nft_dir="$(dirname "$OMEGA_TELEMT_MTPROTO_NFT_FILE")"
    mkdir -p "$nft_dir"
    chmod 0750 "$nft_dir"
    chown root:root "$nft_dir"
    if [[ ! -f "${nft_dir}/00-keep.nft" ]]; then
        printf '# Omega_Proxy — модульные таблицы nftables (AmneziaWG, Mieru, TeleMT MTProto)\n' > "${nft_dir}/00-keep.nft"
        chmod 0640 "${nft_dir}/00-keep.nft"
        chown root:root "${nft_dir}/00-keep.nft"
    fi
    if [[ -f "$OMEGA_NFT_CONF" ]] && ! grep -Fq 'include "/etc/nftables.d/tables/*.nft"' "$OMEGA_NFT_CONF"; then
        tmp_conf="$(mktemp "${OMEGA_NFT_DIR}/.nftables.conf.XXXXXX")" || return 1
        cp -a "$OMEGA_NFT_CONF" "$tmp_conf"
        printf '\n# Модульные таблицы протоколов (AmneziaWG, Mieru, TeleMT MTProto)\ninclude "/etc/nftables.d/tables/*.nft"\n' >> "$tmp_conf"
        chmod 0640 "$tmp_conf"
        chown root:root "$tmp_conf"
        if ! nft -c -f "$tmp_conf" >/dev/null 2>&1; then
            rm -f "$tmp_conf"
            log_error "telemt-mtproto" "Ошибка проверки ${OMEGA_NFT_CONF} при добавлении include tables/*.nft."
            return 1
        fi
        mv -f "$tmp_conf" "$OMEGA_NFT_CONF"
    fi

    tmp_nft="$(mktemp "${nft_dir}/.50-telemt-mtproto.XXXXXX")" || return 1
    {
        printf '# Omega_Proxy — изолированные правила firewall для TeleMT MTProto\n'
        printf 'table inet omega_filter {\n'
        printf '    chain input {\n'
        printf '        %s\n' "$rule_str"
        printf '    }\n'
        printf '}\n'
    } > "$tmp_nft"
    chmod 0640 "$tmp_nft"
    chown root:root "$tmp_nft"
    mv -f "$tmp_nft" "$OMEGA_TELEMT_MTPROTO_NFT_FILE"

    if ! _telemt_mtproto_reload_firewall; then
        rm -f "$OMEGA_TELEMT_MTPROTO_NFT_FILE"
        log_error "telemt-mtproto" "Ошибка проверки/применения ${OMEGA_NFT_CONF} после добавления ${OMEGA_TELEMT_MTPROTO_NFT_FILE}."
        return 1
    fi

    live_chain="$(nft -n list chain inet omega_filter input 2>/dev/null)" || live_chain=""
    if ! grep -Fq "$rule_str" <<< "$live_chain"; then
        rm -f "$OMEGA_TELEMT_MTPROTO_NFT_FILE"
        _telemt_mtproto_reload_firewall || true
        log_error "telemt-mtproto" "Правило '${rule_str}' не обнаружено в активной цепочке inet omega_filter input."
        return 1
    fi

    log_success "telemt-mtproto" "Порт ${m_port}/TCP открыт в ${OMEGA_TELEMT_MTPROTO_NFT_FILE} и подтверждён в активном ruleset (Fail2ban синхронизирован)."
}

_telemt_mtproto_rollback_install() {
    local reason="$1"
    local had_unit="$2"
    local had_nft="$3"
    local had_conf="$4"

    tx_rollback "$reason"
    if [[ "$had_unit" -eq 0 ]]; then
        systemctl disable --now telemt-mtproto.service >/dev/null 2>&1 || true
        rm -f "$OMEGA_TELEMT_MTPROTO_UNIT"
        systemctl daemon-reload 2>/dev/null || true
    fi
    if [[ "$had_nft" -eq 0 ]]; then
        rm -f "$OMEGA_TELEMT_MTPROTO_NFT_FILE"
        _telemt_mtproto_reload_firewall || true
    fi
    if [[ "$had_conf" -eq 0 ]]; then
        rm -f "$OMEGA_TELEMT_MTPROTO_CONF"
    fi
    if [[ "$had_unit" -eq 1 ]]; then
        systemctl daemon-reload 2>/dev/null || true
        _telemt_mtproto_reload_firewall || true
        systemctl restart telemt-mtproto.service >/dev/null 2>&1 || true
    fi
}

# Основная транзакционная установка / переприменение TeleMT MTProto
# shellcheck disable=SC2120
telemt_mtproto_install_and_configure() {
    local reconfigure=0
    if [[ "${1:-}" == "--reconfigure" ]]; then
        reconfigure=1
    fi

    local sni_domain=""
    sni_domain="$(_telemt_mtproto_get_sni_domain)" || return 1

    if ! secrets_ensure_telemt_mtproto; then
        log_error "telemt-mtproto" "Не удалось инициализировать секрет TeleMT MTProto."
        return 1
    fi
    _telemt_mtproto_choose_port "$reconfigure" || return 1
    _telemt_mtproto_ensure_user_and_dirs || return 1
    telemt_mtproto_install_binary 0 || return 1

    local had_unit=0 had_nft=0 had_conf=0
    [[ -f "$OMEGA_TELEMT_MTPROTO_UNIT" ]] && had_unit=1
    [[ -f "$OMEGA_TELEMT_MTPROTO_NFT_FILE" ]] && had_nft=1
    [[ -f "$OMEGA_TELEMT_MTPROTO_CONF" ]] && had_conf=1

    tx_begin "install-telemt-mtproto" "telemt-mtproto" || return 1

    local st_dir="" st_conf="" m_port=""
    st_dir="$(tx_stage_dir)"
    if [[ -z "$st_dir" ]] ||
       [[ ! -d "$st_dir" ]]; then
        _telemt_mtproto_rollback_install "Отсутствует staging-каталог транзакции" "$had_unit" "$had_nft" "$had_conf"
        return 1
    fi
    st_conf="${st_dir}/config.toml"

    if ! _telemt_mtproto_render_config "$st_conf"; then
        _telemt_mtproto_rollback_install "Ошибка генерации ${OMEGA_TELEMT_MTPROTO_CONF}" "$had_unit" "$had_nft" "$had_conf"
        return 1
    fi

    install -m 0640 -o root -g "$OMEGA_TELEMT_MTPROTO_USER" "$st_conf" "$OMEGA_TELEMT_MTPROTO_CONF"

    if ! _telemt_mtproto_apply_firewall; then
        _telemt_mtproto_rollback_install "Ошибка применения правил nftables для TeleMT MTProto" "$had_unit" "$had_nft" "$had_conf"
        return 1
    fi

    _telemt_mtproto_install_systemd_unit
    systemctl enable telemt-mtproto.service >/dev/null 2>&1 || true

    if ! systemctl restart telemt-mtproto.service; then
        journalctl -u telemt-mtproto.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        _telemt_mtproto_rollback_install "Сбой запуска telemt-mtproto.service" "$had_unit" "$had_nft" "$had_conf"
        return 1
    fi

    m_port="$(secrets_get '.telemt_mtproto.port')"
    local wait_i ready=0
    for (( wait_i = 1; wait_i <= 12; wait_i++ )); do
        if systemctl is-active --quiet telemt-mtproto.service && tx_verify_tcp_port "$m_port"; then
            ready=1
            break
        fi
        sleep 1
    done

    if [[ "$ready" -ne 1 ]]; then
        journalctl -u telemt-mtproto.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        _telemt_mtproto_rollback_install "Health-check telemt-mtproto.service или порта ${m_port}/TCP не пройден" "$had_unit" "$had_nft" "$had_conf"
        return 1
    fi

    tx_commit
    state_update_jq '.proxy.components.telemt_mtproto = "installed"'
    log_success "telemt-mtproto" "TeleMT MTProto запущен (порт: ${m_port}/TCP, Fake-TLS ee, Self-SNI-Steal -> ${sni_domain} через 127.0.0.1:443)."
}

telemt_mtproto_start() {
    if [[ ! -f "$OMEGA_TELEMT_MTPROTO_UNIT" ]]; then
        log_warning "telemt-mtproto" "Служба telemt-mtproto.service не установлена."
        return 1
    fi
    if systemctl start telemt-mtproto.service; then
        local m_port="" wait_i
        m_port="$(secrets_get '.telemt_mtproto.port')"
        for (( wait_i = 1; wait_i <= 10; wait_i++ )); do
            if systemctl is-active --quiet telemt-mtproto.service && [[ -n "$m_port" ]] && tx_verify_tcp_port "$m_port"; then
                log_success "telemt-mtproto" "Служба telemt-mtproto.service запущена (порт ${m_port}/TCP активен)."
                return 0
            fi
            sleep 1
        done
    fi
    log_error "telemt-mtproto" "Не удалось запустить telemt-mtproto.service."
    return 1
}

telemt_mtproto_stop() {
    if systemctl stop telemt-mtproto.service 2>/dev/null; then
        log_success "telemt-mtproto" "Служба telemt-mtproto.service остановлена."
        return 0
    fi
    log_warning "telemt-mtproto" "Служба telemt-mtproto.service уже остановлена или не установлена."
    return 0
}

telemt_mtproto_restart() {
    telemt_mtproto_stop || true
    telemt_mtproto_start
}

telemt_mtproto_logs() {
    local lines="${1:-60}"
    ui_header "Журнал TeleMT MTProto (telemt-mtproto.service, последние ${lines} строк)"
    if ! journalctl -u telemt-mtproto.service -n "$lines" --no-pager 2>/dev/null; then
        log_warning "telemt-mtproto" "Журнал telemt-mtproto.service пуст или недоступен."
    fi
}

# Диагностика статуса, прав, firewall и живого Self-SNI-Steal (без вывода секрета в лог)
telemt_mtproto_status() {
    ui_header "Статус и диагностика TeleMT MTProto"

    local svc_st="inactive" ver="не установлен" pid="0" rss="-"
    local m_port="" sni_d="" pub_ip="" live_nft=""
    svc_st="$(systemctl is-active telemt-mtproto.service 2>/dev/null)" || svc_st="inactive"
    pid="$(systemctl show -p MainPID --value telemt-mtproto.service 2>/dev/null)" || pid="0"
    if [[ -x "$OMEGA_TELEMT_MTPROTO_BIN" ]]; then
        ver="$("$OMEGA_TELEMT_MTPROTO_BIN" --version 2>/dev/null | head -n1)" || ver="unknown"
    fi
    if [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 0 && -r "/proc/${pid}/status" ]]; then
        rss="$(awk '/^VmRSS:/ {printf "%.1f MiB", $2/1024}' "/proc/${pid}/status" 2>/dev/null)" || rss="-"
    fi

    m_port="$(secrets_get '.telemt_mtproto.port' 2>/dev/null)" || m_port=""
    if [[ "$m_port" == "null" ]]; then
        m_port=""
    fi
    sni_d="$(jq -r '.domains.roles.telemt // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null)" || sni_d=""
    pub_ip="$(jq -r '.server_ipv4 // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null)" || pub_ip=""

    printf '  Служба            : telemt-mtproto.service (%s, PID=%s, RSS=%s)\n' "$svc_st" "$pid" "$rss"
    printf '  Бинарник          : %s (%s)\n' "$OMEGA_TELEMT_MTPROTO_BIN" "$ver"
    printf '  Конфигурация      : %s\n' "$OMEGA_TELEMT_MTPROTO_CONF"
    printf '  Порт / Протокол   : %s/TCP (Fake-TLS ee, client_mss=tspu/1400)\n' "${m_port:--}"
    printf '  Self-SNI-Steal    : %s -> 127.0.0.1:443\n' "${sni_d:--}"

    live_nft="$(nft -n list chain inet omega_filter input 2>/dev/null)" || live_nft=""
    if [[ -n "$m_port" ]] && grep -Fq "tcp dport ${m_port} accept" <<< "$live_nft"; then
        printf '  Firewall (nft)    : %bOK (tcp dport %s accept)%b\n' "$UI_GREEN" "$m_port" "$UI_RESET"
    else
        printf '  Firewall (nft)    : %bНЕ НАЙДЕНО%b\n' "$UI_YELLOW" "$UI_RESET"
    fi

    if [[ -d "$OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR" ]]; then
        local front_cnt="0"
        front_cnt="$(find "$OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR" -maxdepth 2 -type f 2>/dev/null | wc -l)"
        printf '  Кэш tlsfront      : %s (файлов: %s)\n' "$OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR" "$front_cnt"
    fi

    if [[ "$svc_st" == "active" && -n "$m_port" && -n "$sni_d" && -n "$pub_ip" ]]; then
        local http_code="000"
        http_code="$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 6 \
            --resolve "${sni_d}:${m_port}:${pub_ip}" "https://${sni_d}:${m_port}/" 2>/dev/null)" || http_code="000"
        if [[ "$http_code" == "200" ]]; then
            printf '  Маскировка HTTPS  : %bPASS (HTTP 200 по https://%s:%s/)%b\n' "$UI_GREEN" "$sni_d" "$m_port" "$UI_RESET"
        else
            printf '  Маскировка HTTPS  : %bWARN (HTTP %s по https://%s:%s/)%b\n' "$UI_YELLOW" "$http_code" "$sni_d" "$m_port" "$UI_RESET"
        fi
    fi

    local web_mt_st="inactive" web_tp_st="inactive"
    web_mt_st="$(systemctl is-active telemt.service 2>/dev/null)" || web_mt_st="inactive"
    web_tp_st="$(systemctl is-active tproxy-server.service 2>/dev/null)" || web_tp_st="inactive"
    printf '  TeleMT Web Proxy  : telemt.service (%s), tproxy-server.service (%s)\n' "$web_mt_st" "$web_tp_st"
}

# Независимое обновление бинарника /opt/telemt-mtproto/bin/telemt-mtproto (с откатом при сбое)
telemt_mtproto_update_binary() {
    if [[ ! -x "$OMEGA_TELEMT_MTPROTO_BIN" ]]; then
        log_warning "telemt-mtproto" "Бинарник ${OMEGA_TELEMT_MTPROTO_BIN} не установлен."
        return 1
    fi

    local bak_id="" bin_bak=""
    backup_create "pre-update-telemt-mtproto" bak_id || return 1
    bin_bak="$(mktemp /tmp/telemt-mtproto-bin-bak.XXXXXX)" || return 1
    cp -a "$OMEGA_TELEMT_MTPROTO_BIN" "$bin_bak"
    chmod 0700 "$bin_bak"

    if ! telemt_mtproto_install_binary 1; then
        mv -f "$bin_bak" "$OMEGA_TELEMT_MTPROTO_BIN"
        chmod 0755 "$OMEGA_TELEMT_MTPROTO_BIN"
        chown root:root "$OMEGA_TELEMT_MTPROTO_BIN"
        log_error "telemt-mtproto" "Обновление бинарника прервано — восстановлена прежняя версия (снимок ${bak_id})."
        return 1
    fi

    if ! telemt_mtproto_restart; then
        log_warning "telemt-mtproto" "Новая версия не прошла health-check — выполняется откат бинарника..."
        mv -f "$bin_bak" "$OMEGA_TELEMT_MTPROTO_BIN"
        chmod 0755 "$OMEGA_TELEMT_MTPROTO_BIN"
        chown root:root "$OMEGA_TELEMT_MTPROTO_BIN"
        telemt_mtproto_restart || true
        log_error "telemt-mtproto" "Выполнен откат на предыдущий бинарник (снимок ${bak_id})."
        return 1
    fi

    rm -f "$bin_bak"
    log_success "telemt-mtproto" "Бинарник TeleMT MTProto успешно обновлён без перезапуска остальных служб."
}

# Ротация секрета ee с сохранением порта и синхронизацией портала
telemt_mtproto_rotate_secret() {
    if ! protocols_is_enabled telemt_mtproto && [[ ! -f "$OMEGA_TELEMT_MTPROTO_CONF" ]]; then
        log_warning "telemt-mtproto" "TeleMT MTProto не установлен на этом сервере."
        return 1
    fi

    local bak_id=""
    backup_create "pre-rotate-telemt-mtproto" bak_id || return 1
    secrets_ensure_telemt_mtproto --rotate || return 1
    if telemt_mtproto_install_and_configure && portal_install_and_configure; then
        log_success "telemt-mtproto" "Секрет ee TeleMT MTProto ротирован и синхронизирован с порталом (снимок ${bak_id})."
        return 0
    fi
    log_error "telemt-mtproto" "Ошибка применения нового секрета TeleMT MTProto (снимок ${bak_id})."
    return 1
}

# Переустановка TeleMT MTProto без воздействия на остальные компоненты
telemt_mtproto_reinstall() {
    local bak_id=""
    backup_create "pre-reinstall-telemt-mtproto" bak_id || return 1

    local reconf_args=()
    if ui_confirm "Изменить выделенный TCP-порт TeleMT MTProto?" "N"; then
        reconf_args=(--reconfigure)
    fi
    if ui_confirm "Сгенерировать новый секрет ee (старые клиентские ссылки перестанут работать)?" "N"; then
        secrets_ensure_telemt_mtproto --rotate || return 1
    fi
    if ui_confirm "Принудительно переустановить бинарник TeleMT MTProto из GitHub Releases?" "Y"; then
        telemt_mtproto_install_binary 1 || return 1
    fi

    if telemt_mtproto_install_and_configure "${reconf_args[@]}"; then
        _telemt_mtproto_set_config_flag true
        portal_install_and_configure || true
        log_success "telemt-mtproto" "Переустановка TeleMT MTProto успешно завершена (снимок ${bak_id})."
        return 0
    fi
    log_error "telemt-mtproto" "Ошибка переустановки TeleMT MTProto (снимок ${bak_id})."
    return 1
}

_telemt_mtproto_set_config_flag() {
    local enabled="$1"
    [[ -f "$OMEGA_CONFIG_FILE" ]] || return 0
    local tmp="" admin_g="" now=""
    admin_g="$(state_get '.init.admin_user' 'root')"
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp="$(mktemp "${OMEGA_ETC_DIR}/.config.XXXXXX")" || return 1
    chmod 0640 "$tmp"
    jq --arg now "$now" --argjson en "$enabled" \
        '.updated_at = $now
         | .protocols = ((.protocols // {}) + {telemt_mtproto: $en})' \
        "$OMEGA_CONFIG_FILE" > "$tmp"
    jq empty "$tmp"
    if ! chown "root:${admin_g}" "$tmp" 2>/dev/null; then
        chown root:root "$tmp"
    fi
    chmod 0640 "$tmp"
    mv -f "$tmp" "$OMEGA_CONFIG_FILE"
}

# Резервное копирование / восстановление конфигурации TeleMT MTProto
telemt_mtproto_backup_restore_menu() {
    ui_header "Бэкап и восстановление TeleMT MTProto"
    printf '  1. Создать резервную копию (age + SHA-256)\n'
    printf '  2. Восстановить из существующей резервной копии\n'
    printf '  0. Назад\n\n'
    local ch=""
    printf '  Выберите действие [0-2]: '
    read -r ch || return 0
    case "$ch" in
        1)
            local bak_id=""
            if backup_create "manual-telemt-mtproto" bak_id; then
                log_success "telemt-mtproto" "Создана резервная копия: ${bak_id}"
            fi
            ;;
        2)
            local backups=() b="" idx sel=""
            mapfile -t backups < <(find "$OMEGA_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -r | head -n 15)
            if (( ${#backups[@]} == 0 )); then
                log_warning "telemt-mtproto" "Резервные копии не найдены в ${OMEGA_BACKUP_DIR}."
                return 0
            fi
            for idx in "${!backups[@]}"; do
                printf '  %2d. %s\n' "$((idx + 1))" "${backups[$idx]}"
            done
            printf '\n  Номер копии для восстановления (0 — отмена): '
            read -r sel || return 0
            if [[ ! "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > ${#backups[@]} )); then
                return 0
            fi
            b="${backups[$((sel - 1))]}"
            if ui_confirm "Восстановить конфигурации из '${b}' и перезапустить telemt-mtproto.service?" "N"; then
                if backup_restore "$b"; then
                    systemctl daemon-reload 2>/dev/null || true
                    _telemt_mtproto_reload_firewall || true
                    if [[ -f "$OMEGA_TELEMT_MTPROTO_UNIT" ]]; then
                        systemctl restart telemt-mtproto.service 2>/dev/null || true
                    fi
                    log_success "telemt-mtproto" "Восстановление из '${b}' выполнено."
                fi
            fi
            ;;
        0) return 0 ;;
        *) log_warning "telemt-mtproto" "Неверный выбор." ;;
    esac
}

# Полное изолированное удаление TeleMT MTProto (без влияния на TeleMT Web Proxy и остальные службы)
telemt_mtproto_uninstall() {
    ui_header "Удаление TeleMT MTProto"
    printf '  Будут выполнены следующие действия:\n'
    printf '    - Создание резервной копии (age)\n'
    printf '    - Остановка и удаление службы telemt-mtproto.service\n'
    printf '    - Удаление %s, %s, %s и %s\n' \
        "$OMEGA_TELEMT_MTPROTO_OPT_DIR" "$OMEGA_TELEMT_MTPROTO_ETC_DIR" \
        "$OMEGA_TELEMT_MTPROTO_VAR_DIR" "$OMEGA_TELEMT_MTPROTO_NFT_FILE"
    printf '    - Удаление системного пользователя %s и секции .telemt_mtproto из secrets.json\n' "$OMEGA_TELEMT_MTPROTO_USER"
    printf '    - Обновление веб-портала (вкладка TeleMT MTProto будет скрыта)\n'
    printf '  %bСуществующий TeleMT Web Proxy, Xray, Caddy, Hysteria2, NaiveProxy, AWG и Mieru НЕ затрагиваются.%b\n\n' "$UI_GREEN" "$UI_RESET"

    if ! ui_confirm "Полностью удалить TeleMT MTProto?" "N"; then
        log_info "telemt-mtproto" "Удаление TeleMT MTProto отменено."
        return 0
    fi

    local bak_id=""
    if ! backup_create "pre-uninstall-telemt-mtproto" bak_id; then
        log_warning "telemt-mtproto" "Не удалось создать снимок перед удалением — продолжение."
    fi

    systemctl disable --now telemt-mtproto.service >/dev/null 2>&1 || true
    rm -f "$OMEGA_TELEMT_MTPROTO_UNIT"
    systemctl daemon-reload 2>/dev/null || true

    rm -rf "$OMEGA_TELEMT_MTPROTO_OPT_DIR" "$OMEGA_TELEMT_MTPROTO_ETC_DIR" "$OMEGA_TELEMT_MTPROTO_VAR_DIR"

    if [[ -f "$OMEGA_TELEMT_MTPROTO_NFT_FILE" ]]; then
        rm -f "$OMEGA_TELEMT_MTPROTO_NFT_FILE"
        if ! _telemt_mtproto_reload_firewall; then
            log_warning "telemt-mtproto" "Не удалось перезагрузить nftables после удаления ${OMEGA_TELEMT_MTPROTO_NFT_FILE}."
        fi
    fi

    if id -u "$OMEGA_TELEMT_MTPROTO_USER" >/dev/null 2>&1; then
        userdel "$OMEGA_TELEMT_MTPROTO_USER" >/dev/null 2>&1 || true
        groupdel "$OMEGA_TELEMT_MTPROTO_USER" >/dev/null 2>&1 || true
    fi

    if [[ -f "$OMEGA_SECRETS_FILE" ]]; then
        secrets_update_jq 'del(.telemt_mtproto)' || true
    fi
    _telemt_mtproto_set_config_flag false
    state_update_jq '.proxy.components.telemt_mtproto = "disabled"'

    if systemctl is-active --quiet omega-portal.service 2>/dev/null; then
        if ! portal_install_and_configure; then
            log_warning "telemt-mtproto" "Не удалось автоматически обновить портал после удаления TeleMT MTProto."
        fi
    fi

    log_success "telemt-mtproto" "TeleMT MTProto полностью удалён (снимок до удаления: ${bak_id:-none}). Остальные сервисы не затронуты."
}

# Подменю управления TeleMT MTProto (Пункт 3 -> 9)
telemt_mtproto_menu_run() {
    while true; do
        ui_header "Управление TeleMT MTProto (Fake-TLS ee + Self-SNI-Steal)"
        printf '  1.  Установить / настроить TeleMT MTProto\n'
        printf '  2.  Статус, диагностика и проверка Self-SNI-Steal\n'
        printf '  3.  Запустить службу (telemt-mtproto.service)\n'
        printf '  4.  Остановить службу (telemt-mtproto.service)\n'
        printf '  5.  Перезапустить службу (telemt-mtproto.service)\n'
        printf '  6.  Просмотр журнала (journalctl)\n'
        printf '  7.  Обновить бинарник TeleMT MTProto\n'
        printf '  8.  Переустановить TeleMT MTProto\n'
        printf '  9.  Ротация секрета ee (с обновлением портала)\n'
        printf '  10. Резервная копия / восстановление конфигурации\n'
        printf '  11. Полностью удалить TeleMT MTProto\n'
        printf '  0.  Назад\n\n'

        local ch=""
        printf '  Выберите действие [0-11]: '
        read -r ch || return 0

        case "$ch" in
            1)
                if telemt_mtproto_install_and_configure; then
                    _telemt_mtproto_set_config_flag true
                    if systemctl is-active --quiet omega-portal.service 2>/dev/null; then
                        portal_install_and_configure || true
                    fi
                fi
                ui_pause
                ;;
            2) telemt_mtproto_status; ui_pause ;;
            3) telemt_mtproto_start; ui_pause ;;
            4) telemt_mtproto_stop; ui_pause ;;
            5) telemt_mtproto_restart; ui_pause ;;
            6) telemt_mtproto_logs 60; ui_pause ;;
            7) telemt_mtproto_update_binary; ui_pause ;;
            8) telemt_mtproto_reinstall; ui_pause ;;
            9) telemt_mtproto_rotate_secret; ui_pause ;;
            10) telemt_mtproto_backup_restore_menu; ui_pause ;;
            11) telemt_mtproto_uninstall; ui_pause ;;
            0) return 0 ;;
            *) log_warning "telemt-mtproto" "Неверный пункт меню: '${ch}'." ;;
        esac
    done
}
