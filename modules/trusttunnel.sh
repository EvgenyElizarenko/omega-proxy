#!/usr/bin/env bash
# Omega_Proxy — изолированный модуль TrustTunnel (официальный TrustTunnel/TrustTunnel, Rust)
# Транспорт: HTTP/3 (QUIC, UDP) + HTTP/2 (TLS 1.2+, TCP) на выделенном порту (по умолчанию 10443)
# TLS: Вариант A — выделенный нейтральный поддомен при ACME DNS-01 wildcard + fallback на сертификат hysteria при HTTP-01
# Egress: прямой IPv4-выход (direct), IPv6 и приватные сети отключены

_trusttunnel_ensure_user_and_dirs() {
    if ! id -u "$OMEGA_TRUSTTUNNEL_USER" >/dev/null 2>&1; then
        useradd --system --no-create-home --home-dir "$OMEGA_TRUSTTUNNEL_VAR_DIR" \
            --shell /usr/sbin/nologin "$OMEGA_TRUSTTUNNEL_USER"
        log_info "trusttunnel" "Создан системный пользователь '${OMEGA_TRUSTTUNNEL_USER}' (без shell)."
    fi

    mkdir -p "${OMEGA_TRUSTTUNNEL_OPT_DIR}/bin" \
        "$OMEGA_TRUSTTUNNEL_ETC_DIR" \
        "$OMEGA_TRUSTTUNNEL_VAR_DIR" \
        "$OMEGA_TRUSTTUNNEL_CERT_DIR"

    chown root:root "$OMEGA_TRUSTTUNNEL_OPT_DIR" "${OMEGA_TRUSTTUNNEL_OPT_DIR}/bin"
    chmod 0755 "$OMEGA_TRUSTTUNNEL_OPT_DIR" "${OMEGA_TRUSTTUNNEL_OPT_DIR}/bin"

    chown "root:${OMEGA_TRUSTTUNNEL_USER}" \
        "$OMEGA_TRUSTTUNNEL_ETC_DIR" \
        "$OMEGA_TRUSTTUNNEL_VAR_DIR" \
        "$OMEGA_TRUSTTUNNEL_CERT_DIR"
    chmod 0750 "$OMEGA_TRUSTTUNNEL_ETC_DIR" "$OMEGA_TRUSTTUNNEL_VAR_DIR" "$OMEGA_TRUSTTUNNEL_CERT_DIR"
}

_trusttunnel_port_in_spec() {
    local port="$1"
    local spec="$2"
    [[ -z "$spec" ]] && return 1
    if [[ "$spec" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        local lo="${BASH_REMATCH[1]}"
        local hi="${BASH_REMATCH[2]}"
        (( port >= lo && port <= hi )) && return 0
        return 1
    fi
    [[ "$spec" =~ ^[0-9]+$ && "$port" -eq "$spec" ]] && return 0
    return 1
}

_trusttunnel_is_port_busy_other() {
    local port="$1"
    local pid_lines=""
    pid_lines="$(ss -tulnpH 2>/dev/null | awk -v p=":${port}" '$5 ~ (p "$") {print $0}' || true)"
    [[ -z "$pid_lines" ]] && return 1
    if grep -vq 'trusttunnel_end' <<< "$pid_lines"; then
        return 0
    fi
    return 1
}

_trusttunnel_validate_port() {
    local port="$1"
    if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1024 || port > 65535 )); then
        log_warning "trusttunnel" "Порт должен быть целым числом в диапазоне 1024–65535." >&2
        return 1
    fi

    local ssh_port awg_port mt_port m_tcp m_udp
    ssh_port="$(state_get '.init.ssh_port' '22')"
    awg_port="$(secrets_get '.amneziawg.port' || true)"
    mt_port="$(secrets_get '.telemt_mtproto.port' || true)"
    m_tcp="$(secrets_get '.mieru.tcp_port_range' || true)"
    [[ -z "$m_tcp" ]] && m_tcp="$(secrets_get '.mieru.tcp_port' || true)"
    m_udp="$(secrets_get '.mieru.udp_port_range' || true)"
    [[ -z "$m_udp" ]] && m_udp="$(secrets_get '.mieru.udp_port' || true)"

    if [[ "$port" -eq 80 || "$port" -eq 443 || "$port" -eq 2019 || "$port" -eq 2398 \
        || "$port" -eq 8080 || "$port" -eq 8081 || "$port" -eq 10443 || "$port" -eq "$ssh_port" ]]; then
        log_warning "trusttunnel" "Порт ${port} зарезервирован базовыми службами (Caddy/Xray/SSH/TeleMT)." >&2
        return 1
    fi
    if [[ -n "$awg_port" && "$awg_port" =~ ^[0-9]+$ && "$port" -eq "$awg_port" ]]; then
        log_warning "trusttunnel" "Порт ${port} занят AmneziaWG." >&2
        return 1
    fi
    if [[ -n "$mt_port" && "$mt_port" =~ ^[0-9]+$ && "$port" -eq "$mt_port" ]]; then
        log_warning "trusttunnel" "Порт ${port} занят TeleMT MTProto." >&2
        return 1
    fi
    if _trusttunnel_port_in_spec "$port" "$m_tcp" || _trusttunnel_port_in_spec "$port" "$m_udp"; then
        log_warning "trusttunnel" "Порт ${port} пересекается с диапазоном портов Mieru." >&2
        return 1
    fi
    if _trusttunnel_is_port_busy_other "$port"; then
        log_warning "trusttunnel" "Порт ${port} уже прослушивается другим процессом в системе." >&2
        return 1
    fi
    return 0
}

_trusttunnel_choose_port() {
    local force_prompt="${1:-0}"
    local existing_port=""
    existing_port="$(secrets_get '.trusttunnel.port' || true)"

    if [[ "$force_prompt" -ne 1 && -n "$existing_port" ]] && _trusttunnel_validate_port "$existing_port"; then
        printf '%s' "$existing_port"
        return 0
    fi

    local def_port="${existing_port:-$OMEGA_TRUSTTUNNEL_DEFAULT_PORT}"
    if ! _trusttunnel_validate_port "$def_port" 2>/dev/null; then
        def_port=11443
        while ! _trusttunnel_validate_port "$def_port" 2>/dev/null; do
            def_port=$(( 16#$(openssl rand -hex 2) % 35001 + 20000 ))
        done
    fi

    printf '\n  TrustTunnel использует один внешний порт одновременно для %bTCP (HTTP/2)%b и %bUDP (HTTP/3 QUIC)%b.\n' \
        "$UI_CYAN" "$UI_RESET" "$UI_CYAN" "$UI_RESET" >&2
    printf '  Рекомендуемый свободный порт: %b%s%b\n' "$UI_CYAN" "$def_port" "$UI_RESET" >&2

    local raw_port=""
    while true; do
        printf '%bВведите порт для TrustTunnel [1024-65535, Enter = %s]: %b' "$UI_BOLD" "$def_port" "$UI_RESET" >&2
        IFS= read -r raw_port || return 1
        raw_port="${raw_port:-$def_port}"
        if _trusttunnel_validate_port "$raw_port"; then
            printf '%s' "$raw_port"
            return 0
        fi
    done
}

_trusttunnel_set_config_enabled() {
    local flag="$1"
    local tt_domain="${2:-}"
    [[ -f "$OMEGA_CONFIG_FILE" ]] || return 0

    local admin_group now tmp
    admin_group="$(state_get '.init.admin_user' 'root')"
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp="$(mktemp "${OMEGA_ETC_DIR}/.config.XXXXXX")" || return 1
    chmod 0640 "$tmp"

    if ! jq \
        --arg now "$now" \
        --argjson en "$flag" \
        --arg dom "$tt_domain" \
        '.updated_at = $now
        | .protocols = ((.protocols // {}) + {trusttunnel: $en})
        | (if $en and ($dom != "") then .domains.roles.trusttunnel = $dom
           elif ($en | not) then del(.domains.roles.trusttunnel)
           else . end)' \
        "$OMEGA_CONFIG_FILE" > "$tmp"; then
        rm -f "$tmp"
        log_error "trusttunnel" "Ошибка обновления ${OMEGA_CONFIG_FILE} (jq)."
        return 1
    fi

    if [[ ! -s "$tmp" ]] || ! jq -e 'type == "object" and .domains != null' "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        log_error "trusttunnel" "Валидация обновлённого ${OMEGA_CONFIG_FILE} не пройдена — исходный файл сохранён."
        return 1
    fi

    chown "root:${admin_group}" "$tmp" 2>/dev/null || chown root:root "$tmp"
    chmod 0640 "$tmp"
    mv -f "$tmp" "$OMEGA_CONFIG_FILE"
}

# Вариант A для TLS:
# - при ACME DNS-01 wildcard: выделенный нейтральный поддомен (.domains.roles.trusttunnel) + wildcard-сертификат lego
# - при ACME HTTP-01: автоматический fallback на домен hysteria и его сертификат (без правок Caddyfile)
_trusttunnel_resolve_domain_and_sync_certs() {
    local acme_mode base_domain hy2_d tt_d=""
    acme_mode="$(jq -r '.acme.mode // "dns01"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "dns01")"
    base_domain="$(jq -r '.domains.base // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"
    hy2_d="$(jq -r '.domains.roles.hysteria // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"
    tt_d="$(jq -r '.domains.roles.trusttunnel // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"

    local src_crt="" src_key="" effective_host=""

    if [[ "$acme_mode" == "dns01" && -n "$base_domain" ]]; then
        # Убеждаемся, что у TrustTunnel есть выделенный нейтральный поддомен под *.base_domain
        if [[ -z "$tt_d" ]]; then
            local used_subs=()
            while IFS= read -r s; do
                [[ -n "$s" ]] && used_subs+=("$s")
            done < <(jq -r '.domains.roles | to_entries[] | .value' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)

            local cand="" prefix="" suffix="" idx=0 clash=0 u=""
            while true; do
                idx=$(( 16#$(openssl rand -hex 2) % ${#_OMEGA_NEUTRAL_PREFIXES[@]} ))
                prefix="${_OMEGA_NEUTRAL_PREFIXES[$idx]}"
                suffix="$(secrets_gen_alnum 4 | tr '[:upper:]' '[:lower:]')"
                cand="${prefix}-${suffix}.${base_domain}"
                clash=0
                for u in "${used_subs[@]}"; do
                    [[ "$u" == "$cand" ]] && clash=1 && break
                done
                [[ "$clash" -eq 0 ]] && break
            done

            printf '\n  Режим TLS: %bDNS-01 Wildcard (*.%s)%b — для TrustTunnel назначается отдельный поддомен.\n' \
                "$UI_CYAN" "$base_domain" "$UI_RESET" >&2
            printf '  Сгенерированный нейтральный поддомен: %b%s%b\n' "$UI_GREEN" "$cand" "$UI_RESET" >&2
            if ui_confirm "Использовать поддомен ${cand} для TrustTunnel?" "Y"; then
                tt_d="$cand"
            else
                local lbl=""
                while true; do
                    printf '%bВведите поддомен (левую часть перед .%s): %b' "$UI_BOLD" "$base_domain" "$UI_RESET" >&2
                    IFS= read -r lbl || return 1
                    lbl="${lbl,,}"
                    lbl="${lbl// /}"
                    if _domains_validate_label "$lbl"; then
                        tt_d="${lbl}.${base_domain}"
                        break
                    fi
                    log_warning "trusttunnel" "Некорректный или запрещённый поддомен: '${lbl}'." >&2
                done
            fi

            if declare -F domains_verify_dns >/dev/null 2>&1 && [[ -n "${OMEGA_PRIMARY_IPV4:-}" ]]; then
                domains_verify_dns "$base_domain" "$OMEGA_PRIMARY_IPV4" 0 "$tt_d" \
                    || log_warning "trusttunnel" "DNS для ${tt_d} не подтверждён (проверьте wildcard A-запись *.${base_domain})."
            fi
        fi

        effective_host="$tt_d"
        if [[ -s "${OMEGA_ACME_DIR}/certificates/${base_domain}.crt" && -s "${OMEGA_ACME_DIR}/certificates/${base_domain}.key" ]]; then
            src_crt="${OMEGA_ACME_DIR}/certificates/${base_domain}.crt"
            src_key="${OMEGA_ACME_DIR}/certificates/${base_domain}.key"
        elif [[ -s "${OMEGA_CADDY_CERT_DIR}/fullchain.pem" && -s "${OMEGA_CADDY_CERT_DIR}/privkey.pem" ]]; then
            src_crt="${OMEGA_CADDY_CERT_DIR}/fullchain.pem"
            src_key="${OMEGA_CADDY_CERT_DIR}/privkey.pem"
        fi
    else
        # HTTP-01 fallback: используем домен и сертификат hysteria без изменения Caddyfile
        if [[ -z "$hy2_d" ]]; then
            log_error "trusttunnel" "Не найден домен hysteria в ${OMEGA_CONFIG_FILE} для режима HTTP-01."
            return 1
        fi
        effective_host="$hy2_d"
        log_info "trusttunnel" "Режим ACME '${acme_mode}': используется сертификат и SNI домена ${effective_host} (fallback HTTP-01)."

        if [[ -s "${OMEGA_XRAY_CERT_DIR}/fullchain.pem" && -s "${OMEGA_XRAY_CERT_DIR}/privkey.pem" ]]; then
            src_crt="${OMEGA_XRAY_CERT_DIR}/fullchain.pem"
            src_key="${OMEGA_XRAY_CERT_DIR}/privkey.pem"
        else
            local caddy_crt="" caddy_key=""
            caddy_crt="$(find /var/lib/caddy/.local/share/caddy/certificates -type f -name "${effective_host}.crt" 2>/dev/null | head -n 1 || true)"
            caddy_key="$(find /var/lib/caddy/.local/share/caddy/certificates -type f -name "${effective_host}.key" 2>/dev/null | head -n 1 || true)"
            if [[ -n "$caddy_crt" && -s "$caddy_crt" && -n "$caddy_key" && -s "$caddy_key" ]]; then
                src_crt="$caddy_crt"
                src_key="$caddy_key"
            fi
        fi
    fi

    if [[ -z "$src_crt" || -z "$src_key" || ! -s "$src_crt" || ! -s "$src_key" ]]; then
        log_error "trusttunnel" "Не найдены валидные TLS-сертификаты для TrustTunnel (${effective_host})."
        return 1
    fi

    _trusttunnel_ensure_user_and_dirs || return 1
    install -m 0640 -o root -g "$OMEGA_TRUSTTUNNEL_USER" "$src_crt" "${OMEGA_TRUSTTUNNEL_CERT_DIR}/fullchain.pem" || return 1
    install -m 0640 -o root -g "$OMEGA_TRUSTTUNNEL_USER" "$src_key" "${OMEGA_TRUSTTUNNEL_CERT_DIR}/privkey.pem" || return 1

    secrets_update_jq '.trusttunnel = ((.trusttunnel // {}) + {hostname: $h, cert_mode: $m})' \
        --arg h "$effective_host" --arg m "$acme_mode" || return 1

    if [[ "$acme_mode" == "dns01" ]]; then
        _trusttunnel_set_config_enabled true "$effective_host" || return 1
    else
        _trusttunnel_set_config_enabled true "" || return 1
    fi

    log_success "trusttunnel" "TLS-сертификат синхронизирован в ${OMEGA_TRUSTTUNNEL_CERT_DIR} (SNI: ${effective_host})."
}

trusttunnel_sync_certs() {
    _trusttunnel_resolve_domain_and_sync_certs
}

trusttunnel_install_binary() {
    local force_reinstall="${1:-0}"
    local cur_ver=""
    if [[ "$force_reinstall" -ne 1 && -x "$OMEGA_TRUSTTUNNEL_BIN" ]]; then
        cur_ver="$("$OMEGA_TRUSTTUNNEL_BIN" --version 2>/dev/null | head -n 1 || true)"
        if [[ -n "$cur_ver" ]]; then
            log_info "trusttunnel" "Бинарник TrustTunnel уже установлен (${cur_ver}) — пропуск загрузки."
            return 0
        fi
    fi

    local arch_raw arch_suffix
    arch_raw="$(uname -m)"
    case "$arch_raw" in
        x86_64|amd64) arch_suffix="linux-x86_64.tar.gz" ;;
        aarch64|arm64) arch_suffix="linux-aarch64.tar.gz" ;;
        *)
            log_error "trusttunnel" "Неподдерживаемая архитектура для TrustTunnel: ${arch_raw}."
            return 1
            ;;
    esac

    log_info "trusttunnel" "Запрос последнего стабильного релиза TrustTunnel/TrustTunnel на GitHub..."
    local api_json=""
    if ! api_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout 15 --max-time 45 \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/TrustTunnel/TrustTunnel/releases/latest")"; then
        log_error "trusttunnel" "Не удалось получить метаданные релиза TrustTunnel с GitHub API."
        return 1
    fi

    local tag="" asset_name="" asset_url="" asset_digest="" sha_asset_url=""
    tag="$(jq -r '.tag_name // empty' <<< "$api_json")"
    asset_name="$(jq -r --arg suf "$arch_suffix" '
        [.assets[] | select((.name | endswith($suf)) and ((.name | contains("dbgsym")) | not))][0].name // empty
    ' <<< "$api_json")"
    asset_url="$(jq -r --arg suf "$arch_suffix" '
        [.assets[] | select((.name | endswith($suf)) and ((.name | contains("dbgsym")) | not))][0].browser_download_url // empty
    ' <<< "$api_json")"
    asset_digest="$(jq -r --arg suf "$arch_suffix" '
        [.assets[] | select((.name | endswith($suf)) and ((.name | contains("dbgsym")) | not))][0].digest // empty
    ' <<< "$api_json")"
    sha_asset_url="$(jq -r --arg n "$asset_name" '
        [.assets[] | select(.name == ($n + ".sha256") or .name == "SHA256SUMS" or .name == "checksums.txt")][0].browser_download_url // empty
    ' <<< "$api_json")"

    if [[ -z "$tag" || -z "$asset_name" || -z "$asset_url" ]]; then
        log_error "trusttunnel" "В официальном релизе TrustTunnel не найден архив для ${arch_suffix}."
        return 1
    fi

    local expected_sha=""
    if [[ "$asset_digest" =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
        expected_sha="${BASH_REMATCH[1],,}"
    fi

    local tmp_dir=""
    tmp_dir="$(mktemp -d /tmp/omega-trusttunnel-dl.XXXXXX)" || return 1

    if [[ -z "$expected_sha" && -n "$sha_asset_url" ]]; then
        if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --connect-timeout 15 --max-time 45 \
            "$sha_asset_url" -o "${tmp_dir}/checksum.txt"; then
            expected_sha="$(grep -F "$asset_name" "${tmp_dir}/checksum.txt" | awk '{print tolower($1)}' | head -n 1 || true)"
            if [[ -z "$expected_sha" ]]; then
                expected_sha="$(awk 'NR==1 {print tolower($1)}' "${tmp_dir}/checksum.txt" || true)"
            fi
        fi
    fi

    if [[ ! "$expected_sha" =~ ^[0-9a-f]{64}$ ]]; then
        rm -rf "$tmp_dir"
        log_error "trusttunnel" "Официальный релиз ${tag} не содержит проверяемой контрольной суммы SHA-256 — установка прервана."
        return 1
    fi

    log_info "trusttunnel" "Загрузка ${asset_name} (${tag}) и проверка SHA-256..."
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout 15 --max-time 180 \
        "$asset_url" -o "${tmp_dir}/${asset_name}"; then
        rm -rf "$tmp_dir"
        log_error "trusttunnel" "Ошибка загрузки архива ${asset_name}."
        return 1
    fi

    local actual_sha=""
    actual_sha="$(sha256sum "${tmp_dir}/${asset_name}" | awk '{print tolower($1)}')"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        rm -rf "$tmp_dir"
        log_error "trusttunnel" "Несовпадение SHA-256 для ${asset_name} (ожидалось ${expected_sha}, получено ${actual_sha})."
        return 1
    fi
    log_success "trusttunnel" "Контрольная сумма SHA-256 для ${asset_name} подтверждена."

    mkdir -p "${tmp_dir}/extract"
    if ! tar -xzf "${tmp_dir}/${asset_name}" -C "${tmp_dir}/extract"; then
        rm -rf "$tmp_dir"
        log_error "trusttunnel" "Не удалось распаковать архив ${asset_name}."
        return 1
    fi

    local bin_found=""
    bin_found="$(find "${tmp_dir}/extract" -type f -name 'trusttunnel_endpoint' | head -n 1 || true)"
    if [[ -z "$bin_found" || ! -f "$bin_found" ]]; then
        rm -rf "$tmp_dir"
        log_error "trusttunnel" "В архиве ${asset_name} не найден бинарник trusttunnel_endpoint."
        return 1
    fi

    chmod 0755 "$bin_found"
    if ! "$bin_found" --version >/dev/null 2>&1; then
        rm -rf "$tmp_dir"
        log_error "trusttunnel" "Проверка исполняемого файла trusttunnel_endpoint --version завершилась ошибкой."
        return 1
    fi

    _trusttunnel_ensure_user_and_dirs
    install -m 0755 -o root -g root "$bin_found" "${OMEGA_TRUSTTUNNEL_BIN}.new"
    mv -f "${OMEGA_TRUSTTUNNEL_BIN}.new" "$OMEGA_TRUSTTUNNEL_BIN"

    local bin_sha=""
    bin_sha="$(sha256sum "$OMEGA_TRUSTTUNNEL_BIN" | awk '{print tolower($1)}')"
    state_update_jq '.components.trusttunnel.version = $v | .components.trusttunnel.bin_sha256 = $s' \
        --arg v "$tag" --arg s "$bin_sha"

    rm -rf "$tmp_dir"
    log_success "trusttunnel" "Бинарник trusttunnel_endpoint ${tag} установлен в ${OMEGA_TRUSTTUNNEL_BIN}."
}

_trusttunnel_render_configs() {
    local tt_port tt_user tt_pass tt_host tt_crak
    tt_port="$(secrets_get '.trusttunnel.port')"
    tt_user="$(secrets_get '.trusttunnel.user')"
    tt_pass="$(secrets_get '.trusttunnel.password')"
    tt_host="$(secrets_get '.trusttunnel.hostname')"
    tt_crak="$(secrets_get '.trusttunnel.client_random_auth_key' || true)"

    if [[ -z "$tt_port" || -z "$tt_user" || -z "$tt_pass" || -z "$tt_host" ]]; then
        log_error "trusttunnel" "Неполные параметры TrustTunnel в secrets.json (port/user/password/hostname)."
        return 1
    fi

    _trusttunnel_ensure_user_and_dirs

    local tmp_vpn tmp_hosts tmp_creds tmp_rules
    tmp_vpn="$(mktemp "${OMEGA_TRUSTTUNNEL_ETC_DIR}/.vpn.toml.XXXXXX")" || return 1
    tmp_hosts="$(mktemp "${OMEGA_TRUSTTUNNEL_ETC_DIR}/.hosts.toml.XXXXXX")" || { rm -f "$tmp_vpn"; return 1; }
    tmp_creds="$(mktemp "${OMEGA_TRUSTTUNNEL_ETC_DIR}/.credentials.toml.XXXXXX")" || { rm -f "$tmp_vpn" "$tmp_hosts"; return 1; }
    tmp_rules="$(mktemp "${OMEGA_TRUSTTUNNEL_ETC_DIR}/.rules.toml.XXXXXX")" || { rm -f "$tmp_vpn" "$tmp_hosts" "$tmp_creds"; return 1; }

    cat > "$tmp_vpn" <<EOF
# Omega_Proxy — конфигурация TrustTunnel (HTTP/3 QUIC + HTTP/2 TLS, IPv4-only direct egress)
listen_address = "0.0.0.0:${tt_port}"
credentials_file = "${OMEGA_TRUSTTUNNEL_CREDS}"
rules_file = "${OMEGA_TRUSTTUNNEL_RULES}"
ipv6_available = false
allow_private_network_connections = false
auth_failure_status_code = 404
non_connect_auth_failure_status_code = 404

[listen_protocols]
[listen_protocols.http2]
[listen_protocols.quic]
recv_udp_payload_size = 1350
send_udp_payload_size = 1350

[forward_protocol]
direct = {}
EOF

    cat > "$tmp_hosts" <<EOF
# Omega_Proxy — TLS-хосты TrustTunnel
[[main_hosts]]
hostname = "${tt_host}"
cert_chain_path = "${OMEGA_TRUSTTUNNEL_CERT_DIR}/fullchain.pem"
private_key_path = "${OMEGA_TRUSTTUNNEL_CERT_DIR}/privkey.pem"
EOF

    cat > "$tmp_creds" <<EOF
# Omega_Proxy — учётные данные клиентов TrustTunnel
[[client]]
username = "${tt_user}"
password = "${tt_pass}"
EOF

    if [[ -n "$tt_crak" ]]; then
        cat > "$tmp_rules" <<EOF
# Omega_Proxy — правила доступа TrustTunnel (TLS client_random_auth_key включён)
[[rule]]
client_random_auth_key = "${tt_crak}"
action = "allow"

[[rule]]
cidr = "0.0.0.0/0"
action = "deny"
EOF
    else
        cat > "$tmp_rules" <<'EOF'
# Omega_Proxy — правила доступа TrustTunnel (разрешены все клиенты из credentials.toml)
EOF
    fi

    chmod 0640 "$tmp_vpn" "$tmp_hosts" "$tmp_creds" "$tmp_rules"
    chown "root:${OMEGA_TRUSTTUNNEL_USER}" "$tmp_vpn" "$tmp_hosts" "$tmp_creds" "$tmp_rules"

    mv -f "$tmp_vpn" "$OMEGA_TRUSTTUNNEL_CONF"
    mv -f "$tmp_hosts" "$OMEGA_TRUSTTUNNEL_HOSTS"
    mv -f "$tmp_creds" "$OMEGA_TRUSTTUNNEL_CREDS"
    mv -f "$tmp_rules" "$OMEGA_TRUSTTUNNEL_RULES"

    # Валидация сгенерированных TOML через экспорт официального бинарника
    local test_ip="${OMEGA_PRIMARY_IPV4:-127.0.0.1}"
    local export_args=("$OMEGA_TRUSTTUNNEL_CONF" "$OMEGA_TRUSTTUNNEL_HOSTS" -c "$tt_user" -a "${test_ip}:${tt_port}" --name "Omega-TrustTunnel" --format deeplink)
    [[ -n "$tt_crak" ]] && export_args+=(--client-random-auth-key "$tt_crak")

    if ! "$OMEGA_TRUSTTUNNEL_BIN" "${export_args[@]}" >/dev/null 2>&1; then
        log_error "trusttunnel" "Валидация конфигурации TrustTunnel через trusttunnel_endpoint не пройдена."
        return 1
    fi

    log_success "trusttunnel" "Конфигурации TrustTunnel записаны и валидированы (${OMEGA_TRUSTTUNNEL_ETC_DIR}, порт ${tt_port}/TCP+UDP)."
}

_trusttunnel_reload_firewall() {
    if ! nft -c -f "$OMEGA_NFT_CONF" >/dev/null 2>&1; then
        return 1
    fi
    systemctl reload nftables.service 2>/dev/null || systemctl restart nftables.service || return 1
    if systemctl is-active --quiet fail2ban.service 2>/dev/null; then
        systemctl reload fail2ban.service 2>/dev/null || systemctl restart fail2ban.service || true
    fi
    return 0
}

_trusttunnel_apply_firewall() {
    local tt_port=""
    tt_port="$(secrets_get '.trusttunnel.port')"
    if [[ ! "$tt_port" =~ ^[0-9]+$ ]]; then
        log_error "trusttunnel" "Не задан порт TrustTunnel для открытия в nftables."
        return 1
    fi

    local nft_dir="" tmp_nft="" tmp_conf="" live_chain=""
    local rule_tcp="tcp dport ${tt_port} accept"
    local rule_udp="udp dport ${tt_port} accept"

    nft_dir="$(dirname "$OMEGA_TRUSTTUNNEL_NFT_FILE")"
    mkdir -p "$nft_dir"
    chmod 0750 "$nft_dir"
    chown root:root "$nft_dir"

    if [[ ! -f "${nft_dir}/00-keep.nft" ]]; then
        printf '# Omega_Proxy — модульные таблицы nftables (AmneziaWG, Mieru, TeleMT MTProto, TrustTunnel)\n' > "${nft_dir}/00-keep.nft"
        chmod 0640 "${nft_dir}/00-keep.nft"
        chown root:root "${nft_dir}/00-keep.nft"
    fi

    if [[ -f "$OMEGA_NFT_CONF" ]] && ! grep -Fq 'include "/etc/nftables.d/tables/*.nft"' "$OMEGA_NFT_CONF"; then
        tmp_conf="$(mktemp "${OMEGA_NFT_DIR}/.nftables.conf.XXXXXX")" || return 1
        cp -a "$OMEGA_NFT_CONF" "$tmp_conf"
        printf '\n# Модульные таблицы протоколов (AmneziaWG, Mieru, TeleMT MTProto, TrustTunnel)\ninclude "/etc/nftables.d/tables/*.nft"\n' >> "$tmp_conf"
        chmod 0640 "$tmp_conf"
        chown root:root "$tmp_conf"
        if ! nft -c -f "$tmp_conf" >/dev/null 2>&1; then
            rm -f "$tmp_conf"
            log_error "trusttunnel" "Ошибка проверки ${OMEGA_NFT_CONF} при добавлении include tables/*.nft."
            return 1
        fi
        mv -f "$tmp_conf" "$OMEGA_NFT_CONF"
    fi

    tmp_nft="$(mktemp "${nft_dir}/.60-trusttunnel.XXXXXX")" || return 1
    {
        printf '# Omega_Proxy — изолированные правила firewall для TrustTunnel\n'
        printf 'table inet omega_filter {\n'
        printf '    chain input {\n'
        printf '        %s\n' "$rule_tcp"
        printf '        %s\n' "$rule_udp"
        printf '    }\n'
        printf '}\n'
    } > "$tmp_nft"
    chmod 0640 "$tmp_nft"
    chown root:root "$tmp_nft"
    mv -f "$tmp_nft" "$OMEGA_TRUSTTUNNEL_NFT_FILE"

    if ! _trusttunnel_reload_firewall; then
        rm -f "$OMEGA_TRUSTTUNNEL_NFT_FILE"
        log_error "trusttunnel" "Ошибка проверки/применения ${OMEGA_NFT_CONF} после добавления ${OMEGA_TRUSTTUNNEL_NFT_FILE}."
        return 1
    fi

    live_chain="$(nft -n list chain inet omega_filter input 2>/dev/null || true)"
    local missing=0
    if ! grep -Fq "$rule_tcp" <<< "$live_chain"; then
        log_error "trusttunnel" "Правило '${rule_tcp}' не обнаружено в активной цепочке inet omega_filter input."
        missing=1
    fi
    if ! grep -Fq "$rule_udp" <<< "$live_chain"; then
        log_error "trusttunnel" "Правило '${rule_udp}' не обнаружено в активной цепочке inet omega_filter input."
        missing=1
    fi
    if [[ "$missing" -ne 0 ]]; then
        rm -f "$OMEGA_TRUSTTUNNEL_NFT_FILE"
        _trusttunnel_reload_firewall || true
        return 1
    fi

    log_success "trusttunnel" "Порт ${tt_port}/TCP+UDP открыт в ${OMEGA_TRUSTTUNNEL_NFT_FILE} и подтверждён в активном ruleset (Fail2ban синхронизирован)."
}

_trusttunnel_install_systemd_unit() {
    local tt_port=""
    tt_port="$(secrets_get '.trusttunnel.port' || echo "$OMEGA_TRUSTTUNNEL_DEFAULT_PORT")"
    local cap_lines="CapabilityBoundingSet="
    if [[ "$tt_port" =~ ^[0-9]+$ ]] && (( tt_port < 1024 )); then
        cap_lines=$'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE'
    fi

    cat > "$OMEGA_TRUSTTUNNEL_UNIT" <<EOF
[Unit]
Description=Omega_Proxy TrustTunnel Endpoint (HTTP/3 QUIC + HTTP/2 TLS)
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=simple
User=${OMEGA_TRUSTTUNNEL_USER}
Group=${OMEGA_TRUSTTUNNEL_USER}
ExecStart=${OMEGA_TRUSTTUNNEL_BIN} ${OMEGA_TRUSTTUNNEL_CONF} ${OMEGA_TRUSTTUNNEL_HOSTS}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3s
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
RestrictNamespaces=true
RestrictSUIDSGID=true
LockPersonality=true
ReadOnlyPaths=${OMEGA_TRUSTTUNNEL_ETC_DIR} ${OMEGA_TRUSTTUNNEL_CERT_DIR}
${cap_lines}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$OMEGA_TRUSTTUNNEL_UNIT"
    chown root:root "$OMEGA_TRUSTTUNNEL_UNIT"
    systemctl daemon-reload
}

trusttunnel_export_client_deeplink() {
    local pub_ip="${1:-${OMEGA_PRIMARY_IPV4:-}}"
    [[ -x "$OMEGA_TRUSTTUNNEL_BIN" && -f "$OMEGA_TRUSTTUNNEL_CONF" && -f "$OMEGA_TRUSTTUNNEL_HOSTS" ]] || return 1
    local tt_user tt_port tt_crak tt_tls_prof
    tt_user="$(secrets_get '.trusttunnel.user')"
    tt_port="$(secrets_get '.trusttunnel.port')"
    tt_crak="$(secrets_get '.trusttunnel.client_random_auth_key' || true)"
    tt_tls_prof="$(secrets_get '.trusttunnel.tls_profile' || true)"
    [[ -n "$tt_user" && -n "$tt_port" && -n "$pub_ip" ]] || return 1

    local args=(
        "$OMEGA_TRUSTTUNNEL_CONF" "$OMEGA_TRUSTTUNNEL_HOSTS"
        -c "$tt_user"
        -a "${pub_ip}:${tt_port}"
        --name "Omega-TrustTunnel"
        --dns-upstream "tls://1.1.1.1"
        --dns-upstream "tls://8.8.8.8"
        --format deeplink
    )
    [[ -n "$tt_crak" ]] && args+=(--client-random-auth-key "$tt_crak")
    [[ -n "$tt_tls_prof" ]] && args+=(--tls-profile "$tt_tls_prof")

    "$OMEGA_TRUSTTUNNEL_BIN" "${args[@]}" 2>/dev/null | grep -oE 'tt://\?[A-Za-z0-9_=-]+' | head -n 1
}

trusttunnel_export_client_toml() {
    local pub_ip="${1:-${OMEGA_PRIMARY_IPV4:-}}"
    [[ -x "$OMEGA_TRUSTTUNNEL_BIN" && -f "$OMEGA_TRUSTTUNNEL_CONF" && -f "$OMEGA_TRUSTTUNNEL_HOSTS" ]] || return 1
    local tt_user tt_port tt_crak tt_tls_prof
    tt_user="$(secrets_get '.trusttunnel.user')"
    tt_port="$(secrets_get '.trusttunnel.port')"
    tt_crak="$(secrets_get '.trusttunnel.client_random_auth_key' || true)"
    tt_tls_prof="$(secrets_get '.trusttunnel.tls_profile' || true)"
    [[ -n "$tt_user" && -n "$tt_port" && -n "$pub_ip" ]] || return 1

    local args=(
        "$OMEGA_TRUSTTUNNEL_CONF" "$OMEGA_TRUSTTUNNEL_HOSTS"
        -c "$tt_user"
        -a "${pub_ip}:${tt_port}"
        --name "Omega-TrustTunnel"
        --dns-upstream "tls://1.1.1.1"
        --dns-upstream "tls://8.8.8.8"
        --format toml
    )
    [[ -n "$tt_crak" ]] && args+=(--client-random-auth-key "$tt_crak")
    [[ -n "$tt_tls_prof" ]] && args+=(--tls-profile "$tt_tls_prof")

    "$OMEGA_TRUSTTUNNEL_BIN" "${args[@]}" 2>/dev/null
}

trusttunnel_install_and_configure() {
    local keep_port=0
    local force_bin=0
    local arg
    for arg in "$@"; do
        case "$arg" in
            --keep-port) keep_port=1 ;;
            --force-bin) force_bin=1 ;;
        esac
    done

    ui_header "Установка и настройка TrustTunnel (HTTP/3 QUIC + HTTP/2 TLS)"

    _trusttunnel_ensure_user_and_dirs
    secrets_ensure_trusttunnel || return 1

    local tt_port=""
    if [[ "$keep_port" -eq 1 ]]; then
        tt_port="$(_trusttunnel_choose_port 0)" || return 1
    else
        tt_port="$(_trusttunnel_choose_port 0)" || return 1
    fi
    secrets_update_jq '.trusttunnel.port = ($p | tonumber)' --arg p "$tt_port"

    if ! trusttunnel_install_binary "$force_bin"; then
        return 1
    fi

    tx_begin "install-trusttunnel" || return 1

    if ! _trusttunnel_resolve_domain_and_sync_certs; then
        tx_rollback "Не удалось настроить домен или синхронизировать TLS-сертификаты для TrustTunnel"
        return 1
    fi

    if ! _trusttunnel_render_configs; then
        tx_rollback "Не удалось сгенерировать и проверить конфигурацию TrustTunnel"
        return 1
    fi

    if ! _trusttunnel_apply_firewall; then
        tx_rollback "Не удалось применить изолированные правила nftables для TrustTunnel"
        return 1
    fi

    _trusttunnel_install_systemd_unit
    systemctl enable trusttunnel.service >/dev/null 2>&1 || true

    if ! systemctl restart trusttunnel.service; then
        tx_rollback "Не удалось запустить службу trusttunnel.service"
        return 1
    fi

    local tries=0 ready=0
    while (( tries < 15 )); do
        if systemctl is-active --quiet trusttunnel.service \
            && tx_verify_tcp_port "$tt_port" \
            && tx_verify_udp_port "$tt_port"; then
            ready=1
            break
        fi
        sleep 1
        tries=$((tries + 1))
    done

    if [[ "$ready" -ne 1 ]]; then
        tx_rollback "Health-check trusttunnel.service или портов ${tt_port}/TCP+UDP не пройден"
        return 1
    fi

    tx_commit
    local tt_host=""
    tt_host="$(secrets_get '.trusttunnel.hostname')"
    state_update_jq '.proxy.components.trusttunnel = "installed" | .components.trusttunnel.port = ($p | tonumber) | .components.trusttunnel.hostname = $h' \
        --arg p "$tt_port" --arg h "$tt_host"

    log_success "trusttunnel" "TrustTunnel установлен, запущен и проверен (SNI: ${tt_host}, порт: ${tt_port}/TCP+UDP)."
}

trusttunnel_start() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" ]]; then
        log_warning "trusttunnel" "TrustTunnel не установлен."
        return 1
    fi
    systemctl start trusttunnel.service
    log_success "trusttunnel" "Служба trusttunnel.service запущена."
}

trusttunnel_stop() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" ]]; then
        log_warning "trusttunnel" "TrustTunnel не установлен."
        return 1
    fi
    systemctl stop trusttunnel.service
    log_info "trusttunnel" "Служба trusttunnel.service остановлена."
}

trusttunnel_restart() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" ]]; then
        log_warning "trusttunnel" "TrustTunnel не установлен."
        return 1
    fi
    systemctl restart trusttunnel.service
    if systemctl is-active --quiet trusttunnel.service; then
        log_success "trusttunnel" "Служба trusttunnel.service перезапущена."
    else
        log_error "trusttunnel" "Служба trusttunnel.service не запустилась после перезапуска."
        return 1
    fi
}

trusttunnel_status() {
    ui_header "Состояние TrustTunnel"
    local installed="нет"
    [[ -x "$OMEGA_TRUSTTUNNEL_BIN" && -f "$OMEGA_TRUSTTUNNEL_UNIT" ]] && installed="да"
    printf '  Установлен:      %s\n' "$installed"
    if [[ "$installed" != "да" ]]; then
        return 0
    fi

    local ver st tt_port tt_host tt_crak cert_end=""
    ver="$("$OMEGA_TRUSTTUNNEL_BIN" --version 2>/dev/null | head -n 1 || echo "unknown")"
    st="$(systemctl is-active trusttunnel.service 2>/dev/null || echo "inactive")"
    tt_port="$(secrets_get '.trusttunnel.port' || echo "-")"
    tt_host="$(secrets_get '.trusttunnel.hostname' || echo "-")"
    tt_crak="$(secrets_get '.trusttunnel.client_random_auth_key' || true)"

    if [[ -f "${OMEGA_TRUSTTUNNEL_CERT_DIR}/fullchain.pem" ]]; then
        cert_end="$(openssl x509 -enddate -noout -in "${OMEGA_TRUSTTUNNEL_CERT_DIR}/fullchain.pem" 2>/dev/null | cut -d= -f2- || echo "н/д")"
    fi

    printf '  Версия:          %s\n' "$ver"
    printf '  Служба:          %s\n' "$st"
    printf '  SNI / Домен:     %s\n' "$tt_host"
    printf '  Порт:            %s (TCP HTTP/2 + UDP HTTP/3 QUIC)\n' "$tt_port"
    printf '  TLS Auth Key:    %s\n' "$( [[ -n "$tt_crak" ]] && echo "включён (client_random_auth_key)" || echo "выключен (макс. совместимость)" )"
    printf '  Сертификат до:   %s\n' "${cert_end:-н/д}"

    if [[ "$tt_port" =~ ^[0-9]+$ ]]; then
        printf '  TCP %s:        %s\n' "$tt_port" "$(tx_verify_tcp_port "$tt_port" && echo "LISTENING" || echo "CLOSED")"
        printf '  UDP %s:        %s\n' "$tt_port" "$(tx_verify_udp_port "$tt_port" && echo "LISTENING" || echo "CLOSED")"
    fi

    printf '\n  Правила nftables (60-trusttunnel.nft):\n'
    if [[ -f "$OMEGA_TRUSTTUNNEL_NFT_FILE" ]]; then
        nft -n list chain inet omega_filter input 2>/dev/null | grep -E "dport ${tt_port} " | sed 's/^/    /' || printf '    (правила не найдены в активной цепочке)\n'
    else
        printf '    (файл правил отсутствует)\n'
    fi
}

_trusttunnel_wait_ready() {
    local port="$1"
    local attempts="${2:-20}"
    local i
    for ((i = 0; i < attempts; i++)); do
        if systemctl is-active --quiet trusttunnel.service \
            && ss -tlnH 2>/dev/null | grep -Eq "(:|\])${port}[[:space:]]" \
            && ss -ulnH 2>/dev/null | grep -Eq "(:|\])${port}[[:space:]]"; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

trusttunnel_update() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" || ! -f "$OMEGA_TRUSTTUNNEL_CONF" ]]; then
        log_warning "trusttunnel" "TrustTunnel не установлен — сначала выполните установку."
        return 1
    fi

    local tt_port=""
    tt_port="$(secrets_get '.trusttunnel.port')"
    local bak_bin=""
    bak_bin="$(mktemp /tmp/omega-tt-bin-bak.XXXXXX)" || return 1
    [[ -x "$OMEGA_TRUSTTUNNEL_BIN" ]] && cp -a "$OMEGA_TRUSTTUNNEL_BIN" "$bak_bin"

    tx_begin "update-trusttunnel" || { rm -f "$bak_bin"; return 1; }

    if ! trusttunnel_install_binary 1; then
        [[ -s "$bak_bin" ]] && install -m 0755 -o root -g root "$bak_bin" "$OMEGA_TRUSTTUNNEL_BIN"
        rm -f "$bak_bin"
        tx_rollback "Не удалось загрузить или проверить обновление бинарника TrustTunnel"
        return 1
    fi

    if ! systemctl restart trusttunnel.service || ! _trusttunnel_wait_ready "$tt_port" 20; then
        [[ -s "$bak_bin" ]] && install -m 0755 -o root -g root "$bak_bin" "$OMEGA_TRUSTTUNNEL_BIN"
        rm -f "$bak_bin"
        systemctl restart trusttunnel.service 2>/dev/null || true
        tx_rollback "Служба TrustTunnel не прошла проверку после обновления — выполнен откат"
        return 1
    fi

    rm -f "$bak_bin"
    tx_commit
    if declare -F portal_install_and_configure >/dev/null 2>&1; then
        portal_install_and_configure || true
    fi
    log_success "trusttunnel" "TrustTunnel успешно обновлён с сохранением конфигураций и секретов."
}

trusttunnel_rotate_credentials() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" ]]; then
        log_warning "trusttunnel" "TrustTunnel не установлен."
        return 1
    fi
    tx_begin "rotate-trusttunnel" || return 1
    secrets_ensure_trusttunnel --rotate || { tx_rollback "Ошибка ротации секретов TrustTunnel"; return 1; }
    if ! _trusttunnel_render_configs; then
        tx_rollback "Не удалось перегенерировать конфиги TrustTunnel после ротации"
        return 1
    fi
    if ! systemctl reload trusttunnel.service 2>/dev/null && ! systemctl restart trusttunnel.service; then
        tx_rollback "Не удалось перезагрузить trusttunnel.service после ротации"
        return 1
    fi
    tx_commit
    if declare -F portal_install_and_configure >/dev/null 2>&1; then
        portal_install_and_configure || true
    fi
    log_success "trusttunnel" "Учётные данные TrustTunnel обновлены и синхронизированы с порталом и подпиской Karing."
}

_trusttunnel_change_port() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" ]]; then
        log_warning "trusttunnel" "TrustTunnel не установлен."
        return 1
    fi
    local new_port=""
    new_port="$(_trusttunnel_choose_port 1)" || return 1

    tx_begin "reconfigure-trusttunnel-port" || return 1
    secrets_update_jq '.trusttunnel.port = ($p | tonumber)' --arg p "$new_port"
    if ! _trusttunnel_render_configs || ! _trusttunnel_apply_firewall; then
        tx_rollback "Не удалось применить новый порт ${new_port} для TrustTunnel"
        return 1
    fi
    _trusttunnel_install_systemd_unit
    if ! systemctl restart trusttunnel.service || ! tx_verify_tcp_port "$new_port" || ! tx_verify_udp_port "$new_port"; then
        tx_rollback "Служба TrustTunnel не поднялась на порту ${new_port}/TCP+UDP"
        return 1
    fi
    tx_commit
    state_update_jq '.components.trusttunnel.port = ($p | tonumber)' --arg p "$new_port"
    if declare -F portal_install_and_configure >/dev/null 2>&1; then
        portal_install_and_configure || true
    fi
    log_success "trusttunnel" "Порт TrustTunnel изменён на ${new_port}/TCP+UDP и синхронизирован с порталом."
}

_trusttunnel_toggle_crak() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" ]]; then
        log_warning "trusttunnel" "TrustTunnel не установлен."
        return 1
    fi
    local cur=""
    cur="$(secrets_get '.trusttunnel.client_random_auth_key' || true)"
    tx_begin "toggle-trusttunnel-crak" || return 1
    if [[ -n "$cur" ]]; then
        secrets_update_jq '.trusttunnel.client_random_auth_key = ""'
        log_info "trusttunnel" "Отключение TLS client_random_auth_key (режим максимальной совместимости с Karing/Shadowrocket)..."
    else
        local key=""
        key="$(secrets_gen_hex 16 | tr '[:upper:]' '[:lower:]')"
        secrets_update_jq '.trusttunnel.client_random_auth_key = $k' --arg k "$key"
        log_info "trusttunnel" "Включение TLS client_random_auth_key (v1.3.1 HKDF-SHA256 + AES-128)..."
    fi

    if ! _trusttunnel_render_configs; then
        tx_rollback "Не удалось обновить rules.toml для TrustTunnel"
        return 1
    fi
    if ! systemctl reload trusttunnel.service 2>/dev/null && ! systemctl restart trusttunnel.service; then
        tx_rollback "Не удалось перезагрузить trusttunnel.service"
        return 1
    fi
    tx_commit
    if declare -F portal_install_and_configure >/dev/null 2>&1; then
        portal_install_and_configure || true
    fi
    log_success "trusttunnel" "Режим client_random_auth_key обновлён и синхронизирован с порталом."
}

trusttunnel_uninstall() {
    if [[ ! -f "$OMEGA_TRUSTTUNNEL_UNIT" && ! -d "$OMEGA_TRUSTTUNNEL_ETC_DIR" && ! -d "$OMEGA_TRUSTTUNNEL_OPT_DIR" ]]; then
        log_info "trusttunnel" "TrustTunnel не установлен на сервере."
        return 0
    fi

    if ! ui_confirm "Полностью удалить TrustTunnel (служба, бинарник, конфиги, правила nftables)? Остальные сервисы не пострадают." "N"; then
        return 0
    fi

    tx_begin "uninstall-trusttunnel" || return 1

    systemctl disable --now trusttunnel.service >/dev/null 2>&1 || true
    rm -f "$OMEGA_TRUSTTUNNEL_UNIT"
    systemctl daemon-reload

    rm -f "$OMEGA_TRUSTTUNNEL_NFT_FILE"
    if ! _trusttunnel_reload_firewall; then
        tx_rollback "Ошибка обновления nftables после удаления правил TrustTunnel"
        return 1
    fi

    rm -rf "$OMEGA_TRUSTTUNNEL_OPT_DIR" "$OMEGA_TRUSTTUNNEL_ETC_DIR" "$OMEGA_TRUSTTUNNEL_VAR_DIR"

    _trusttunnel_set_config_enabled false "" || {
        tx_rollback "Не удалось обновить ${OMEGA_CONFIG_FILE} при удалении TrustTunnel"
        return 1
    }
    state_update_jq '.proxy.components.trusttunnel = "disabled" | del(.components.trusttunnel)'

    tx_commit
    if declare -F portal_install_and_configure >/dev/null 2>&1; then
        portal_install_and_configure || true
    fi
    log_success "trusttunnel" "TrustTunnel полностью удалён; остальные компоненты Omega_Proxy не затронуты."
}

trusttunnel_menu_run() {
    local ch
    while true; do
        local st_label="не установлен"
        if [[ -f "$OMEGA_TRUSTTUNNEL_UNIT" ]]; then
            st_label="$(systemctl is-active trusttunnel.service 2>/dev/null || echo "inactive")"
        fi

        ui_header "Управление TrustTunnel (HTTP/3 QUIC + HTTP/2 TLS) [${st_label}]"
        printf '  1. Установка / первичная настройка TrustTunnel\n'
        printf '  2. Просмотр состояния (служба, порты, сертификат, nftables)\n'
        printf '  3. Запустить службу\n'
        printf '  4. Остановить службу\n'
        printf '  5. Перезапустить службу\n'
        printf '  6. Обновить бинарник до последнего релиза (с сохранением конфигов)\n'
        printf '  7. Ротация учётных данных TrustTunnel\n'
        printf '  8. Изменить порт TrustTunnel (TCP+UDP)\n'
        printf '  9. Включить / отключить TLS client_random_auth_key\n'
        printf '  10. Переустановить TrustTunnel\n'
        printf '  11. Полностью удалить TrustTunnel\n'
        printf '  0. Назад\n'
        ui_line
        printf '%bВыберите действие [0-11]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r ch || return 0

        case "$ch" in
            1)
                if [[ -f "$OMEGA_TRUSTTUNNEL_UNIT" ]] && systemctl is-active --quiet trusttunnel.service 2>/dev/null; then
                    log_warning "trusttunnel" "TrustTunnel уже установлен и активен. Для переустановки используйте пункт 10."
                else
                    if trusttunnel_install_and_configure && declare -F portal_install_and_configure >/dev/null 2>&1; then
                        portal_install_and_configure
                    fi
                fi
                ui_pause
                ;;
            2) trusttunnel_status; ui_pause ;;
            3) trusttunnel_start; ui_pause ;;
            4) trusttunnel_stop; ui_pause ;;
            5) trusttunnel_restart; ui_pause ;;
            6) trusttunnel_update; ui_pause ;;
            7) trusttunnel_rotate_credentials; ui_pause ;;
            8) _trusttunnel_change_port; ui_pause ;;
            9) _trusttunnel_toggle_crak; ui_pause ;;
            10)
                if ui_confirm "Переустановить TrustTunnel (перезагрузить бинарник и пересобрать конфиги)?" "Y"; then
                    if trusttunnel_install_and_configure --force-bin && declare -F portal_install_and_configure >/dev/null 2>&1; then
                        portal_install_and_configure
                    fi
                fi
                ui_pause
                ;;
            11) trusttunnel_uninstall; ui_pause ;;
            0) return 0 ;;
            *) log_warning "trusttunnel" "Некорректный выбор. Введите число от 0 до 11." ;;
        esac
    done
}
