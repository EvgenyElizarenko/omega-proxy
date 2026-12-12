#!/usr/bin/env bash
# Omega_Proxy — Этап 5.2: Единый фронтенд Caddy + NaiveProxy (xcaddy + klzgrad/forwardproxy@naive)

CADDY_BUILD_DIR=""

_caddy_cleanup_build() {
    if [[ -n "${CADDY_BUILD_DIR:-}" && -d "$CADDY_BUILD_DIR" ]]; then
        rm -rf "$CADDY_BUILD_DIR"
        CADDY_BUILD_DIR=""
    fi
}

_caddy_ensure_user_and_dirs() {
    if ! id -u caddy >/dev/null 2>&1; then
        useradd --system --home-dir /var/lib/caddy --create-home \
            --shell /usr/sbin/nologin --user-group caddy
        log_info "caddy" "Создан системный пользователь 'caddy' (без shell)."
    fi

    mkdir -p "$OMEGA_CADDY_ETC_DIR" "$OMEGA_CADDY_CONF_DIR" "$OMEGA_CADDY_CERT_DIR" \
             /var/lib/caddy /var/log/caddy /var/www "$OMEGA_WWW_DIR"

    chown root:caddy "$OMEGA_CADDY_ETC_DIR" "$OMEGA_CADDY_CONF_DIR" "$OMEGA_CADDY_CERT_DIR"
    chmod 0750 "$OMEGA_CADDY_ETC_DIR" "$OMEGA_CADDY_CONF_DIR" "$OMEGA_CADDY_CERT_DIR"
    chown root:root /var/www "$OMEGA_WWW_DIR"
    chmod 0755 /var/www "$OMEGA_WWW_DIR"

    chown -R caddy:caddy /var/lib/caddy /var/log/caddy
    chmod 0750 /var/lib/caddy /var/log/caddy

    # Разворачиваем/обновляем изолированные сертификаты в /etc/caddy/certs для режима dns01
    if [[ -f "$OMEGA_CONFIG_FILE" && "$(jq -r '.acme.mode // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null)" == "dns01" ]]; then
        local base_dom
        base_dom="$(jq -r '.domains.base // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"
        if [[ -n "$base_dom" && ! -s "${OMEGA_CADDY_CERT_DIR}/fullchain.pem" ]]; then
            acme_deploy_wildcard_certs "$base_dom" || true
        fi
        if [[ -f "$OMEGA_ACME_RENEW_SCRIPT" ]] && grep -Fq '/etc/omega-proxy/certs/caddy' "$OMEGA_ACME_RENEW_SCRIPT"; then
            sed -i "s|/etc/omega-proxy/certs/caddy|${OMEGA_CADDY_CERT_DIR}|g" "$OMEGA_ACME_RENEW_SCRIPT"
        fi
    fi

    if [[ -f "${OMEGA_CADDY_CERT_DIR}/fullchain.pem" ]]; then
        chown root:caddy "${OMEGA_CADDY_CERT_DIR}/fullchain.pem" "${OMEGA_CADDY_CERT_DIR}/privkey.pem"
        chmod 0640 "${OMEGA_CADDY_CERT_DIR}/fullchain.pem" "${OMEGA_CADDY_CERT_DIR}/privkey.pem"
    fi
}

# Установка официального Go (с проверкой SHA-256 по go.dev/dl/?mode=json) и сборка Caddy + NaiveProxy
caddy_build_binary() {
    local force_rebuild="${1:-0}"

    if [[ "$force_rebuild" -ne 1 && -x "$OMEGA_CADDY_BIN" ]]; then
        if "$OMEGA_CADDY_BIN" list-modules 2>/dev/null | awk '$1 == "http.handlers.forward_proxy" {found=1} END {exit !found}'; then
            log_info "caddy" "Бинарник Caddy с модулем forward_proxy уже установлен (${OMEGA_CADDY_BIN}) — пропуск сборки."
            return 0
        fi
    fi

    if ! command -v git >/dev/null 2>&1; then
        log_info "caddy" "Установка git для сборки модулей xcaddy..."
        DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends git >/dev/null
    fi

    mkdir -p "$OMEGA_STATE_DIR"
    CADDY_BUILD_DIR="$(mktemp -d "${OMEGA_STATE_DIR}/build.caddy.XXXXXX")"
    chmod 0700 "$CADDY_BUILD_DIR"
    chown root:root "$CADDY_BUILD_DIR"

    log_info "caddy" "Получение данных о последней стабильной версии Go с https://go.dev/dl/?mode=json..."
    local go_json go_ver go_file go_sha go_url
    if ! go_json="$(curl -4fsSL --retry 3 --connect-timeout 15 "https://go.dev/dl/?mode=json")"; then
        _caddy_cleanup_build
        log_error "caddy" "Не удалось получить список официальных релизов Go с go.dev."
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
        _caddy_cleanup_build
        log_error "caddy" "Не удалось определить официальный архив Go для linux/${OMEGA_ARCH}."
        return 1
    fi

    go_url="https://go.dev/dl/${go_file}"
    log_info "caddy" "Загрузка официального тулчейна ${go_ver} (${go_file})..."
    if ! curl -4fsSL --retry 3 "$go_url" -o "${CADDY_BUILD_DIR}/${go_file}"; then
        _caddy_cleanup_build
        log_error "caddy" "Ошибка загрузки ${go_url}."
        return 1
    fi

    if ! ( cd "$CADDY_BUILD_DIR" && printf '%s  %s\n' "$go_sha" "$go_file" | sha256sum -c --strict --quiet - ); then
        _caddy_cleanup_build
        log_error "caddy" "ОШИБКА ПРОВЕРКИ SHA-256 архива ${go_file}! Сборка прервана."
        return 1
    fi
    log_success "caddy" "Контрольная сумма SHA-256 для ${go_file} подтверждена."

    mkdir -p "${CADDY_BUILD_DIR}/go" "${CADDY_BUILD_DIR}/gopath" \
             "${CADDY_BUILD_DIR}/gocache" "${CADDY_BUILD_DIR}/gomodcache" \
             "${CADDY_BUILD_DIR}/tmp"
    tar -C "${CADDY_BUILD_DIR}/go" --strip-components=1 -xzf "${CADDY_BUILD_DIR}/${go_file}"
    rm -f "${CADDY_BUILD_DIR}/${go_file}"

    local gomax_arg=""
    if [[ "${OMEGA_BUILD_GOMAXPROCS:-0}" -gt 0 ]]; then
        gomax_arg="${OMEGA_BUILD_GOMAXPROCS}"
    fi

    log_info "caddy" "Сборка xcaddy..."
    if ! env \
        PATH="${CADDY_BUILD_DIR}/go/bin:${PATH}" \
        GOTOOLCHAIN="local" \
        CGO_ENABLED="0" \
        GOPATH="${CADDY_BUILD_DIR}/gopath" \
        GOCACHE="${CADDY_BUILD_DIR}/gocache" \
        GOMODCACHE="${CADDY_BUILD_DIR}/gomodcache" \
        TMPDIR="${CADDY_BUILD_DIR}/tmp" \
        ${gomax_arg:+GOMAXPROCS="$gomax_arg"} \
        "${CADDY_BUILD_DIR}/go/bin/go" install github.com/caddyserver/xcaddy/cmd/xcaddy@latest; then
        _caddy_cleanup_build
        log_error "caddy" "Не удалось собрать xcaddy."
        return 1
    fi

    log_info "caddy" "Компиляция единого бинарника Caddy + klzgrad/forwardproxy@naive (займёт 1–3 минуты)..."
    if ! (
        cd "${CADDY_BUILD_DIR}" || exit 1
        env \
            PATH="${CADDY_BUILD_DIR}/go/bin:${CADDY_BUILD_DIR}/gopath/bin:${PATH}" \
            GOTOOLCHAIN="local" \
            CGO_ENABLED="0" \
            GOPATH="${CADDY_BUILD_DIR}/gopath" \
            GOCACHE="${CADDY_BUILD_DIR}/gocache" \
            GOMODCACHE="${CADDY_BUILD_DIR}/gomodcache" \
            TMPDIR="${CADDY_BUILD_DIR}/tmp" \
            ${gomax_arg:+GOMAXPROCS="$gomax_arg"} \
            "${CADDY_BUILD_DIR}/gopath/bin/xcaddy" build \
                --with github.com/caddyserver/forwardproxy@caddy2=github.com/klzgrad/forwardproxy@naive \
                --output "${CADDY_BUILD_DIR}/caddy"
    ); then
        _caddy_cleanup_build
        log_error "caddy" "Ошибка компиляции Caddy с модулем klzgrad/forwardproxy@naive."
        return 1
    fi

    if ! "${CADDY_BUILD_DIR}/caddy" list-modules 2>/dev/null | awk '$1 == "http.handlers.forward_proxy" {found=1} END {exit !found}'; then
        _caddy_cleanup_build
        log_error "caddy" "Собранный бинарник Caddy не содержит модуль http.handlers.forward_proxy!"
        return 1
    fi

    local caddy_ver caddy_sha
    caddy_ver="$("${CADDY_BUILD_DIR}/caddy" version | awk '{print $1}')"
    install -m 0755 -o root -g root "${CADDY_BUILD_DIR}/caddy" "$OMEGA_CADDY_BIN"
    caddy_sha="$(sha256sum "$OMEGA_CADDY_BIN" | awk '{print $1}')"

    _caddy_cleanup_build

    state_update_jq '.components.caddy = {version: $v, go_version: $gv, sha256: $s, forwardproxy: true}' \
        --arg v "$caddy_ver" --arg gv "$go_ver" --arg s "$caddy_sha"
    log_success "caddy" "Собран и установлен Caddy ${caddy_ver} (Go ${go_ver}, forward_proxy=OK)."
}

# Временная нейтральная заглушка (до запуска процедурного генератора на Этапе 6)
_caddy_ensure_placeholder_site() {
    local domain="$1"
    local site_dir="${OMEGA_WWW_DIR}/${domain}"

    mkdir -p "$site_dir"
    chmod 0755 "$site_dir"
    chown root:root "$site_dir"

    if [[ ! -f "${site_dir}/index.html" ]]; then
        cat > "${site_dir}/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<title>${domain}</title>
<style>body{font-family:system-ui,-apple-system,sans-serif;background:#0f172a;color:#e2e8f0;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0}.card{background:#1e293b;border:1px solid #334155;border-radius:10px;padding:2rem 2.5rem;max-width:420px;text-align:center}h1{font-size:1.15rem;margin:0 0 .5rem}p{font-size:.85rem;color:#94a3b8;margin:0}</style>
</head>
<body>
<div class="card"><h1>${domain}</h1><p>Service operational. Authorized access only.</p></div>
</body>
</html>
EOF
        chmod 0644 "${site_dir}/index.html"
        chown root:root "${site_dir}/index.html"
    fi
}

# Генерация модульной конфигурации Caddy в staging + валидация caddy validate
caddy_render_and_validate() {
    local stage_dir="$1"

    if [[ ! -f "$OMEGA_CONFIG_FILE" ]]; then
        log_error "caddy" "Не найден ${OMEGA_CONFIG_FILE}. Сначала настройте домены и ACME."
        return 1
    fi

    local base_domain xhttp_d naive_d telemt_d hy2_d portal_d acme_mode acme_email
    base_domain="$(jq -r '.domains.base // empty' "$OMEGA_CONFIG_FILE")"
    xhttp_d="$(jq -r '.domains.roles.xhttp // empty' "$OMEGA_CONFIG_FILE")"
    naive_d="$(jq -r '.domains.roles.naive // empty' "$OMEGA_CONFIG_FILE")"
    telemt_d="$(jq -r '.domains.roles.telemt // empty' "$OMEGA_CONFIG_FILE")"
    hy2_d="$(jq -r '.domains.roles.hysteria // empty' "$OMEGA_CONFIG_FILE")"
    portal_d="$(jq -r '.domains.roles.portal // empty' "$OMEGA_CONFIG_FILE")"
    acme_mode="$(jq -r '.acme.mode // "dns01"' "$OMEGA_CONFIG_FILE")"
    acme_email="$(jq -r '.acme.email // empty' "$OMEGA_CONFIG_FILE")"

    local naive_enabled=0 telemt_enabled=0
    protocols_is_enabled naive && naive_enabled=1
    protocols_is_enabled telemt && telemt_enabled=1

    if [[ -z "$base_domain" || -z "$xhttp_d" || -z "$hy2_d" || -z "$portal_d" ]]         || [[ "$naive_enabled" -eq 1 && -z "$naive_d" ]]         || [[ "$telemt_enabled" -eq 1 && -z "$telemt_d" ]]; then
        log_error "caddy" "Неполная конфигурация доменов в ${OMEGA_CONFIG_FILE}."
        return 1
    fi

    if [[ "$acme_mode" == "dns01" && ( ! -r "${OMEGA_CADDY_CERT_DIR}/fullchain.pem" || ! -r "${OMEGA_CADDY_CERT_DIR}/privkey.pem" ) ]]; then
        log_error "caddy" "Режим dns01 выбран, но сертификаты в ${OMEGA_CADDY_CERT_DIR} отсутствуют."
        return 1
    fi

    # Гарантируем секреты активных ролей в централизованном хранилище (без перезаписи существующих!)
    secrets_ensure_xhttp_path
    secrets_ensure_grpc_service
    local naive_user="" naive_pass="" xhttp_path="" grpc_svc=""
    xhttp_path="$(secrets_get '.xhttp.path')"
    grpc_svc="$(secrets_get '.grpc.service_name')"
    if [[ "$naive_enabled" -eq 1 ]]; then
        secrets_ensure_naive
        naive_user="$(secrets_get '.naive.user')"
        naive_pass="$(secrets_get '.naive.pass')"
    fi

    if [[ -z "$xhttp_path" ]] || [[ -z "$grpc_svc" ]] || [[ "$naive_enabled" -eq 1 && ( -z "$naive_user" || -z "$naive_pass" ) ]]; then
        log_error "caddy" "Не удалось получить секреты XHTTP/NaiveProxy из хранилища."
        return 1
    fi

    # Создаём нейтральные заглушки только для активных доменов
    local active_domains=("$base_domain" "$xhttp_d" "$hy2_d" "$portal_d")
    [[ "$naive_enabled" -eq 1 ]] && active_domains+=("$naive_d")
    [[ "$telemt_enabled" -eq 1 ]] && active_domains+=("$telemt_d")
    local d
    for d in "${active_domains[@]}"; do
        _caddy_ensure_placeholder_site "$d"
    done

    local st_etc="${stage_dir}/caddy"
    local st_confd="${st_etc}/conf.d"
    mkdir -p "$st_confd"
    chmod 0750 "$st_etc" "$st_confd"

    # Глобальный Caddyfile (protocols h1 h2 освобождает 443/UDP для Xray Hysteria 2!)
    cat > "${st_etc}/Caddyfile" <<EOF
{
    order forward_proxy before file_server
    admin 127.0.0.1:2019
    default_bind 0.0.0.0
$( [[ "$acme_mode" == "http01" && -n "$acme_email" ]] && printf '    email %s\n' "$acme_email" )
    servers {
        protocols h1 h2
    }
    log {
        output file /var/log/caddy/caddy.log {
            roll_size 10mb
            roll_keep 5
        }
        level WARN
    }
}

(omega_tls) {
$(if [[ "$acme_mode" == "dns01" ]]; then
    printf '    tls %s/fullchain.pem %s/privkey.pem {\n' "$OMEGA_CADDY_CERT_DIR" "$OMEGA_CADDY_CERT_DIR"
    printf '        protocols tls1.2 tls1.3\n'
    printf '    }\n'
else
    printf '    tls {\n'
    printf '        protocols tls1.2 tls1.3\n'
    printf '    }\n'
fi)
}

(omega_sec_headers) {
    header {
        Strict-Transport-Security "max-age=31536000; includeSubDomains"
        X-Content-Type-Options "nosniff"
        X-Frame-Options "DENY"
        Referrer-Policy "no-referrer"
        -Server
        -Via
    }
}

import ${OMEGA_CADDY_CONF_DIR}/*.caddy
EOF

    # 00-base.caddy — корневой домен (заглушка)
    cat > "${st_confd}/00-base.caddy" <<EOF
${base_domain} {
    import omega_tls
    import omega_sec_headers
    root * ${OMEGA_WWW_DIR}/${base_domain}
    file_server
}
EOF

    # 10-xhttp.caddy — Xray VLESS XHTTP + gRPC (UDS xhttp.sock / grpc.sock + заглушка на всё остальное)
    cat > "${st_confd}/10-xhttp.caddy" <<EOF
${xhttp_d} {
    import omega_tls
    import omega_sec_headers

    @xhttp path /${xhttp_path} /${xhttp_path}/*
    handle @xhttp {
        reverse_proxy unix/${OMEGA_XRAY_SOCK} {
            flush_interval -1
            header_up X-Real-IP {remote_host}
            header_down -Via
            transport http {
                versions h2c 2
            }
        }
    }

    @grpc {
        path /${grpc_svc}/*
        header Content-Type application/grpc*
    }
    handle @grpc {
        reverse_proxy unix/${OMEGA_XRAY_GRPC_SOCK} {
            flush_interval -1
            header_up X-Real-IP {remote_host}
            header_down -Via
            transport http {
                versions h2c 2
            }
        }
    }

    handle {
        root * ${OMEGA_WWW_DIR}/${xhttp_d}
        file_server
    }
}
EOF

    # 20-naive.caddy — NaiveProxy (генерируется только если протокол включён)
    if [[ "$naive_enabled" -eq 1 ]]; then
        (
            umask 077
            cat > "${st_confd}/20-naive.caddy" <<EOF
${naive_d} {
    import omega_tls
    import omega_sec_headers
    root * ${OMEGA_WWW_DIR}/${naive_d}
    file_server
}

https:// {
$(if [[ "$acme_mode" == "dns01" ]]; then printf '    import omega_tls\n'; fi)
    import omega_sec_headers
    @naive_sni expression {http.request.tls.server_name} == '${naive_d}'
    handle @naive_sni {
        route {
            forward_proxy {
                basic_auth ${naive_user} ${naive_pass}
                hide_ip
                hide_via
                probe_resistance
            }
            root * ${OMEGA_WWW_DIR}/${naive_d}
            file_server
        }
    }
    handle {
        abort
    }
}
EOF
        )
    fi

    # 30-telemt.caddy — TeleMT Web Proxy (генерируется только если протокол включён)
    if [[ "$telemt_enabled" -eq 1 ]]; then
        if systemctl is-active --quiet tproxy-server.service 2>/dev/null; then
            cat > "${st_confd}/30-telemt.caddy" <<EOF
${telemt_d} {
    import omega_tls
    import omega_sec_headers
    reverse_proxy 127.0.0.1:8080 {
        header_up X-Real-IP {remote_host}
        header_down -Via
    }
}
EOF
        else
            cat > "${st_confd}/30-telemt.caddy" <<EOF
${telemt_d} {
    import omega_tls
    import omega_sec_headers
    root * ${OMEGA_WWW_DIR}/${telemt_d}
    file_server
}
EOF
        fi
    fi

    # 40-hysteria.caddy — TCP 443 заглушка для поддомена Hysteria 2 (UDP 443 обслуживает Xray)
    cat > "${st_confd}/40-hysteria.caddy" <<EOF
${hy2_d} {
    import omega_tls
    import omega_sec_headers
    root * ${OMEGA_WWW_DIR}/${hy2_d}
    file_server
}
EOF

    # 50-portal.caddy — Страница конфигураций (до Этапа 7 отдаёт заглушку)
    if [[ -S /run/omega-portal/portal.sock ]]; then
        cat > "${st_confd}/50-portal.caddy" <<EOF
${portal_d} {
    import omega_tls
    import omega_sec_headers
    header {
        Cache-Control "no-store, no-cache, must-revalidate, max-age=0"
        Pragma "no-cache"
        X-Robots-Tag "noindex, nofollow, noarchive"
    }
    reverse_proxy unix//run/omega-portal/portal.sock {
        header_up X-Real-IP {remote_host}
    }
}
EOF
    else
        cat > "${st_confd}/50-portal.caddy" <<EOF
${portal_d} {
    import omega_tls
    import omega_sec_headers
    root * ${OMEGA_WWW_DIR}/${portal_d}
    file_server
}
EOF
    fi

    # 99-fallback.caddy — сброс обращений к случайным несуществующим поддоменам (для wildcard DNS)
    if [[ "$acme_mode" == "dns01" ]]; then
        cat > "${st_confd}/99-fallback.caddy" <<EOF
*.${base_domain} {
    import omega_tls
    abort
}
EOF
    fi

    # Валидация staging-конфигурации через временный адаптер (подменяем import на staging)
    local test_caddyfile="${stage_dir}/Caddyfile.validate"
    sed "s|import ${OMEGA_CADDY_CONF_DIR}/\*\.caddy|import ${st_confd}/*.caddy|" "${st_etc}/Caddyfile" > "$test_caddyfile"
    chmod 0600 "$test_caddyfile"

    if ! "$OMEGA_CADDY_BIN" validate --config "$test_caddyfile" --adapter caddyfile >/dev/null 2>&1; then
        log_error "caddy" "Проверка 'caddy validate' провалена! Вывод диагностики:"
        "$OMEGA_CADDY_BIN" validate --config "$test_caddyfile" --adapter caddyfile 2>&1 | sed 's/^/  /' >&2 || true
        rm -f "$test_caddyfile"
        return 1
    fi
    rm -f "$test_caddyfile"
    log_success "caddy" "Синтаксическая проверка Caddyfile (caddy validate) пройдена."
}

_caddy_install_systemd_unit() {
    cat > /etc/systemd/system/caddy.service <<EOF
[Unit]
Description=Omega_Proxy Caddy Frontend & NaiveProxy
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=notify
User=caddy
Group=caddy
Environment=HOME=/var/lib/caddy
Environment=XDG_DATA_HOME=/var/lib/caddy/.local/share
Environment=XDG_CONFIG_HOME=/var/lib/caddy/.config
ExecStart=${OMEGA_CADDY_BIN} run --environ --config ${OMEGA_CADDY_ETC_DIR}/Caddyfile
ExecReload=${OMEGA_CADDY_BIN} reload --config ${OMEGA_CADDY_ETC_DIR}/Caddyfile --address 127.0.0.1:2019 --force
TimeoutStopSec=5s
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
LimitCORE=0
UMask=0027

AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
ReadWritePaths=/var/lib/caddy /var/log/caddy
ReadOnlyPaths=${OMEGA_CADDY_ETC_DIR} ${OMEGA_WWW_DIR} ${OMEGA_CADDY_CERT_DIR}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 /etc/systemd/system/caddy.service
    systemctl daemon-reload
}

_caddy_open_firewall_ports() {
    mkdir -p "$OMEGA_NFT_DIR"
    local keep_udp443=0
    if [[ -f "${OMEGA_NFT_DIR}/20-proxy.nft" ]] && grep -Eq '^[[:space:]]*udp dport 443 accept' "${OMEGA_NFT_DIR}/20-proxy.nft"; then
        keep_udp443=1
    fi
    {
        printf '# Omega_Proxy — порты фронтенда Caddy (TCP 80/443; UDP 443 зарезервирован под Xray Hysteria 2)\n'
        printf 'tcp dport { 80, 443 } accept\n'
        if [[ "$keep_udp443" -eq 1 ]]; then
            printf 'udp dport 443 accept\n'
        fi
    } > "${OMEGA_NFT_DIR}/20-proxy.nft"
    chmod 0640 "${OMEGA_NFT_DIR}/20-proxy.nft"

    if ! nft -c -f "$OMEGA_NFT_CONF"; then
        log_error "caddy" "Ошибка проверки синтаксиса nftables после добавления портов 80/443!"
        return 1
    fi

    systemctl reload nftables.service
    # После flush ruleset пересоздаём таблицу Fail2ban
    if systemctl is-active --quiet fail2ban.service; then
        systemctl restart fail2ban.service
    fi
    log_success "caddy" "Порты 80/tcp и 443/tcp открыты в nftables (Fail2ban синхронизирован)."
}

# Полная транзакционная установка и запуск Caddy + NaiveProxy
caddy_install_and_configure() {
    trap '_caddy_cleanup_build' RETURN

    _caddy_ensure_user_and_dirs
    caddy_build_binary 0 || return 1

    tx_begin "install-caddy" "caddy" || return 1
    local st_dir
    st_dir="$(tx_stage_dir)"

    if ! caddy_render_and_validate "$st_dir"; then
        tx_rollback "Ошибка генерации или валидации Caddyfile"
        return 1
    fi

    # Атомарное применение конфигов с жёсткими правами (20-naive.caddy = 0640 root:caddy)
    rm -f "${OMEGA_CADDY_CONF_DIR}/"*.caddy
    cp -f "${st_dir}/caddy/Caddyfile" "${OMEGA_CADDY_ETC_DIR}/Caddyfile"
    cp -f "${st_dir}/caddy/conf.d/"*.caddy "${OMEGA_CADDY_CONF_DIR}/"

    chown -R root:caddy "$OMEGA_CADDY_ETC_DIR"
    chmod 0750 "$OMEGA_CADDY_ETC_DIR" "$OMEGA_CADDY_CONF_DIR"
    chmod 0640 "${OMEGA_CADDY_ETC_DIR}/Caddyfile" "${OMEGA_CADDY_CONF_DIR}/"*.caddy

    # Защита логов Caddy через logrotate
    cat > /etc/logrotate.d/omega-caddy <<'EOF'
/var/log/caddy/*.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
EOF
    chmod 0644 /etc/logrotate.d/omega-caddy

    if ! _caddy_open_firewall_ports; then
        tx_rollback "Не удалось применить правила nftables для портов 80/443"
        return 1
    fi

    _caddy_install_systemd_unit
    systemctl enable caddy.service >/dev/null 2>&1

    chown -R caddy:caddy /var/log/caddy
    if ! systemctl restart caddy.service; then
        tx_rollback "Сбой запуска caddy.service"
        return 1
    fi

    if ! tx_verify_service "caddy" 8 || ! tx_verify_tcp_port 443 || ! tx_verify_tcp_port 80; then
        tx_rollback "Health-check caddy.service или портов 80/443 TCP не пройден"
        return 1
    fi

    # Проверяем, что именно Caddy не занял 443/UDP (Xray Hysteria 2 может уже слушать 443/UDP)
    if ss -ulnpH 2>/dev/null | awk '$4 ~ /:443$/ && $0 ~ /"caddy"/ {found=1} END {exit !found}'; then
        tx_rollback "Caddy неожиданно занял 443/UDP (порт зарезервирован под Xray Hysteria 2)"
        return 1
    fi

    tx_commit
    if protocols_is_enabled naive; then
        state_update_jq '.proxy.components.caddy = "installed" | .proxy.components.naiveproxy = "installed"'
        log_success "caddy" "Единый фронтенд Caddy + NaiveProxy успешно установлен, запущен и проверен (80/tcp, 443/tcp; 443/udp свободен)."
    else
        state_update_jq '.proxy.components.caddy = "installed" | .proxy.components.naiveproxy = "disabled"'
        log_success "caddy" "Фронтенд Caddy успешно установлен, запущен и проверен (NaiveProxy отключён; 80/tcp, 443/tcp; 443/udp свободен)."
    fi
}
