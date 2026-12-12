#!/usr/bin/env bash
# Omega_Proxy — Этап 5.5: TeleMT (Rust MTProxy + Xray SOCKS5) и tproxy-server (Telegram WEB Proxy)

TELEMT_BUILD_DIR=""

_telemt_cleanup_build() {
    if [[ -n "${TELEMT_BUILD_DIR:-}" && -d "$TELEMT_BUILD_DIR" ]]; then
        rm -rf "$TELEMT_BUILD_DIR"
        TELEMT_BUILD_DIR=""
    fi
}

_telemt_ensure_users_and_dirs() {
    if ! id -u telemt >/dev/null 2>&1; then
        useradd --system --home-dir /var/lib/telemt --no-create-home \
            --shell /usr/sbin/nologin --user-group telemt
        log_info "telemt" "Создан системный пользователь 'telemt' (без shell)."
    fi

    if ! id -u tproxy >/dev/null 2>&1; then
        useradd --system --home-dir /var/lib/tproxy-server --no-create-home \
            --shell /usr/sbin/nologin --user-group tproxy
        log_info "telemt" "Создан системный пользователь 'tproxy' (без shell)."
    fi

    mkdir -p "$OMEGA_TELEMT_ETC_DIR" /var/lib/telemt \
             "$OMEGA_TPROXY_ETC_DIR" /var/lib/tproxy-server

    chown root:telemt "$OMEGA_TELEMT_ETC_DIR"
    chmod 0750 "$OMEGA_TELEMT_ETC_DIR"
    chown telemt:telemt /var/lib/telemt
    chmod 0750 /var/lib/telemt

    chown root:tproxy "$OMEGA_TPROXY_ETC_DIR"
    chmod 0750 "$OMEGA_TPROXY_ETC_DIR"
    chown tproxy:tproxy /var/lib/tproxy-server
    chmod 0750 /var/lib/tproxy-server
}

# Установка официального бинарника TeleMT с проверкой SHA-256
# shellcheck disable=SC2120
telemt_install_binary() {
    local force_reinstall="${1:-0}"

    if [[ "$force_reinstall" -ne 1 && -x "$OMEGA_TELEMT_BIN" ]]; then
        log_info "telemt" "Бинарник TeleMT уже установлен (${OMEGA_TELEMT_BIN}) — пропуск загрузки."
        return 0
    fi

    local asset_name
    case "$OMEGA_ARCH" in
        amd64) asset_name="telemt-x86_64-linux-musl.tar.gz" ;;
        arm64) asset_name="telemt-aarch64-linux-musl.tar.gz" ;;
        *)
            log_error "telemt" "Неподдерживаемая архитектура '${OMEGA_ARCH}' для TeleMT."
            return 1
            ;;
    esac

    mkdir -p "$OMEGA_STATE_DIR"
    local stage_dir release_json tag tar_url sha_url expected_sha actual_sha extracted_bin
    stage_dir="$(mktemp -d "${OMEGA_STATE_DIR}/telemt-dl.XXXXXX")"
    chmod 0700 "$stage_dir"

    log_info "telemt" "Получение данных о последнем официальном релизе telemt/telemt..."
    if ! release_json="$(curl -4fsSL --retry 3 --connect-timeout 15 \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/telemt/telemt/releases/latest")"; then
        rm -rf "$stage_dir"
        log_error "telemt" "Не удалось получить метаданные релиза telemt/telemt с GitHub."
        return 1
    fi

    tag="$(jq -r '.tag_name // empty' <<< "$release_json")"
    tar_url="$(jq -r --arg n "$asset_name" '.assets[] | select(.name == $n) | .browser_download_url' <<< "$release_json" | head -n1)"
    sha_url="$(jq -r --arg n "${asset_name}.sha256" '.assets[] | select(.name == $n) | .browser_download_url' <<< "$release_json" | head -n1)"

    if [[ -z "$tag" || -z "$tar_url" || -z "$sha_url" ]]; then
        rm -rf "$stage_dir"
        log_error "telemt" "В релизе telemt/telemt не найдены артефакты ${asset_name} и ${asset_name}.sha256."
        return 1
    fi

    log_info "telemt" "Загрузка TeleMT ${tag} (${asset_name}) и контрольной суммы SHA-256..."
    if ! curl -4fsSL --retry 3 "$tar_url" -o "${stage_dir}/${asset_name}" || \
       ! curl -4fsSL --retry 3 "$sha_url" -o "${stage_dir}/${asset_name}.sha256"; then
        rm -rf "$stage_dir"
        log_error "telemt" "Ошибка загрузки артефактов TeleMT ${tag}."
        return 1
    fi

    expected_sha="$(awk '{print tolower($1); exit}' "${stage_dir}/${asset_name}.sha256")"
    actual_sha="$(sha256sum "${stage_dir}/${asset_name}" | awk '{print tolower($1)}')"
    if [[ ! "$expected_sha" =~ ^[0-9a-f]{64}$ || "$expected_sha" != "$actual_sha" ]]; then
        rm -rf "$stage_dir"
        log_error "telemt" "ОШИБКА ПРОВЕРКИ SHA-256 архива ${asset_name}! Установка прервана."
        return 1
    fi
    log_success "telemt" "Контрольная сумма SHA-256 для TeleMT ${tag} подтверждена."

    tar -C "$stage_dir" -xzf "${stage_dir}/${asset_name}"
    extracted_bin="$(find "$stage_dir" -type f -name 'telemt' | head -n1 || true)"
    if [[ -z "$extracted_bin" || ! -f "$extracted_bin" ]]; then
        rm -rf "$stage_dir"
        log_error "telemt" "В архиве ${asset_name} не найден исполняемый файл telemt."
        return 1
    fi

    install -m 0755 -o root -g root "$extracted_bin" "$OMEGA_TELEMT_BIN"
    rm -rf "$stage_dir"

    local bin_sha
    bin_sha="$(sha256sum "$OMEGA_TELEMT_BIN" | awk '{print $1}')"
    state_update_jq '.components.telemt = {version: $v, sha256: $s}' --arg v "$tag" --arg s "$bin_sha"
    log_success "telemt" "TeleMT ${tag} установлен в ${OMEGA_TELEMT_BIN}."
}

# Сборка tproxy-server из официального репозитория telegramdesktop/tproxy-server (официальный Go + SHA-256 + фиксация коммита)
# shellcheck disable=SC2120
tproxy_build_binary() {
    local force_rebuild="${1:-0}"

    if [[ "$force_rebuild" -ne 1 && -x "$OMEGA_TPROXY_BIN" ]]; then
        log_info "telemt" "Бинарник tproxy-server уже установлен (${OMEGA_TPROXY_BIN}) — пропуск сборки."
        return 0
    fi

    if ! command -v git >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::ForceIPv4=true -y install --no-install-recommends git >/dev/null
    fi

    mkdir -p "$OMEGA_STATE_DIR"
    TELEMT_BUILD_DIR="$(mktemp -d "${OMEGA_STATE_DIR}/build.tproxy.XXXXXX")"
    chmod 0700 "$TELEMT_BUILD_DIR"
    chown root:root "$TELEMT_BUILD_DIR"

    log_info "telemt" "Получение данных о последней стабильной версии Go с https://go.dev/dl/?mode=json..."
    local go_json go_ver go_file go_sha go_url
    if ! go_json="$(curl -4fsSL --retry 3 --connect-timeout 15 "https://go.dev/dl/?mode=json")"; then
        _telemt_cleanup_build
        log_error "telemt" "Не удалось получить список официальных релизов Go с go.dev."
        return 1
    fi

    go_ver="$(jq -r '[.[] | select(.stable == true)][0].version // empty' <<< "$go_json")"
    go_file="$(jq -r --arg arch "$OMEGA_ARCH" \
        '[.[] | select(.stable == true)][0].files[] | select(.os == "linux" and .arch == $arch and .kind == "archive") | .filename' \
        <<< "$go_json" | head -n1)"
    go_sha="$(jq -r --arg arch "$OMEGA_ARCH" \
        '[.[] | select(.stable == true)][0].files[] | select(.os == "linux" and .arch == $arch and .kind == "archive") | .sha256' \
        <<< "$go_json" | head -n1)"

    if [[ -z "$go_ver" || -z "$go_file" || -z "$go_sha" ]]; then
        _telemt_cleanup_build
        log_error "telemt" "Не удалось определить официальный архив Go для linux/${OMEGA_ARCH}."
        return 1
    fi

    go_url="https://go.dev/dl/${go_file}"
    log_info "telemt" "Загрузка официального тулчейна ${go_ver} для сборки tproxy-server..."
    if ! curl -4fsSL --retry 3 "$go_url" -o "${TELEMT_BUILD_DIR}/${go_file}"; then
        _telemt_cleanup_build
        log_error "telemt" "Ошибка загрузки ${go_url}."
        return 1
    fi

    if ! ( cd "$TELEMT_BUILD_DIR" && printf '%s  %s\n' "$go_sha" "$go_file" | sha256sum -c --strict --quiet - ); then
        _telemt_cleanup_build
        log_error "telemt" "ОШИБКА ПРОВЕРКИ SHA-256 архива ${go_file}! Сборка прервана."
        return 1
    fi
    log_success "telemt" "Контрольная сумма SHA-256 для ${go_file} подтверждена."

    mkdir -p "${TELEMT_BUILD_DIR}/go" "${TELEMT_BUILD_DIR}/gopath" \
             "${TELEMT_BUILD_DIR}/gocache" "${TELEMT_BUILD_DIR}/gomodcache" \
             "${TELEMT_BUILD_DIR}/tmp"
    tar -C "${TELEMT_BUILD_DIR}/go" --strip-components=1 -xzf "${TELEMT_BUILD_DIR}/${go_file}"
    rm -f "${TELEMT_BUILD_DIR}/${go_file}"

    log_info "telemt" "Клонирование официального репозитория telegramdesktop/tproxy-server..."
    if ! git clone --depth 1 https://github.com/telegramdesktop/tproxy-server.git "${TELEMT_BUILD_DIR}/src" >/dev/null 2>&1; then
        _telemt_cleanup_build
        log_error "telemt" "Не удалось клонировать https://github.com/telegramdesktop/tproxy-server.git."
        return 1
    fi

    local commit_sha
    commit_sha="$(git -C "${TELEMT_BUILD_DIR}/src" rev-parse HEAD)"
    log_info "telemt" "Компиляция tproxy-server (коммит ${commit_sha:0:12})..."

    local gomax_arg="${OMEGA_BUILD_GOMAXPROCS:-1}"
    if ! (
        cd "${TELEMT_BUILD_DIR}/src" || exit 1
        env \
            PATH="${TELEMT_BUILD_DIR}/go/bin:${PATH}" \
            GOTOOLCHAIN="local" \
            CGO_ENABLED="0" \
            GOPATH="${TELEMT_BUILD_DIR}/gopath" \
            GOCACHE="${TELEMT_BUILD_DIR}/gocache" \
            GOMODCACHE="${TELEMT_BUILD_DIR}/gomodcache" \
            TMPDIR="${TELEMT_BUILD_DIR}/tmp" \
            GOMAXPROCS="$gomax_arg" \
            "${TELEMT_BUILD_DIR}/go/bin/go" build -trimpath -o "${TELEMT_BUILD_DIR}/tproxy-server" ./cmd/tproxy-server
    ); then
        _telemt_cleanup_build
        log_error "telemt" "Ошибка компиляции tproxy-server!"
        return 1
    fi

    install -m 0755 -o root -g root "${TELEMT_BUILD_DIR}/tproxy-server" "$OMEGA_TPROXY_BIN"
    local bin_sha
    bin_sha="$(sha256sum "$OMEGA_TPROXY_BIN" | awk '{print $1}')"
    _telemt_cleanup_build

    state_update_jq '.components.tproxy_server = {commit: $c, go_version: $gv, sha256: $s}' \
        --arg c "$commit_sha" --arg gv "$go_ver" --arg s "$bin_sha"
    log_success "telemt" "Собран и установлен tproxy-server (commit=${commit_sha:0:12}, Go ${go_ver})."
}

# Гарантированное создание постоянного 32-байтного ключа подписи токенов (0400 tproxy:tproxy)
_tproxy_ensure_token_key() {
    if [[ -f "$OMEGA_TPROXY_TOKEN_KEY" ]]; then
        local ksize
        ksize="$(stat -c '%s' "$OMEGA_TPROXY_TOKEN_KEY" 2>/dev/null || echo 0)"
        if [[ "$ksize" -eq 32 ]]; then
            chown tproxy:tproxy "$OMEGA_TPROXY_TOKEN_KEY"
            chmod 0400 "$OMEGA_TPROXY_TOKEN_KEY"
            return 0
        fi
    fi

    (
        umask 077
        openssl rand 32 > "${OMEGA_TPROXY_TOKEN_KEY}.new"
    )
    chown tproxy:tproxy "${OMEGA_TPROXY_TOKEN_KEY}.new"
    chmod 0400 "${OMEGA_TPROXY_TOKEN_KEY}.new"
    mv -f "${OMEGA_TPROXY_TOKEN_KEY}.new" "$OMEGA_TPROXY_TOKEN_KEY"
    log_info "telemt" "Создан постоянный 32-байтный ключ подписи токенов (${OMEGA_TPROXY_TOKEN_KEY}, 0400 tproxy:tproxy)."
}

# Генерация конфигов TeleMT и tproxy-server в staging
_telemt_render_configs() {
    local stage_dir="$1"
    local telemt_d
    telemt_d="$(jq -r '.domains.roles.telemt // empty' "$OMEGA_CONFIG_FILE")"
    if [[ -z "$telemt_d" ]]; then
        log_error "telemt" "В ${OMEGA_CONFIG_FILE} не найден поддомен для TeleMT."
        return 1
    fi

    secrets_ensure_telemt || return 1
    secrets_ensure_xray_socks || return 1

    local t_secret t_path s_user s_pass
    t_secret="$(secrets_get '.telemt.secret')"
    t_path="$(secrets_get '.telemt.base_path')"
    s_user="$(secrets_get '.xray_socks.user')"
    s_pass="$(secrets_get '.xray_socks.pass')"

    if [[ -z "$t_secret" || -z "$t_path" || -z "$s_user" || -z "$s_pass" ]]; then
        log_error "telemt" "Не удалось получить секреты TeleMT или локального SOCKS5 Xray из ${OMEGA_SECRETS_FILE}."
        return 1
    fi

    # Гарантируем наличие сайта-заглушки для public_dir
    if [[ ! -f "${OMEGA_WWW_DIR}/${telemt_d}/index.html" ]]; then
        _caddy_ensure_placeholder_site "$telemt_d"
    fi

    # 1. /etc/telemt/telemt.toml (строго loopback 127.0.0.1:2398, plain+dd, апстрим Xray SOCKS5 127.0.0.1:10443, IPv4-only)
    (
        umask 077
        cat > "${stage_dir}/telemt.toml" <<EOF
# Omega_Proxy — TeleMT (локальный MTProxy-бэкенд для tproxy-server через Xray SOCKS5)
[general]
use_middle_proxy = false

[general.modes]
classic = true
secure = true
tls = false

[network]
ipv4 = true
ipv6 = false
prefer = 4

[server]
port = ${OMEGA_TELEMT_PORT}
listen_addr_ipv4 = "127.0.0.1"
max_connections = 4096

[server.api]
enabled = false

[[server.listeners]]
ip = "127.0.0.1"

[censorship]
tls_domain = "${telemt_d}"
mask = false
tls_emulation = false

[access.users]
default = "${t_secret}"

[[upstreams]]
type = "socks5"
address = "127.0.0.1:10443"
username = "${s_user}"
password = "${s_pass}"
weight = 1
enabled = true
EOF
    )

    # 2. /etc/tproxy-server/profiles.json
    (
        umask 077
        jq -n \
            --arg secret "$t_secret" \
            --arg backend "127.0.0.1:${OMEGA_TELEMT_PORT}" \
            '{
                profiles: [
                    {
                        name: "default",
                        secret: $secret,
                        backend: $backend,
                        carrier_mode: "https"
                    }
                ]
            }' > "${stage_dir}/tproxy-profiles.json"
    )

    # 3. /etc/tproxy-server/config.json (Mode A + скрытый base_path + локальный public_dir)
    (
        umask 077
        jq -n \
            --arg host "$telemt_d" \
            --arg bp "$t_path" \
            --arg listen "$OMEGA_TPROXY_LISTEN" \
            --arg admin "$OMEGA_TPROXY_ADMIN" \
            --arg pdir "${OMEGA_WWW_DIR}/${telemt_d}" \
            --arg tkey "$OMEGA_TPROXY_TOKEN_KEY" \
            --arg pfile "$OMEGA_TPROXY_PROFILES" \
            '{
                public_hostname: $host,
                base_path: $bp,
                listen: $listen,
                admin_listen: $admin,
                public_dir: $pdir,
                token_key_file: $tkey,
                static_routes: "exact",
                profiles_file: $pfile,
                enable_pprof: false
            }' > "${stage_dir}/tproxy-config.json"
    )
}

_telemt_install_systemd_units() {
    cat > /etc/systemd/system/telemt.service <<EOF
[Unit]
Description=Omega_Proxy TeleMT MTProto Backend (Loopback + Xray SOCKS5)
After=network-online.target xray.service
Wants=network-online.target xray.service

[Service]
Type=simple
User=telemt
Group=telemt
WorkingDirectory=/var/lib/telemt
ExecStart=${OMEGA_TELEMT_BIN} ${OMEGA_TELEMT_CONF}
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
ReadWritePaths=/var/lib/telemt
ReadOnlyPaths=${OMEGA_TELEMT_ETC_DIR}

[Install]
WantedBy=multi-user.target
EOF

    cat > /etc/systemd/system/tproxy-server.service <<EOF
[Unit]
Description=Omega_Proxy Telegram WEB Proxy Relay (tproxy-server)
After=network-online.target telemt.service
Wants=network-online.target telemt.service

[Service]
Type=simple
User=tproxy
Group=tproxy
WorkingDirectory=/var/lib/tproxy-server
ExecStart=${OMEGA_TPROXY_BIN} -config ${OMEGA_TPROXY_CONF} -profiles-file ${OMEGA_TPROXY_PROFILES}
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
ReadWritePaths=/var/lib/tproxy-server
ReadOnlyPaths=${OMEGA_TPROXY_ETC_DIR} ${OMEGA_WWW_DIR}

[Install]
WantedBy=multi-user.target
EOF

    chmod 0644 /etc/systemd/system/telemt.service /etc/systemd/system/tproxy-server.service
    systemctl daemon-reload
}

# Переключение маршрута 30-telemt.caddy на обратный прокси tproxy-server (127.0.0.1:8080)
_telemt_activate_caddy_route() {
    local telemt_d
    telemt_d="$(jq -r '.domains.roles.telemt // empty' "$OMEGA_CONFIG_FILE")"
    cat > "${OMEGA_CADDY_CONF_DIR}/30-telemt.caddy" <<EOF
${telemt_d} {
    import omega_tls
    import omega_sec_headers
    reverse_proxy ${OMEGA_TPROXY_LISTEN} {
        header_up X-Real-IP {remote_host}
        header_down -Via
    }
}
EOF
    chown root:caddy "${OMEGA_CADDY_CONF_DIR}/30-telemt.caddy"
    chmod 0640 "${OMEGA_CADDY_CONF_DIR}/30-telemt.caddy"

    if ! "$OMEGA_CADDY_BIN" validate --config "${OMEGA_CADDY_ETC_DIR}/Caddyfile" --adapter caddyfile >/dev/null 2>&1; then
        log_error "telemt" "Проверка caddy validate провалена после переключения 30-telemt.caddy!"
        "$OMEGA_CADDY_BIN" validate --config "${OMEGA_CADDY_ETC_DIR}/Caddyfile" --adapter caddyfile 2>&1 | sed 's/^/  /' >&2 || true
        return 1
    fi

    systemctl reload caddy.service
}

# Опциональный запрос установки обычного TeleMT MTProto (вызывается строго при установке TeleMT Web Proxy)
_telemt_handle_optional_mtproto() {
    if ! declare -F telemt_mtproto_install_and_configure >/dev/null 2>&1; then
        return 0
    fi

    local already_installed=0
    if [[ -f "${OMEGA_TELEMT_MTPROTO_CONF:-/etc/telemt-mtproto/config.toml}" ]] \
        || [[ -f "${OMEGA_TELEMT_MTPROTO_UNIT:-/etc/systemd/system/telemt-mtproto.service}" ]]; then
        already_installed=1
    fi

    if [[ "$already_installed" -eq 1 ]]; then
        log_info "telemt" "Обычный TeleMT MTProto уже установлен — повторный запрос пропущен; синхронизация конфигурации."
        if telemt_mtproto_install_and_configure; then
            _telemt_mtproto_set_config_flag true
            # shellcheck disable=SC2034
            OMEGA_SEL_TELEMT_MTPROTO=1
            return 0
        fi
        log_warning "telemt" "Не удалось синхронизировать уже установленный TeleMT MTProto."
        return 1
    fi

    if ui_confirm "Дополнительно установить обычный TeleMT MTProto (Fake-TLS ee + Self-SNI-Steal на домене TeleMT Web Proxy)?" "N"; then
        if telemt_mtproto_install_and_configure; then
            _telemt_mtproto_set_config_flag true
            # shellcheck disable=SC2034
            OMEGA_SEL_TELEMT_MTPROTO=1
            return 0
        fi
        log_error "telemt" "Ошибка установки обычного TeleMT MTProto (TeleMT Web Proxy продолжает работу)."
        return 1
    fi

    _telemt_mtproto_set_config_flag false
    state_update_jq '.proxy.components.telemt_mtproto = "disabled"'
    # shellcheck disable=SC2034
    OMEGA_SEL_TELEMT_MTPROTO=0
    log_info "telemt" "Установлен только TeleMT Web Proxy (обычный TeleMT MTProto пропущен по выбору пользователя)."
    return 0
}

# Полная транзакционная установка и запуск TeleMT + tproxy-server
# shellcheck disable=SC2120
telemt_install_and_configure() {
    local offer_mtproto=0
    if [[ "${1:-}" == "--offer-mtproto" ]]; then
        offer_mtproto=1
    fi
    trap '_telemt_cleanup_build' RETURN

    _telemt_ensure_users_and_dirs
    telemt_install_binary 0 || return 1
    tproxy_build_binary 0 || return 1
    _tproxy_ensure_token_key || return 1

    tx_begin "install-telemt" "telemt" "tproxy-server" "caddy" || return 1
    local st_dir
    st_dir="$(tx_stage_dir)"

    if ! _telemt_render_configs "$st_dir"; then
        tx_rollback "Ошибка генерации конфигураций TeleMT и tproxy-server"
        return 1
    fi

    install -m 0640 -o root -g telemt "${st_dir}/telemt.toml" "$OMEGA_TELEMT_CONF"
    install -m 0400 -o tproxy -g tproxy "${st_dir}/tproxy-profiles.json" "$OMEGA_TPROXY_PROFILES"
    install -m 0640 -o root -g tproxy "${st_dir}/tproxy-config.json" "$OMEGA_TPROXY_CONF"

    # Встроенная валидация конфигурации tproxy-server строго от имени пользователя tproxy
    if ! runuser -u tproxy -- "$OMEGA_TPROXY_BIN" \
        -config "$OMEGA_TPROXY_CONF" \
        -profiles-file "$OMEGA_TPROXY_PROFILES" \
        -check >/dev/null 2>&1; then
        log_error "telemt" "Проверка 'tproxy-server -check' провалена! Вывод диагностики:"
        runuser -u tproxy -- "$OMEGA_TPROXY_BIN" \
            -config "$OMEGA_TPROXY_CONF" \
            -profiles-file "$OMEGA_TPROXY_PROFILES" \
            -check 2>&1 | sed 's/^/  /' >&2 || true
        tx_rollback "Конфигурация tproxy-server не прошла проверку -check"
        return 1
    fi
    log_success "telemt" "Валидация конфигурации tproxy-server (-check от имени 'tproxy') пройдена."

    _telemt_install_systemd_units
    systemctl enable telemt.service tproxy-server.service >/dev/null 2>&1

    if ! systemctl restart telemt.service; then
        journalctl -u telemt.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        tx_rollback "Сбой запуска telemt.service"
        return 1
    fi

    local wait_i ready_mt=0
    for (( wait_i = 1; wait_i <= 12; wait_i++ )); do
        if systemctl is-active --quiet telemt.service && tx_verify_tcp_port "$OMEGA_TELEMT_PORT"; then
            ready_mt=1
            break
        fi
        sleep 1
    done

    if [[ "$ready_mt" -ne 1 ]]; then
        journalctl -u telemt.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        systemctl stop telemt.service 2>/dev/null || true
        tx_rollback "Health-check telemt.service или порта 127.0.0.1:${OMEGA_TELEMT_PORT} не пройден"
        return 1
    fi

    if ! systemctl restart tproxy-server.service; then
        journalctl -u tproxy-server.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        systemctl stop tproxy-server.service 2>/dev/null || true
        tx_rollback "Сбой запуска tproxy-server.service"
        return 1
    fi

    local ready_tp=0
    for (( wait_i = 1; wait_i <= 12; wait_i++ )); do
        if systemctl is-active --quiet tproxy-server.service \
            && tx_verify_tcp_port 8080 \
            && tx_verify_tcp_port 8081 \
            && curl -4fsS --max-time 3 "http://${OMEGA_TPROXY_ADMIN}/readyz" >/dev/null 2>&1; then
            ready_tp=1
            break
        fi
        sleep 1
    done

    if [[ "$ready_tp" -ne 1 ]]; then
        journalctl -u tproxy-server.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        systemctl stop tproxy-server.service 2>/dev/null || true
        tx_rollback "Health-check tproxy-server.service, портов 8080/8081 или /readyz не пройден"
        return 1
    fi

    if ! _telemt_activate_caddy_route; then
        tx_rollback "Не удалось переключить 30-telemt.caddy на tproxy-server"
        return 1
    fi

    local telemt_d
    telemt_d="$(jq -r '.domains.roles.telemt' "$OMEGA_CONFIG_FILE")"
    if ! curl -4 -fsSI --http2 --max-time 8 "https://${telemt_d}/" >/dev/null 2>&1; then
        tx_rollback "Проверка HTTPS https://${telemt_d}/ через связку Caddy -> tproxy-server не пройдена"
        return 1
    fi

    tx_commit
    state_update_jq '.proxy.components.telemt = "installed" | .proxy.components.tproxy_server = "installed"'
    log_success "telemt" "TeleMT (127.0.0.1:${OMEGA_TELEMT_PORT} -> Xray SOCKS5) + tproxy-server (127.0.0.1:8080, /readyz=OK) и маршрут Caddy успешно развёрнуты."

    if [[ "$offer_mtproto" -eq 1 ]]; then
        _telemt_handle_optional_mtproto || return 1
    fi
}
