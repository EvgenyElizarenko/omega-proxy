#!/usr/bin/env bash
# Omega_Proxy — управление TLS-сертификатами (DNS-01 wildcard через официальный lego / HTTP-01 через Caddy)

# Установка официального бинарника go-acme/lego с проверкой SHA-256
# shellcheck disable=SC2120
acme_install_lego() {
    if [[ -x "$OMEGA_LEGO_BIN" && "${1:-}" != "--force" ]]; then
        log_info "acme" "Бинарник lego уже установлен (${OMEGA_LEGO_BIN}) — пропуск загрузки."
        return 0
    fi

    local stage_dir release_json tag tar_url sum_url tar_name sum_name expected_line
    stage_dir="$(mktemp -d "${OMEGA_RUN_DIR}/lego.XXXXXX")"
    chmod 0700 "$stage_dir"

    log_info "acme" "Получение информации о последнем официальном релизе go-acme/lego..."
    if ! release_json="$(curl -fsSL --retry 3 --connect-timeout 15 \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/go-acme/lego/releases/latest")"; then
        rm -rf "$stage_dir"
        log_error "acme" "Не удалось получить метаданные релиза go-acme/lego с GitHub."
        return 1
    fi

    tag="$(jq -r '.tag_name // empty' <<< "$release_json")"
    tar_url="$(jq -r --arg arch "$OMEGA_ARCH" \
        '.assets[] | select(.name | test("^lego_.*_linux_" + $arch + "\\.tar\\.gz$")) | .browser_download_url' \
        <<< "$release_json" | head -n1)"
    sum_url="$(jq -r \
        '.assets[] | select(.name | test("_checksums\\.txt$")) | .browser_download_url' \
        <<< "$release_json" | head -n1)"

    if [[ -z "$tag" || -z "$tar_url" || -z "$sum_url" ]]; then
        rm -rf "$stage_dir"
        log_error "acme" "В релизе go-acme/lego не найдены ожидаемые артефакты (linux_${OMEGA_ARCH}.tar.gz / checksums.txt)."
        return 1
    fi

    tar_name="$(basename "$tar_url")"
    sum_name="$(basename "$sum_url")"

    log_info "acme" "Загрузка lego ${tag} (${tar_name}) и файла контрольных сумм (${sum_name})..."
    if ! curl -fsSL --retry 3 "$tar_url" -o "${stage_dir}/${tar_name}" || \
       ! curl -fsSL --retry 3 "$sum_url" -o "${stage_dir}/${sum_name}"; then
        rm -rf "$stage_dir"
        log_error "acme" "Ошибка загрузки артефактов lego ${tag}."
        return 1
    fi

    expected_line="$(awk -v f="$tar_name" '$2==f {print $1 "  " $2}' "${stage_dir}/${sum_name}")"
    if [[ -z "$expected_line" ]]; then
        rm -rf "$stage_dir"
        log_error "acme" "В файле ${sum_name} не найдена контрольная сумма для ${tar_name}."
        return 1
    fi

    if ! ( cd "$stage_dir" && printf '%s\n' "$expected_line" | sha256sum -c --strict --quiet - ); then
        rm -rf "$stage_dir"
        log_error "acme" "ОШИБКА ПРОВЕРКИ SHA-256 для ${tar_name}! Установка прервана."
        return 1
    fi
    log_success "acme" "Контрольная сумма SHA-256 архива lego ${tag} подтверждена."

    tar -xzf "${stage_dir}/${tar_name}" -C "$stage_dir" lego
    install -m 0755 -o root -g root "${stage_dir}/lego" "$OMEGA_LEGO_BIN"
    rm -rf "$stage_dir"

    local bin_sha
    bin_sha="$(sha256sum "$OMEGA_LEGO_BIN" | awk '{print $1}')"
    state_update_jq '.components.lego = {version: $v, sha256: $s}' --arg v "$tag" --arg s "$bin_sha"
    log_success "acme" "lego ${tag} установлен в ${OMEGA_LEGO_BIN}."
}

# Безопасное выполнение lego с чтением DNS API секретов из 0600 файла (без source и без args)
_acme_run_lego_with_env() {
    local env_file="$1"
    shift
    (
        set -Eeuo pipefail
        local line k v
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            k="${line%%=*}"
            v="${line#*=}"
            if [[ ! "$k" =~ ^[A-Z0-9_]+$ ]]; then
                printf 'Недопустимое имя переменной в %s\n' "$env_file" >&2
                exit 1
            fi
            export "${k}=${v}"
        done < "$env_file"
        exec "$OMEGA_LEGO_BIN" "$@"
    )
}

# Изолированная раскладка сертификатов для Caddy и Xray (без доступа сервисов к dns-api.env)
acme_deploy_wildcard_certs() {
    local base_domain="$1"
    local src_crt="${OMEGA_ACME_DIR}/certificates/${base_domain}.crt"
    local src_key="${OMEGA_ACME_DIR}/certificates/${base_domain}.key"

    if [[ ! -s "$src_crt" || ! -s "$src_key" ]]; then
        log_error "acme" "Не найдены выпущенные сертификаты lego для '${base_domain}'."
        return 1
    fi

    local caddy_grp="root" xray_grp="root"
    getent group caddy >/dev/null 2>&1 && caddy_grp="caddy"
    getent group xray  >/dev/null 2>&1 && xray_grp="xray"

    mkdir -p "$OMEGA_CADDY_CERT_DIR" "$OMEGA_XRAY_CERT_DIR"
    chown "root:${caddy_grp}" "$OMEGA_CADDY_CERT_DIR"
    chmod 0750 "$OMEGA_CADDY_CERT_DIR"
    chown "root:${xray_grp}" "$OMEGA_XRAY_CERT_DIR"
    chmod 0750 "$OMEGA_XRAY_CERT_DIR"

    install -m 0640 -o root -g "$caddy_grp" "$src_crt" "${OMEGA_CADDY_CERT_DIR}/fullchain.pem"
    install -m 0640 -o root -g "$caddy_grp" "$src_key" "${OMEGA_CADDY_CERT_DIR}/privkey.pem"

    install -m 0640 -o root -g "$xray_grp" "$src_crt" "${OMEGA_XRAY_CERT_DIR}/fullchain.pem"
    install -m 0640 -o root -g "$xray_grp" "$src_key" "${OMEGA_XRAY_CERT_DIR}/privkey.pem"

    if getent group "${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}" >/dev/null 2>&1 \
        || [[ -f "${OMEGA_TRUSTTUNNEL_UNIT:-/etc/systemd/system/trusttunnel.service}" ]]; then
        local tt_grp="root"
        getent group "${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}" >/dev/null 2>&1 && tt_grp="${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}"
        mkdir -p "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}"
        chown "root:${tt_grp}" "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}"
        chmod 0750 "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}"
        install -m 0640 -o root -g "$tt_grp" "$src_crt" "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}/fullchain.pem"
        install -m 0640 -o root -g "$tt_grp" "$src_key" "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}/privkey.pem"
    fi

    log_success "acme" "Изолированные копии сертификатов развёрнуты для активных сервисов (Caddy, Xray и др.)."
}

_acme_install_renew_timer() {
    local base_domain="$1"
    local email="$2"
    local provider="$3"

    mkdir -p /usr/local/libexec
    cat > "$OMEGA_ACME_RENEW_SCRIPT" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

BASE_DOMAIN="${base_domain}"
EMAIL="${email}"
PROVIDER="${provider}"
ENV_FILE="${OMEGA_DNS_ENV_FILE}"
LEGO_BIN="${OMEGA_LEGO_BIN}"
ACME_DIR="${OMEGA_ACME_DIR}"

(
    while IFS= read -r line || [ -n "\$line" ]; do
        [ -z "\$line" ] && continue
        case "\$line" in \\#*) continue ;; esac
        k="\${line%%=*}"
        v="\${line#*=}"
        export "\${k}=\${v}"
    done < "\$ENV_FILE"
    "\$LEGO_BIN" run --ipv4only --accept-tos --email "\$EMAIL" --path "\$ACME_DIR" \
        --cert.name "\$BASE_DOMAIN" \
        --dns "\$PROVIDER" \
        --dns.resolvers 1.1.1.1:53 --dns.resolvers 8.8.8.8:53 \
        --domains "\$BASE_DOMAIN" --domains "*.\$BASE_DOMAIN" \
        --renew-days 30 --no-random-sleep
)

SRC_CRT="\${ACME_DIR}/certificates/\${BASE_DOMAIN}.crt"
SRC_KEY="\${ACME_DIR}/certificates/\${BASE_DOMAIN}.key"

CADDY_GRP="root"; getent group caddy >/dev/null 2>&1 && CADDY_GRP="caddy"
XRAY_GRP="root";  getent group xray  >/dev/null 2>&1 && XRAY_GRP="xray"

install -d -m 0750 -o root -g "\$CADDY_GRP" "${OMEGA_CADDY_CERT_DIR}"
install -d -m 0750 -o root -g "\$XRAY_GRP"  "${OMEGA_XRAY_CERT_DIR}"
install -m 0640 -o root -g "\$CADDY_GRP" "\$SRC_CRT" "${OMEGA_CADDY_CERT_DIR}/fullchain.pem"
install -m 0640 -o root -g "\$CADDY_GRP" "\$SRC_KEY" "${OMEGA_CADDY_CERT_DIR}/privkey.pem"
install -m 0640 -o root -g "\$XRAY_GRP"  "\$SRC_CRT" "${OMEGA_XRAY_CERT_DIR}/fullchain.pem"
install -m 0640 -o root -g "\$XRAY_GRP"  "\$SRC_KEY" "${OMEGA_XRAY_CERT_DIR}/privkey.pem"

if getent group "${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}" >/dev/null 2>&1 || [ -f "${OMEGA_TRUSTTUNNEL_UNIT:-/etc/systemd/system/trusttunnel.service}" ]; then
    TT_GRP="root"; getent group "${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}" >/dev/null 2>&1 && TT_GRP="${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}"
    install -d -m 0750 -o root -g "\$TT_GRP" "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}"
    install -m 0640 -o root -g "\$TT_GRP" "\$SRC_CRT" "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}/fullchain.pem"
    install -m 0640 -o root -g "\$TT_GRP" "\$SRC_KEY" "${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}/privkey.pem"
fi

systemctl is-active --quiet caddy.service && systemctl reload caddy.service || true
systemctl is-active --quiet xray.service  && systemctl restart xray.service || true
systemctl is-active --quiet trusttunnel.service && systemctl reload trusttunnel.service || true
EOF
    chmod 0750 "$OMEGA_ACME_RENEW_SCRIPT"
    chown root:root "$OMEGA_ACME_RENEW_SCRIPT"

    cat > /etc/systemd/system/omega-acme-renew.service <<EOF
[Unit]
Description=Omega_Proxy ACME DNS-01 Certificate Renewal (lego)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${OMEGA_ACME_RENEW_SCRIPT}
UMask=0077
LimitCORE=0
EOF

    cat > /etc/systemd/system/omega-acme-renew.timer <<'EOF'
[Unit]
Description=Daily Omega_Proxy ACME DNS-01 Renewal Check

[Timer]
OnCalendar=*-*-* 03:15:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    chmod 0644 /etc/systemd/system/omega-acme-renew.service /etc/systemd/system/omega-acme-renew.timer
    systemctl daemon-reload
    systemctl enable --now omega-acme-renew.timer >/dev/null 2>&1
    log_success "acme" "Настроен ежедневный таймер продления сертификатов omega-acme-renew.timer."
}

_acme_save_mode() {
    local mode="$1"
    local email="$2"
    local provider="${3:-}"
    local admin_group tmp now
    admin_group="$(state_get '.init.admin_user' 'root')"
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp="$(mktemp "${OMEGA_ETC_DIR}/.config.XXXXXX")"
    chmod 0640 "$tmp"

    jq \
        --arg now "$now" \
        --arg mode "$mode" \
        --arg email "$email" \
        --arg prov "$provider" \
        '.updated_at = $now | .acme = {mode: $mode, email: $email, dns_provider: $prov}' \
        "$OMEGA_CONFIG_FILE" > "$tmp"

    jq empty "$tmp"
    chown "root:${admin_group}" "$tmp" 2>/dev/null || chown root:root "$tmp"
    chmod 0640 "$tmp"
    mv -f "$tmp" "$OMEGA_CONFIG_FILE"
}

acme_configure_interactive() {
    if [[ ! -f "$OMEGA_CONFIG_FILE" ]]; then
        log_error "acme" "Сначала настройте домены (файл ${OMEGA_CONFIG_FILE} отсутствует)."
        return 1
    fi

    local base_domain
    base_domain="$(jq -r '.domains.base // empty' "$OMEGA_CONFIG_FILE")"
    if [[ -z "$base_domain" ]]; then
        log_error "acme" "В ${OMEGA_CONFIG_FILE} не задан базовый домен."
        return 1
    fi

    # Проверка: принадлежат ли все поддомены базовому домену (важно для wildcard)
    local outside_base=0 sub
    while IFS= read -r sub; do
        [[ -z "$sub" ]] && continue
        if [[ "$sub" != *".${base_domain}" ]]; then
            outside_base=1
        fi
    done < <(jq -r '.domains.roles | to_entries[] | .value' "$OMEGA_CONFIG_FILE")

    ui_header "Настройка ACME TLS-сертификатов"
    printf 'Выберите способ получения и продления TLS-сертификатов:\n'
    printf '  1) DNS-01 wildcard (%s + *.%s) через официальный lego [по умолчанию]\n' "$base_domain" "$base_domain"
    printf '  2) HTTP-01 через Caddy (отдельный сертификат на каждый поддомен, без DNS API-ключа)\n'

    if [[ "$outside_base" -eq 1 ]]; then
        log_warning "acme" "Часть заданных поддоменов относится к другому домену — wildcard *.${base_domain} их не покроет. Рекомендуется HTTP-01 (вариант 2)."
    fi

    local mode_choice=""
    while true; do
        printf '%bВаш выбор [1/2, по умолчанию 1]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r mode_choice || return 1
        mode_choice="${mode_choice:-1}"
        [[ "$mode_choice" == "1" || "$mode_choice" == "2" ]] && break
        printf '%bВведите 1 или 2.%b\n' "$UI_YELLOW" "$UI_RESET"
    done

    local acme_email=""
    while true; do
        printf '%bВведите email для ACME (Let'\''s Encrypt уведомления об истечении): %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r acme_email || return 1
        acme_email="${acme_email// /}"
        if [[ "$acme_email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
            break
        fi
        log_warning "acme" "Некорректный формат email."
    done

    if [[ "$mode_choice" == "2" ]]; then
        _acme_save_mode "http01" "$acme_email" ""
        log_success "acme" "Выбран режим HTTP-01 (автоматическое получение сертификатов выполнит Caddy на Этапе 5.2)."
        return 0
    fi

    # Режим DNS-01 wildcard через lego
    acme_install_lego || return 1

    printf '\nВыберите DNS-провайдера для DNS-01 (поддерживается 140+ провайдеров lego):\n'
    printf '  1) Cloudflare      (cloudflare -> CF_DNS_API_TOKEN)\n'
    printf '  2) Selectel v2     (selectelv2 -> SELECTELV2_USERNAME / PASSWORD / ACCOUNT_ID / PROJECT_ID)\n'
    printf '  3) Reg.ru          (regru -> REGRU_USERNAME / REGRU_PASSWORD)\n'
    printf '  4) Timeweb Cloud   (timewebcloud -> TIMEWEBCLOUD_AUTH_TOKEN)\n'
    printf '  5) Porkbun         (porkbun -> PORKBUN_API_KEY / PORKBUN_SECRET_API_KEY)\n'
    printf '  6) DigitalOcean    (digitalocean -> DO_AUTH_TOKEN)\n'
    printf '  7) Hetzner         (hetzner -> HETZNER_API_TOKEN)\n'
    printf '  8) deSEC           (desec -> DESEC_TOKEN)\n'
    printf '  9) Другой провайдер lego (ручной ввод кода и переменных окружения)\n'

    local p_choice="" provider="" env_vars=()
    while true; do
        printf '%bВыберите провайдера [1-9]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r p_choice || return 1
        case "$p_choice" in
            1) provider="cloudflare";   env_vars=("CF_DNS_API_TOKEN"); break ;;
            2) provider="selectelv2";   env_vars=("SELECTELV2_USERNAME" "SELECTELV2_PASSWORD" "SELECTELV2_ACCOUNT_ID" "SELECTELV2_PROJECT_ID"); break ;;
            3) provider="regru";        env_vars=("REGRU_USERNAME" "REGRU_PASSWORD"); break ;;
            4) provider="timewebcloud"; env_vars=("TIMEWEBCLOUD_AUTH_TOKEN"); break ;;
            5) provider="porkbun";      env_vars=("PORKBUN_API_KEY" "PORKBUN_SECRET_API_KEY"); break ;;
            6) provider="digitalocean"; env_vars=("DO_AUTH_TOKEN"); break ;;
            7) provider="hetzner";      env_vars=("HETZNER_API_TOKEN"); break ;;
            8) provider="desec";        env_vars=("DESEC_TOKEN"); break ;;
            9)
                printf '%bВведите официальный код DNS-провайдера lego (например, spaceweb, beget, ovh, route53): %b' "$UI_BOLD" "$UI_RESET"
                IFS= read -r provider || return 1
                provider="${provider,,}"
                if [[ ! "$provider" =~ ^[a-z0-9_-]{2,40}$ ]]; then
                    log_warning "acme" "Некорректный код провайдера."
                    continue
                fi
                printf '%bВведите имена переменных окружения через пробел (из документации go-acme.github.io/lego/dns/%s): %b' "$UI_BOLD" "$provider" "$UI_RESET"
                local raw_vars=""
                IFS= read -r raw_vars || return 1
                read -ra env_vars <<< "$raw_vars"
                (( ${#env_vars[@]} > 0 )) && break
                log_warning "acme" "Нужно указать хотя бы одну переменную окружения."
                ;;
            *) printf '%bВведите число от 1 до 9.%b\n' "$UI_YELLOW" "$UI_RESET" ;;
        esac
    done

    # Запись секретных API-токенов строго в /etc/omega-proxy/secrets/dns-api.env (0600 root:root)
    secrets_init_storage
    local reuse_env=0
    if [[ -s "$OMEGA_DNS_ENV_FILE" ]]; then
        log_info "acme" "Обнаружен сохранённый файл API-токена (${OMEGA_DNS_ENV_FILE})."
        if ui_confirm "Использовать уже сохранённый DNS API-токен?" "Y"; then
            reuse_env=1
        fi
    fi

    if [[ "$reuse_env" -eq 0 ]]; then
        local tmp_env var_name var_val
        tmp_env="$(mktemp "${OMEGA_SECRETS_DIR}/.dns-api.XXXXXX")"
        chmod 0600 "$tmp_env"
        chown root:root "$tmp_env"

        for var_name in "${env_vars[@]}"; do
            if [[ ! "$var_name" =~ ^[A-Z0-9_]+$ ]]; then
                rm -f "$tmp_env"
                log_error "acme" "Недопустимое имя переменной '${var_name}'."
                return 1
            fi
            printf '%bВведите значение %s (ввод скрыт): %b' "$UI_BOLD" "$var_name" "$UI_RESET"
            IFS= read -rs var_val || { rm -f "$tmp_env"; return 1; }
            printf '\n'
            printf '%s=%s\n' "$var_name" "$var_val" >> "$tmp_env"
            var_val=""
        done
        mv -f "$tmp_env" "$OMEGA_DNS_ENV_FILE"
        chmod 0600 "$OMEGA_DNS_ENV_FILE"
        chown root:root "$OMEGA_DNS_ENV_FILE"
    fi

    mkdir -p "$OMEGA_ACME_DIR"
    chmod 0700 "$OMEGA_ACME_DIR"
    chown root:root "$OMEGA_ACME_DIR"

    log_info "acme" "Выпуск wildcard-сертификата (${base_domain}, *.${base_domain}) через DNS-01 (${provider})..."
    if ! _acme_run_lego_with_env "$OMEGA_DNS_ENV_FILE" \
        run \
        --ipv4only \
        --accept-tos \
        --email "$acme_email" \
        --path "$OMEGA_ACME_DIR" \
        --cert.name "$base_domain" \
        --dns "$provider" \
        --dns.resolvers 1.1.1.1:53 \
        --dns.resolvers 8.8.8.8:53 \
        --domains "$base_domain" \
        --domains "*.${base_domain}"; then
        log_error_report \
            "Этап 5.1 — ACME DNS-01" \
            "Выпуск wildcard-сертификата через lego (${provider})" \
            "Ошибка проверки TXT-записи или неверный API-токен провайдера" \
            "Установлен бинарник lego; API-ключ сохранён в ${OMEGA_DNS_ENV_FILE}" \
            "Не требуется" \
            "Сертификат не выпущен" \
            "Проверьте права API-токена (Zone:DNS:Edit) и повторите запуск."
        return 1
    fi

    acme_deploy_wildcard_certs "$base_domain" || return 1
    _acme_install_renew_timer "$base_domain" "$acme_email" "$provider"
    _acme_save_mode "dns01" "$acme_email" "$provider"
    log_success "acme" "Wildcard TLS-сертификат для ${base_domain} и *.${base_domain} успешно выпущен и развёрнут."
}
