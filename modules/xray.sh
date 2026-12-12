#!/usr/bin/env bash
# Omega_Proxy — Этап 5.3: Xray-core (VLESS XHTTP UDS + vlessenc, Hysteria 2 + salamander, SOCKS5, BLOCK РФ, geodata auto-update)

_xray_ensure_user_and_dirs() {
    if ! id -u xray >/dev/null 2>&1; then
        useradd --system --home-dir /var/lib/xray --no-create-home \
            --shell /usr/sbin/nologin --user-group xray
        log_info "xray" "Создан системный пользователь 'xray' (без shell)."
    fi

    # Даём пользователю caddy доступ к Unix-сокету /run/xray/xhttp.sock (0660 xray:xray)
    if id -u caddy >/dev/null 2>&1; then
        if ! id -nG caddy | grep -qw xray; then
            usermod -aG xray caddy
            log_info "xray" "Пользователь 'caddy' добавлен в группу 'xray' для доступа к UDS ${OMEGA_XRAY_SOCK}."
        fi
    fi

    mkdir -p "$OMEGA_XRAY_ETC_DIR" "$OMEGA_XRAY_ASSET_DIR" "$OMEGA_XRAY_CERT_DIR" \
             /var/lib/xray /var/log/xray

    chown root:xray "$OMEGA_XRAY_ETC_DIR" /var/lib/xray "$OMEGA_XRAY_CERT_DIR"
    chmod 0750 "$OMEGA_XRAY_ETC_DIR" /var/lib/xray "$OMEGA_XRAY_CERT_DIR"

    chown root:root "$OMEGA_XRAY_ASSET_DIR"
    chmod 0755 "$OMEGA_XRAY_ASSET_DIR"

    chown -R xray:xray /var/log/xray
    chmod 0750 /var/log/xray
}

# Синхронизация изолированной пары сертификатов в /var/lib/xray/cert (dns01 или http01)
_xray_sync_certs() {
    local acme_mode base_domain hy2_d
    acme_mode="$(jq -r '.acme.mode // "dns01"' "$OMEGA_CONFIG_FILE")"
    base_domain="$(jq -r '.domains.base // empty' "$OMEGA_CONFIG_FILE")"
    hy2_d="$(jq -r '.domains.roles.hysteria // empty' "$OMEGA_CONFIG_FILE")"

    if [[ "$acme_mode" == "dns01" ]]; then
        if [[ ! -s "${OMEGA_XRAY_CERT_DIR}/fullchain.pem" || ! -s "${OMEGA_XRAY_CERT_DIR}/privkey.pem" ]]; then
            acme_deploy_wildcard_certs "$base_domain" || return 1
        fi
    else
        local caddy_crt caddy_key
        caddy_crt="$(find /var/lib/caddy/.local/share/caddy/certificates -type f -name "${hy2_d}.crt" 2>/dev/null | head -n1 || true)"
        caddy_key="$(find /var/lib/caddy/.local/share/caddy/certificates -type f -name "${hy2_d}.key" 2>/dev/null | head -n1 || true)"
        if [[ -z "$caddy_crt" || -z "$caddy_key" ]]; then
            log_error "xray" "Режим http01: сертификаты Caddy для '${hy2_d}' ещё не выпущены. Дождитесь выпуска сертификата Caddy и повторите."
            return 1
        fi
        install -m 0640 -o root -g xray "$caddy_crt" "${OMEGA_XRAY_CERT_DIR}/fullchain.pem"
        install -m 0640 -o root -g xray "$caddy_key" "${OMEGA_XRAY_CERT_DIR}/privkey.pem"
    fi

    chown root:xray "$OMEGA_XRAY_CERT_DIR" "${OMEGA_XRAY_CERT_DIR}/fullchain.pem" "${OMEGA_XRAY_CERT_DIR}/privkey.pem"
    chmod 0750 "$OMEGA_XRAY_CERT_DIR"
    chmod 0640 "${OMEGA_XRAY_CERT_DIR}/fullchain.pem" "${OMEGA_XRAY_CERT_DIR}/privkey.pem"
}

# Установка официального Xray-core с проверкой SHA-256 по файлу .dgst
# shellcheck disable=SC2120
xray_install_binary() {
    local force_reinstall="${1:-0}"

    if [[ "$force_reinstall" -ne 1 && -x "$OMEGA_XRAY_BIN" ]]; then
        local cur_ver
        cur_ver="$("$OMEGA_XRAY_BIN" version 2>/dev/null | awk 'NR==1 {print $2}' || true)"
        if [[ -n "$cur_ver" ]]; then
            log_info "xray" "Бинарник Xray-core ${cur_ver} уже установлен (${OMEGA_XRAY_BIN}) — пропуск загрузки."
            return 0
        fi
    fi

    if ! command -v unzip >/dev/null 2>&1; then
        log_info "xray" "Установка unzip для распаковки официального архива Xray-core..."
        DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends unzip >/dev/null
    fi

    local asset_zip
    case "$OMEGA_ARCH" in
        amd64) asset_zip="Xray-linux-64.zip" ;;
        arm64) asset_zip="Xray-linux-arm64-v8a.zip" ;;
        *)
            log_error "xray" "Неподдерживаемая архитектура '${OMEGA_ARCH}' для Xray-core."
            return 1
            ;;
    esac

    local stage_dir release_json tag zip_url dgst_url expected_sha
    mkdir -p "$OMEGA_STATE_DIR"
    stage_dir="$(mktemp -d "${OMEGA_STATE_DIR}/xray-dl.XXXXXX")"
    chmod 0700 "$stage_dir"

    log_info "xray" "Получение данных о последнем официальном релизе XTLS/Xray-core..."
    if ! release_json="$(curl -4fsSL --retry 3 --connect-timeout 15 \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/XTLS/Xray-core/releases/latest")"; then
        rm -rf "$stage_dir"
        log_error "xray" "Не удалось получить метаданные релиза XTLS/Xray-core с GitHub."
        return 1
    fi

    tag="$(jq -r '.tag_name // empty' <<< "$release_json")"
    zip_url="$(jq -r --arg n "$asset_zip" '.assets[] | select(.name == $n) | .browser_download_url' <<< "$release_json" | head -n1)"
    dgst_url="$(jq -r --arg n "${asset_zip}.dgst" '.assets[] | select(.name == $n) | .browser_download_url' <<< "$release_json" | head -n1)"

    if [[ -z "$tag" || -z "$zip_url" || -z "$dgst_url" ]]; then
        rm -rf "$stage_dir"
        log_error "xray" "В релизе XTLS/Xray-core не найдены артефакты ${asset_zip} и ${asset_zip}.dgst."
        return 1
    fi

    log_info "xray" "Загрузка Xray-core ${tag} (${asset_zip}) и контрольных сумм (.dgst)..."
    if ! curl -4fsSL --retry 3 "$zip_url" -o "${stage_dir}/${asset_zip}" || \
       ! curl -4fsSL --retry 3 "$dgst_url" -o "${stage_dir}/${asset_zip}.dgst"; then
        rm -rf "$stage_dir"
        log_error "xray" "Ошибка загрузки артефактов Xray-core ${tag}."
        return 1
    fi

    expected_sha="$(awk -F'=' '/^(SHA256|SHA2-256)=/ {gsub(/[[:space:]]/, "", $2); print tolower($2); exit}' "${stage_dir}/${asset_zip}.dgst")"
    if [[ ! "$expected_sha" =~ ^[0-9a-f]{64}$ ]]; then
        rm -rf "$stage_dir"
        log_error "xray" "Не удалось извлечь корректный SHA-256 из ${asset_zip}.dgst."
        return 1
    fi

    if ! ( cd "$stage_dir" && printf '%s  %s\n' "$expected_sha" "$asset_zip" | sha256sum -c --strict --quiet - ); then
        rm -rf "$stage_dir"
        log_error "xray" "ОШИБКА ПРОВЕРКИ SHA-256 архива ${asset_zip}! Установка прервана."
        return 1
    fi
    log_success "xray" "Контрольная сумма SHA-256 для Xray-core ${tag} подтверждена."

    unzip -q -o "${stage_dir}/${asset_zip}" xray -d "$stage_dir"
    install -m 0755 -o root -g root "${stage_dir}/xray" "$OMEGA_XRAY_BIN"
    rm -rf "$stage_dir"

    local bin_sha
    bin_sha="$(sha256sum "$OMEGA_XRAY_BIN" | awk '{print $1}')"
    state_update_jq '.components.xray = {version: $v, sha256: $s}' --arg v "$tag" --arg s "$bin_sha"
    log_success "xray" "Xray-core ${tag} установлен в ${OMEGA_XRAY_BIN}."
}

# Безопасная пофайловая загрузка geosite.dat и geoip.dat из runetfreedom/russia-v2ray-rules-dat (SHA-256)
xray_download_geodata() {
    local base_url="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download"
    local stage_dir f expected_sha actual_sha
    mkdir -p "$OMEGA_STATE_DIR"
    stage_dir="$(mktemp -d "${OMEGA_STATE_DIR}/geodata.XXXXXX")"
    chmod 0700 "$stage_dir"

    mkdir -p "$OMEGA_XRAY_ASSET_DIR"
    chown root:root "$OMEGA_XRAY_ASSET_DIR"
    chmod 0755 "$OMEGA_XRAY_ASSET_DIR"

    for f in geosite.dat geoip.dat; do
        log_info "xray" "Загрузка ${f} и ${f}.sha256sum (runetfreedom/russia-v2ray-rules-dat)..."
        if ! curl -4fsSL --retry 3 --connect-timeout 15 "${base_url}/${f}" -o "${stage_dir}/${f}" || \
           ! curl -4fsSL --retry 3 --connect-timeout 15 "${base_url}/${f}.sha256sum" -o "${stage_dir}/${f}.sha256sum"; then
            rm -rf "$stage_dir"
            log_error "xray" "Ошибка загрузки ${f} или ${f}.sha256sum."
            return 1
        fi

        expected_sha="$(awk '{print tolower($1); exit}' "${stage_dir}/${f}.sha256sum")"
        actual_sha="$(sha256sum "${stage_dir}/${f}" | awk '{print tolower($1)}')"
        if [[ ! "$expected_sha" =~ ^[0-9a-f]{64}$ || "$expected_sha" != "$actual_sha" ]]; then
            rm -rf "$stage_dir"
            log_error "xray" "ОШИБКА ПРОВЕРКИ SHA-256 для ${f}!"
            return 1
        fi

        # Атомарная установка отдельного файла
        install -m 0644 -o root -g root "${stage_dir}/${f}" "${OMEGA_XRAY_ASSET_DIR}/${f}.new"
        mv -f "${OMEGA_XRAY_ASSET_DIR}/${f}.new" "${OMEGA_XRAY_ASSET_DIR}/${f}"
        rm -f "${stage_dir}/${f}" "${stage_dir}/${f}.sha256sum"
        log_success "xray" "База ${f} проверена по SHA-256 и установлена."
    done

    rm -rf "$stage_dir"
    local gs_sha gi_sha now_iso
    gs_sha="$(sha256sum "${OMEGA_XRAY_ASSET_DIR}/geosite.dat" | awk '{print $1}')"
    gi_sha="$(sha256sum "${OMEGA_XRAY_ASSET_DIR}/geoip.dat" | awk '{print $1}')"
    now_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    state_update_jq '.components.geodata = {source: "runetfreedom/russia-v2ray-rules-dat", updated_at: $t, geosite_sha256: $gs, geoip_sha256: $gi}' \
        --arg t "$now_iso" --arg gs "$gs_sha" --arg gi "$gi_sha"
}

# Установка ежедневного безопасного пофайлового автообновлятора geo-баз с автооткатом
_xray_install_geodata_updater() {
    mkdir -p /usr/local/libexec
    cat > "$OMEGA_XRAY_GEO_UPDATER" <<EOF
#!/usr/bin/env bash
# Omega_Proxy — ежедневное безопасное пофайловое обновление geosite.dat и geoip.dat с автооткатом
set -Eeuo pipefail
umask 077

readonly ASSET_DIR="${OMEGA_XRAY_ASSET_DIR}"
readonly XRAY_BIN="${OMEGA_XRAY_BIN}"
readonly XRAY_CONF="${OMEGA_XRAY_CONF_FILE}"
readonly BASE_URL="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download"
readonly LOCK_FILE="/run/omega-proxy/geodata-update.lock"

mkdir -p /run/omega-proxy
exec 9>"\$LOCK_FILE"
if ! flock -n 9; then
    echo "[WARN] Обновление geo-баз уже выполняется другим процессом." >&2
    exit 0
fi

mkdir -p "${OMEGA_STATE_DIR}"
TMP_DIR="\$(mktemp -d "${OMEGA_STATE_DIR}/geodata-upd.XXXXXX")"
chmod 0700 "\$TMP_DIR"
cleanup() { rm -rf "\$TMP_DIR"; }
trap cleanup EXIT

UPDATED_FILES=()

update_single_file() {
    local fname="\$1"
    local target="\${ASSET_DIR}/\${fname}"
    local dl="\${TMP_DIR}/\${fname}"
    local dl_sum="\${TMP_DIR}/\${fname}.sha256sum"
    local bak="\${TMP_DIR}/\${fname}.bak"

    if ! curl -4fsSL --retry 3 --connect-timeout 15 "\${BASE_URL}/\${fname}" -o "\$dl" || \
       ! curl -4fsSL --retry 3 --connect-timeout 15 "\${BASE_URL}/\${fname}.sha256sum" -o "\$dl_sum"; then
        echo "[ERROR] Не удалось загрузить \${fname} — текущий файл сохранён." >&2
        return 1
    fi

    local expected_sha new_sha cur_sha=""
    expected_sha="\$(awk '{print tolower(\$1); exit}' "\$dl_sum")"
    new_sha="\$(sha256sum "\$dl" | awk '{print tolower(\$1)}')"

    if [[ ! "\$expected_sha" =~ ^[0-9a-f]{64}\$ || "\$expected_sha" != "\$new_sha" ]]; then
        echo "[ERROR] Несовпадение SHA-256 для \${fname} — обновление отклонено." >&2
        return 1
    fi

    # Минимальный порог размера (защита от пустого/битого файла > 100 КБ)
    local fsize
    fsize="\$(stat -c '%s' "\$dl")"
    if (( fsize < 102400 )); then
        echo "[ERROR] Подозрительно малый размер \${fname} (\${fsize} байт) — отклонено." >&2
        return 1
    fi

    if [[ -f "\$target" ]]; then
        cur_sha="\$(sha256sum "\$target" | awk '{print tolower(\$1)}')"
        if [[ "\$cur_sha" == "\$new_sha" ]]; then
            echo "[INFO] \${fname}: актуальная версия уже установлена (пропуск)."
            return 0
        fi
        cp -a "\$target" "\$bak"
    fi

    # Атомарная замена одного файла + немедленная валидация конфигурации Xray
    install -m 0644 -o root -g root "\$dl" "\${target}.new"
    mv -f "\${target}.new" "\$target"

    if ! XRAY_LOCATION_ASSET="\$ASSET_DIR" "\$XRAY_BIN" run -test -config "\$XRAY_CONF" >/dev/null 2>&1; then
        echo "[ERROR] xray run -test провален с новым \${fname}! Выполняется откат файла." >&2
        if [[ -f "\$bak" ]]; then
            cp -a "\$bak" "\${target}.rb"
            mv -f "\${target}.rb" "\$target"
            chmod 0644 "\$target"
            chown root:root "\$target"
        fi
        return 1
    fi

    UPDATED_FILES+=("\$fname")
    echo "[OK] \${fname} проверен по SHA-256, протестирован с Xray и обновлён."
    return 0
}

rc=0
for geo_f in geosite.dat geoip.dat; do
    if ! update_single_file "\$geo_f"; then
        rc=1
    fi
done

if (( \${#UPDATED_FILES[@]} > 0 )); then
    if systemctl is-active --quiet xray.service; then
        if ! systemctl restart xray.service || ! sleep 2 || ! systemctl is-active --quiet xray.service; then
            echo "[ERROR] xray.service не поднялся после обновления geo-баз! Откат всех обновлённых файлов..." >&2
            for geo_f in "\${UPDATED_FILES[@]}"; do
                if [[ -f "\${TMP_DIR}/\${geo_f}.bak" ]]; then
                    cp -a "\${TMP_DIR}/\${geo_f}.bak" "\${ASSET_DIR}/\${geo_f}.rb"
                    mv -f "\${ASSET_DIR}/\${geo_f}.rb" "\${ASSET_DIR}/\${geo_f}"
                    chmod 0644 "\${ASSET_DIR}/\${geo_f}"
                    chown root:root "\${ASSET_DIR}/\${geo_f}"
                fi
            done
            systemctl restart xray.service || true
            exit 1
        fi
        echo "[OK] xray.service успешно перезапущен с обновлёнными geo-базами (\${UPDATED_FILES[*]})."
    fi
fi

exit "\$rc"
EOF
    chmod 0750 "$OMEGA_XRAY_GEO_UPDATER"
    chown root:root "$OMEGA_XRAY_GEO_UPDATER"

    cat > /etc/systemd/system/omega-xray-geodata-update.service <<EOF
[Unit]
Description=Omega_Proxy Safe Per-File Xray Geodata Updater
After=network-online.target xray.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${OMEGA_XRAY_GEO_UPDATER}
UMask=0077
LimitCORE=0
EOF

    cat > /etc/systemd/system/omega-xray-geodata-update.timer <<'EOF'
[Unit]
Description=Daily Omega_Proxy Xray Geodata Auto-Update

[Timer]
OnCalendar=*-*-* 04:30:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    chmod 0644 /etc/systemd/system/omega-xray-geodata-update.service \
               /etc/systemd/system/omega-xray-geodata-update.timer
    systemctl daemon-reload
    systemctl enable --now omega-xray-geodata-update.timer >/dev/null 2>&1
    log_success "xray" "Настроено ежедневное безопасное автообновление geo-баз (omega-xray-geodata-update.timer)."
}

# Генерация config.json (с автопроверкой опционального geosite-тега ip-geo-detect) и валидация xray run -test
xray_render_and_validate() {
    local stage_dir="$1"
    local hy2_d
    hy2_d="$(jq -r '.domains.roles.hysteria // empty' "$OMEGA_CONFIG_FILE")"

    if [[ -z "$hy2_d" ]]; then
        log_error "xray" "В ${OMEGA_CONFIG_FILE} не найден поддомен Hysteria 2."
        return 1
    fi

    secrets_ensure_xray_xhttp "$OMEGA_XRAY_BIN" || return 1
    secrets_ensure_grpc_service || return 1
    secrets_ensure_hysteria || return 1
    secrets_ensure_xray_socks || return 1

    local x_uuid x_path x_dec g_svc hy_auth hy_obfs s_user s_pass
    x_uuid="$(secrets_get '.xhttp.uuid')"
    x_path="$(secrets_get '.xhttp.path')"
    x_dec="$(secrets_get '.xhttp.decryption')"
    g_svc="$(secrets_get '.grpc.service_name')"
    hy_auth="$(secrets_get '.hysteria.auth')"
    hy_obfs="$(secrets_get '.hysteria.salamander')"
    s_user="$(secrets_get '.xray_socks.user')"
    s_pass="$(secrets_get '.xray_socks.pass')"

    if [[ -z "$x_uuid" || -z "$x_path" || -z "$x_dec" || -z "$g_svc" || -z "$hy_auth" || -z "$hy_obfs" || -z "$s_user" || -z "$s_pass" ]]; then
        log_error "xray" "Не удалось загрузить полный набор секретов Xray из ${OMEGA_SECRETS_FILE}."
        return 1
    fi

    local st_conf="${stage_dir}/xray-config.json"

    _write_xray_json() {
        local include_ip_detect_tag="$1"
        local ip_block_domains_json
        if [[ "$include_ip_detect_tag" == "1" ]]; then
            ip_block_domains_json='["domain:ifconfig.me","domain:checkip.amazonaws.com","domain:ipify.org","domain:2ip.io","geosite:category-ip-geo-detect"]'
        else
            ip_block_domains_json='["domain:ifconfig.me","domain:checkip.amazonaws.com","domain:ipify.org","domain:2ip.io","domain:2ip.ru","domain:ipinfo.io","domain:whoer.net","domain:ipleak.net","domain:icanhazip.com","domain:ident.me"]'
        fi

        (
            umask 077
            jq -n \
                --arg hy2_d "$hy2_d" \
                --arg hy_auth "$hy_auth" \
                --arg hy_obfs "$hy_obfs" \
                --arg cert "${OMEGA_XRAY_CERT_DIR}/fullchain.pem" \
                --arg key "${OMEGA_XRAY_CERT_DIR}/privkey.pem" \
                --arg sock "${OMEGA_XRAY_SOCK},0660" \
                --arg grpc_sock "${OMEGA_XRAY_GRPC_SOCK},0660" \
                --arg x_uuid "$x_uuid" \
                --arg x_dec "$x_dec" \
                --arg x_path "/${x_path}" \
                --arg g_svc "$g_svc" \
                --arg s_user "$s_user" \
                --arg s_pass "$s_pass" \
                --argjson ip_chk "$ip_block_domains_json" \
                '{
                    log: {
                        dnsLog: false,
                        access: "none",
                        error: "/var/log/xray/error.log",
                        loglevel: "warning"
                    },
                    dns: {
                        servers: [
                            "https+local://8.8.4.4/dns-query",
                            "https+local://8.8.8.8/dns-query",
                            "https+local://1.1.1.1/dns-query",
                            "localhost"
                        ],
                        queryStrategy: "UseIPv4"
                    },
                    inbounds: [
                        {
                            tag: "Hysteria2",
                            listen: "0.0.0.0",
                            port: 443,
                            protocol: "hysteria",
                            settings: {
                                version: 2,
                                clients: [{ auth: $hy_auth }]
                            },
                            streamSettings: {
                                network: "hysteria",
                                security: "tls",
                                tlsSettings: {
                                    serverName: $hy2_d,
                                    alpn: ["h3"],
                                    certificates: [
                                        {
                                            usage: "encipherment",
                                            certificateFile: $cert,
                                            keyFile: $key
                                        }
                                    ]
                                },
                                hysteriaSettings: { version: 2 },
                                finalmask: {
                                    udp: [
                                        {
                                            type: "salamander",
                                            settings: { password: $hy_obfs }
                                        }
                                    ],
                                    quicParams: { congestion: "bbr" }
                                }
                            },
                            sniffing: {
                                enabled: true,
                                destOverride: ["http", "tls", "quic"]
                            }
                        },
                        {
                            tag: "vsXHTTPtls",
                            listen: $sock,
                            protocol: "vless",
                            settings: {
                                clients: [{ id: $x_uuid }],
                                decryption: $x_dec
                            },
                            streamSettings: {
                                network: "xhttp",
                                xhttpSettings: {
                                    mode: "auto",
                                    path: $x_path,
                                    xPaddingBytes: "100-1000"
                                },
                                security: "none",
                                sockopt: {
                                    acceptProxyProtocol: false,
                                    trustedXForwardedFor: ["X-Real-IP"]
                                }
                            },
                            sniffing: {
                                enabled: true,
                                destOverride: ["http", "tls", "quic"]
                            }
                        },
                        {
                            tag: "vsGRPCtls",
                            listen: $grpc_sock,
                            protocol: "vless",
                            settings: {
                                clients: [{ id: $x_uuid }],
                                decryption: $x_dec
                            },
                            streamSettings: {
                                network: "grpc",
                                grpcSettings: {
                                    serviceName: $g_svc
                                },
                                security: "none",
                                sockopt: {
                                    acceptProxyProtocol: false,
                                    trustedXForwardedFor: ["X-Real-IP"]
                                }
                            },
                            sniffing: {
                                enabled: true,
                                destOverride: ["http", "tls", "quic"]
                            }
                        },
                        {
                            tag: "socks5",
                            port: 10443,
                            listen: "127.0.0.1",
                            protocol: "mixed",
                            settings: {
                                ip: "127.0.0.1",
                                udp: true,
                                auth: "password",
                                accounts: [{ user: $s_user, pass: $s_pass }]
                            },
                            sniffing: {
                                enabled: true,
                                destOverride: ["http", "tls", "quic"]
                            }
                        }
                    ],
                    outbounds: [
                        {
                            tag: "direct",
                            protocol: "freedom",
                            settings: {},
                            streamSettings: {
                                sockopt: { domainStrategy: "ForceIPv4" }
                            }
                        },
                        {
                            tag: "block",
                            protocol: "blackhole"
                        }
                    ],
                    routing: {
                        domainStrategy: "IPIfNonMatch",
                        rules: [
                            { ip: ["geoip:private"], outboundTag: "block" },
                            { port: "25, 135, 137-139, 445", outboundTag: "block" },
                            { protocol: ["bittorrent"], outboundTag: "block" },
                            { domain: ["geosite:category-ads", "geosite:private"], outboundTag: "block" },
                            { domain: $ip_chk, outboundTag: "block" },
                            {
                                domain: [
                                    "geosite:ru-available-only-inside",
                                    "geosite:category-gov-ru",
                                    "geosite:category-ru",
                                    "regexp:\\.(ru|su|xn--p1ai)$"
                                ],
                                outboundTag: "block"
                            },
                            { ip: ["geoip:ru"], outboundTag: "block" }
                        ]
                    }
                }' > "$st_conf"
        )
    }

    _write_xray_json 1
    if ! XRAY_LOCATION_ASSET="$OMEGA_XRAY_ASSET_DIR" "$OMEGA_XRAY_BIN" run -test -config "$st_conf" >/dev/null 2>&1; then
        # Если в geosite.dat отсутствует тег category-ip-geo-detect — подставляем расширенный явный список IP-чекеров
        log_warning "xray" "Тег geosite:category-ip-geo-detect не найден в geosite.dat — применяем явный список IP-чекеров и повторяем проверку..."
        _write_xray_json 0
        if ! XRAY_LOCATION_ASSET="$OMEGA_XRAY_ASSET_DIR" "$OMEGA_XRAY_BIN" run -test -config "$st_conf" >/dev/null 2>&1; then
            log_error "xray" "Валидация 'xray run -test' провалена! Вывод диагностики:"
            XRAY_LOCATION_ASSET="$OMEGA_XRAY_ASSET_DIR" "$OMEGA_XRAY_BIN" run -test -config "$st_conf" 2>&1 | sed 's/^/  /' >&2 || true
            return 1
        fi
    fi

    if id -u xray >/dev/null 2>&1 && [[ -d /var/log/xray ]]; then
        chown -R xray:xray /var/log/xray
        find /var/log/xray -type f -exec chmod 0640 {} +
    fi

    log_success "xray" "Валидация конфигурации Xray (xray run -test) пройдена успешно."
}

_xray_install_systemd_unit() {
    cat > /etc/systemd/system/xray.service <<EOF
[Unit]
Description=Omega_Proxy Xray Core (VLESS XHTTP + Hysteria 2 + SOCKS5)
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=simple
User=xray
Group=xray
RuntimeDirectory=xray
RuntimeDirectoryMode=0750
Environment=XRAY_LOCATION_ASSET=${OMEGA_XRAY_ASSET_DIR}
ExecStart=${OMEGA_XRAY_BIN} run -config ${OMEGA_XRAY_CONF_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
LimitCORE=0
UMask=0007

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
ReadWritePaths=/var/log/xray
ReadOnlyPaths=${OMEGA_XRAY_ETC_DIR} ${OMEGA_XRAY_CERT_DIR} ${OMEGA_XRAY_ASSET_DIR}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 /etc/systemd/system/xray.service
    systemctl daemon-reload
}

_xray_open_firewall_ports() {
    mkdir -p "$OMEGA_NFT_DIR"
    cat > "${OMEGA_NFT_DIR}/20-proxy.nft" <<'EOF'
# Omega_Proxy — порты фронтенда Caddy (TCP 80/443) и Xray Hysteria 2 (UDP 443)
tcp dport { 80, 443 } accept
udp dport 443 accept
EOF
    chmod 0640 "${OMEGA_NFT_DIR}/20-proxy.nft"

    if ! nft -c -f "$OMEGA_NFT_CONF"; then
        log_error "xray" "Ошибка синтаксиса nftables после добавления 443/udp!"
        return 1
    fi

    systemctl reload nftables.service
    if systemctl is-active --quiet fail2ban.service; then
        systemctl restart fail2ban.service
    fi
    log_success "xray" "Порт 443/udp (Hysteria 2) открыт в nftables (Fail2ban синхронизирован)."
}

# Полная транзакционная установка и запуск Xray-core
# Выбор uTLS fingerprint для клиентских конфигураций VLESS XHTTP (полный список Xray-core, по умолчанию firefox)
_xray_choose_fingerprint() {
    secrets_init_vault
    local existing_fp
    existing_fp="$(secrets_get '.xray_client.fingerprint')"
    if [[ -n "$existing_fp" ]]; then
        log_info "xray" "Используется сохранённый uTLS fingerprint клиента: ${existing_fp}."
        return 0
    fi

    printf '\n%bВыбор uTLS fingerprint для клиентских конфигураций Xray (VLESS XHTTP)%b\n' "$UI_BOLD" "$UI_RESET" >&2
    printf '  %b1)%b firefox     (по умолчанию — Mozilla Firefox)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b2)%b chrome      (Google Chrome)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b3)%b safari      (Apple Safari)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b4)%b ios         (Apple iOS)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b5)%b android     (Android)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b6)%b edge        (Microsoft Edge)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b7)%b 360         (360 Browser)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b8)%b qq          (QQ Browser)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf '  %b9)%b random      (случайный актуальный браузер при запуске Xray)\n' "$UI_CYAN" "$UI_RESET" >&2
    printf ' %b10)%b randomized  (уникальный случайный отпечаток TLS 1.3 + X25519)\n' "$UI_CYAN" "$UI_RESET" >&2

    local raw_choice="" clean_choice="" chosen_fp=""
    while true; do
        printf '%bВыберите fingerprint [1-10 или имя, Enter = firefox]: %b' "$UI_BOLD" "$UI_RESET" >&2
        IFS= read -r raw_choice || return 1
        clean_choice="${raw_choice,,}"
        clean_choice="${clean_choice//[^a-z0-9]/}"
        [[ -z "$clean_choice" ]] && clean_choice="1"
        case "$clean_choice" in
            1|firefox)     chosen_fp="firefox" ;;
            2|chrome)      chosen_fp="chrome" ;;
            3|safari)      chosen_fp="safari" ;;
            4|ios)         chosen_fp="ios" ;;
            5|android)     chosen_fp="android" ;;
            6|edge)        chosen_fp="edge" ;;
            7|360)         chosen_fp="360" ;;
            8|qq)          chosen_fp="qq" ;;
            9|random)      chosen_fp="random" ;;
            10|randomized) chosen_fp="randomized" ;;
            *)
                log_warning "xray" "Неверный выбор '${raw_choice}'. Укажите число от 1 до 10 или имя из списка." >&2
                continue
                ;;
        esac
        break
    done

    secrets_update_jq '.xray_client.fingerprint = $fp' --arg fp "$chosen_fp"
    state_update_jq 'if (.components.xray | type) == "object" then .components.xray.fingerprint = $fp else .xray_client.fingerprint = $fp end' --arg fp "$chosen_fp"
    log_success "xray" "Выбран клиентский uTLS fingerprint: ${chosen_fp} (серверный /etc/xray/config.json не изменяется)."
}

xray_install_and_configure() {
    _xray_choose_fingerprint || return 1
    _xray_ensure_user_and_dirs
    xray_install_binary 0 || return 1
    xray_download_geodata || return 1
    _xray_sync_certs || return 1

    tx_begin "install-xray" "xray" "caddy" || return 1
    local st_dir
    st_dir="$(tx_stage_dir)"

    if ! xray_render_and_validate "$st_dir"; then
        tx_rollback "Ошибка генерации или валидации конфигурации Xray"
        return 1
    fi

    install -m 0640 -o root -g xray "${st_dir}/xray-config.json" "$OMEGA_XRAY_CONF_FILE"

    # Logrotate для error.log Xray
    cat > /etc/logrotate.d/omega-xray <<'EOF'
/var/log/xray/*.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
EOF
    chmod 0644 /etc/logrotate.d/omega-xray

    if ! _xray_open_firewall_ports; then
        tx_rollback "Не удалось открыть 443/udp в nftables"
        return 1
    fi

    _xray_install_systemd_unit
    systemctl enable xray.service >/dev/null 2>&1

    chown -R xray:xray /var/log/xray
    find /var/log/xray -type f -exec chmod 0640 {} +

    if ! systemctl restart xray.service; then
        tx_rollback "Сбой запуска xray.service"
        return 1
    fi

    # Перезапускаем caddy, чтобы он подхватил дополнительную группу xray для UDS-сокета
    if systemctl is-active --quiet caddy.service; then
        systemctl restart caddy.service
    fi

    local ready=0 wait_i
    for (( wait_i = 1; wait_i <= 15; wait_i++ )); do
        if systemctl is-active --quiet xray.service \
            && tx_verify_udp_port 443 \
            && tx_verify_tcp_port 10443 \
            && tx_verify_unix_socket "$OMEGA_XRAY_SOCK" \
            && tx_verify_unix_socket "$OMEGA_XRAY_GRPC_SOCK"; then
            ready=1
            break
        fi
        sleep 1
    done

    if [[ "$ready" -ne 1 ]]; then
        local failed_checks=()
        systemctl is-active --quiet xray.service || failed_checks+=("xray.service")
        tx_verify_udp_port 443 || failed_checks+=("443/UDP")
        tx_verify_tcp_port 10443 || failed_checks+=("10443/TCP")
        tx_verify_unix_socket "$OMEGA_XRAY_SOCK" || failed_checks+=("${OMEGA_XRAY_SOCK}")
        tx_verify_unix_socket "$OMEGA_XRAY_GRPC_SOCK" || failed_checks+=("${OMEGA_XRAY_GRPC_SOCK}")
        log_error "xray" "Не пройдены проверки готовности Xray: ${failed_checks[*]}"
        journalctl -u xray.service -n 20 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        if [[ -s /var/log/xray/error.log ]]; then
            tail -n 20 /var/log/xray/error.log | sed 's/^/  /' >&2 || true
        fi
        tx_rollback "Health-check Xray не пройден (${failed_checks[*]})"
        return 1
    fi

    if systemctl is-enabled --quiet caddy.service 2>/dev/null && ! tx_verify_service "caddy" 6; then
        tx_rollback "caddy.service не восстановился после добавления в группу xray"
        return 1
    fi

    _xray_install_geodata_updater
    tx_commit

    state_update_jq '.proxy.components.xray = "installed" | .proxy.components.hysteria2 = "installed"'
    log_success "xray" "Xray-core (VLESS XHTTP UDS + vlessenc, Hysteria 2 443/UDP + salamander, SOCKS5, BLOCK РФ) успешно установлен и проверен."
}
