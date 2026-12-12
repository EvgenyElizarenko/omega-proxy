#!/usr/bin/env bash
# Omega_Proxy — Этап 8: Меню обслуживания, диагностики, смены темы/fingerprint, ротации ключей и управления бэкапами

_maint_check_tls_certs() {
    local cert_candidates=() cert_file subj end_date end_epoch now_epoch days_left
    if [[ -f "${OMEGA_CADDY_CERT_DIR}/fullchain.pem" ]]; then
        cert_candidates+=("${OMEGA_CADDY_CERT_DIR}/fullchain.pem")
    fi
    if [[ -d /var/lib/caddy/.local/share/caddy/certificates ]]; then
        local found_cert
        while IFS= read -r found_cert; do
            [[ -n "$found_cert" ]] && cert_candidates+=("$found_cert")
        done < <(find /var/lib/caddy/.local/share/caddy/certificates -type f -name '*.crt' 2>/dev/null | sort | head -n 8)
    fi

    if (( ${#cert_candidates[@]} == 0 )); then
        printf '  TLS-сертификаты: %bне найдены в стандартных каталогах%b\n' "$UI_YELLOW" "$UI_RESET"
        return 0
    fi

    now_epoch="$(date -u +%s)"
    for cert_file in "${cert_candidates[@]}"; do
        subj="$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/^subject=//' || true)"
        end_date="$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || true)"
        if [[ -n "$end_date" ]]; then
            end_epoch="$(date -u -d "$end_date" +%s 2>/dev/null || echo 0)"
            if (( end_epoch > 0 )); then
                days_left=$(( (end_epoch - now_epoch) / 86400 ))
                if (( days_left <= 14 )); then
                    printf '  %b[WARN]%b %s — истекает через %d дн. (%s)\n' "$UI_YELLOW" "$UI_RESET" "${subj:-$cert_file}" "$days_left" "$end_date"
                else
                    printf '  %b[OK]%b   %s — осталось %d дн. (%s)\n' "$UI_GREEN" "$UI_RESET" "${subj:-$cert_file}" "$days_left" "$end_date"
                fi
            else
                printf '  [INFO] %s — до %s\n' "${subj:-$cert_file}" "$end_date"
            fi
        fi
    done
}

# 1. Статус, диагностика и логи безопасности
_maint_status_and_audit() {
    ui_header "Статус и диагностика стека ${OMEGA_APP_NAME} v${OMEGA_VERSION}"

    local xray_bin caddy_bin telemt_bin
    xray_bin="${OMEGA_XRAY_BIN:-/usr/local/bin/xray}"
    caddy_bin="${OMEGA_CADDY_BIN:-/usr/local/bin/caddy}"
    telemt_bin="${OMEGA_TELEMT_BIN:-/usr/local/bin/telemt}"

    local v_caddy v_xray v_theme v_brand v_fp
    v_caddy="$("$caddy_bin" version 2>/dev/null | awk '{print $1}' || echo "n/a")"
    v_xray="$("$xray_bin" version 2>/dev/null | awk 'NR==1 {print $2}' || echo "n/a")"
    v_theme="$(jq -r '.theme // "n/a"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "n/a")"
    v_brand="$(jq -r '.brand // "n/a"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "n/a")"
    v_fp="$(secrets_get '.xray_client.fingerprint')"
    [[ -z "$v_fp" ]] && v_fp="firefox"

    printf '  Компоненты: Caddy %s | Xray %s | TeleMT: %s\n' \
        "$v_caddy" "$v_xray" "$( [[ -x "$telemt_bin" ]] && echo "установлен" || echo "нет" )"
    printf '  Оформление: тема=%s (%s) | клиентский uTLS fingerprint=%s\n' "$v_theme" "$v_brand" "$v_fp"
    ui_line

    printf '%bСлужбы systemd:%b\n' "$UI_BOLD" "$UI_RESET"
    local svcs=(caddy.service xray.service)
    protocols_is_enabled amneziawg && svcs+=(awg-quick@awg0.service)
    protocols_is_enabled telemt && svcs+=(telemt.service tproxy-server.service)
    protocols_is_enabled mieru && svcs+=(mita.service)
    protocols_is_enabled telemt_mtproto && svcs+=(telemt-mtproto.service)
    protocols_is_enabled trusttunnel && svcs+=(trusttunnel.service)
    svcs+=(omega-portal.service nftables.service fail2ban.service)
    local svc st
    for svc in "${svcs[@]}"; do
        st="$(systemctl is-active "$svc" 2>/dev/null || echo "inactive")"
        if [[ "$st" == "active" ]]; then
            printf '  %b[ACTIVE]%b   %s\n' "$UI_GREEN" "$UI_RESET" "$svc"
        else
            printf '  %b[%-8s]%b %s\n' "$UI_RED" "${st^^}" "$UI_RESET" "$svc"
        fi
    done

    ui_line
    printf '%bСокеты и локальный health-check:%b\n' "$UI_BOLD" "$UI_RESET"
    local x_sock p_sock tproxy_adm rdy
    x_sock="${OMEGA_XRAY_SOCK:-/run/xray/xhttp.sock}"
    p_sock="${OMEGA_PORTAL_SOCK:-/run/omega-portal/portal.sock}"
    tproxy_adm="${OMEGA_TPROXY_ADMIN:-127.0.0.1:8081}"

    if [[ -S "$x_sock" ]]; then
        printf '  %b[OK]%b   Xray UDS:   %s (%s)\n' "$UI_GREEN" "$UI_RESET" "$x_sock" "$(stat -c '%a %U:%G' "$x_sock" 2>/dev/null || true)"
    else
        printf '  %b[FAIL]%b Xray UDS:   %s отсутствует\n' "$UI_RED" "$UI_RESET" "$x_sock"
    fi
    if [[ -S "$p_sock" ]]; then
        printf '  %b[OK]%b   Portal UDS: %s (%s)\n' "$UI_GREEN" "$UI_RESET" "$p_sock" "$(stat -c '%a %U:%G' "$p_sock" 2>/dev/null || true)"
    else
        printf '  %b[FAIL]%b Portal UDS: %s отсутствует\n' "$UI_RED" "$UI_RESET" "$p_sock"
    fi
    if protocols_is_enabled telemt; then
        rdy="$(curl -4fsS --max-time 3 "http://${tproxy_adm}/readyz" 2>/dev/null || true)"
        if [[ -n "$rdy" ]]; then
            printf '  %b[OK]%b   tproxy /readyz: %s\n' "$UI_GREEN" "$UI_RESET" "$rdy"
        else
            printf '  %b[FAIL]%b tproxy /readyz не отвечает (%s)\n' "$UI_RED" "$UI_RESET" "$tproxy_adm"
        fi
    fi

    ui_line
    printf '%bTLS-сертификаты:%b\n' "$UI_BOLD" "$UI_RESET"
    _maint_check_tls_certs

    ui_line
    printf '%bFail2ban и последние события портала:%b\n' "$UI_BOLD" "$UI_RESET"
    if command -v fail2ban-client >/dev/null 2>&1; then
        local jails j banned
        jails="$(fail2ban-client status 2>/dev/null | awk -F':' '/Jail list/ {gsub(/[, \t]+/," ",$2); print $2}' || true)"
        for j in $jails; do
            banned="$(fail2ban-client status "$j" 2>/dev/null | awk -F':' '/Currently banned/ {gsub(/[ \t]/,"",$2); print $2}' || echo "?")"
            printf '  Джейл %-14s — заблокировано сейчас: %s\n' "$j" "$banned"
        done
    else
        printf '  fail2ban-client не найден.\n'
    fi

    local p_log="${OMEGA_PORTAL_LOG:-/var/log/omega-portal/auth.log}"
    if [[ -s "$p_log" ]]; then
        printf '  Последние события %s:\n' "$p_log"
        tail -n 8 "$p_log" 2>/dev/null | sed 's/^/    /' || true
    else
        printf '  Журнал %s пока пуст.\n' "$p_log"
    fi
}

# 2. Смена тематики всех 6 сайтов (с сохранением оформления Zensical)
_maint_change_theme() {
    local cur_theme cur_brand cur_accent
    cur_theme="$(jq -r '.theme // "неизвестно"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "неизвестно")"
    cur_brand="$(jq -r '.brand // "неизвестно"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "неизвестно")"
    cur_accent="$(jq -r '.accent // "-"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "-")"

    ui_header "Смена отраслевой тематики сайтов"
    printf '  Текущая тема: %b%s%b (%s, акцент %s)\n' "$UI_CYAN" "$cur_theme" "$UI_RESET" "$cur_brand" "$cur_accent"
    printf '  Единое оформление Zensical/Material и логика портала сохранятся;\n'
    printf '  бренд, SVG-эмблема, акцентный цвет и /policy.html синхронно обновятся на всех 6 доменах.\n'

    if ! ui_confirm "Сгенерировать и опубликовать новую тематику?" "Y"; then
        return 0
    fi

    if decoys_install_and_configure 1; then
        local new_theme new_brand new_accent
        new_theme="$(jq -r '.theme // "-"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "-")"
        new_brand="$(jq -r '.brand // "-"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "-")"
        new_accent="$(jq -r '.accent // "-"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "-")"
        log_success "maintenance" "Тематика обновлена: ${new_theme} (${new_brand}, акцент ${new_accent})."
    fi
}

# 3. Смена клиентского uTLS fingerprint без остановки Xray
_maint_change_fingerprint() {
    secrets_init_vault
    local cur_fp
    cur_fp="$(secrets_get '.xray_client.fingerprint')"
    [[ -z "$cur_fp" ]] && cur_fp="firefox"

    ui_header "Смена uTLS fingerprint для клиентских конфигураций Xray"
    printf '  Текущий fingerprint: %b%s%b\n\n' "$UI_CYAN" "$cur_fp" "$UI_RESET"
    printf '  %b1)%b firefox     (по умолчанию — Mozilla Firefox)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b2)%b chrome      (Google Chrome)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b3)%b safari      (Apple Safari)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b4)%b ios         (Apple iOS)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b5)%b android     (Android)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b6)%b edge        (Microsoft Edge)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b7)%b 360         (360 Browser)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b8)%b qq          (QQ Browser)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b9)%b random      (случайный актуальный браузер при запуске Xray)\n' "$UI_CYAN" "$UI_RESET"
    printf ' %b10)%b randomized  (уникальный случайный отпечаток TLS 1.3 + X25519)\n' "$UI_CYAN" "$UI_RESET"
    printf '  %b0)%b Отмена\n' "$UI_DIM" "$UI_RESET"

    local raw_choice="" clean_choice="" chosen_fp=""
    while true; do
        printf '%bВыберите новый fingerprint [0-10 или имя, Enter = firefox]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r raw_choice || return 1
        clean_choice="${raw_choice,,}"
        clean_choice="${clean_choice//[^a-z0-9]/}"
        [[ -z "$clean_choice" ]] && clean_choice="1"
        case "$clean_choice" in
            0)             return 0 ;;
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
                log_warning "maintenance" "Неверный выбор '${raw_choice}'. Укажите 0-10 или имя из списка."
                continue
                ;;
        esac
        break
    done

    if [[ "$chosen_fp" == "$cur_fp" ]]; then
        log_info "maintenance" "Выбран уже активный fingerprint (${cur_fp}) — изменения не требуются."
        return 0
    fi

    secrets_update_jq '.xray_client.fingerprint = $fp' --arg fp "$chosen_fp"
    state_update_jq 'if (.components.xray | type) == "object" then .components.xray.fingerprint = $fp else .xray_client.fingerprint = $fp end' --arg fp "$chosen_fp"
    if portal_install_and_configure; then
        log_success "maintenance" "Клиентский fingerprint изменён: ${cur_fp} -> ${chosen_fp}. Обновите подписку в HAPP/Karing."
    fi
}

# 4a. Смена логина, пароля, cookie_secret и токена подписки портала
_maint_rotate_portal_access() {
    secrets_init_vault
    local cur_u new_u new_p gen_p
    cur_u="$(secrets_get '.portal.user')"
    [[ -z "$cur_u" ]] && cur_u="admin"
    gen_p="$(secrets_gen_alnum 20)"

    ui_header "Ротация доступа портала и токена подписок"
    printf '  Текущий логин портала: %b%s%b\n' "$UI_CYAN" "$cur_u" "$UI_RESET"
    printf '  Будут обновлены: пароль (scrypt), ключ сессий (все активные входы сбросятся) и URL подписок.\n\n'

    printf '%bНовый логин [Enter = оставить %s]: %b' "$UI_BOLD" "$cur_u" "$UI_RESET"
    IFS= read -r new_u || return 1
    new_u="${new_u:-$cur_u}"
    if [[ ! "$new_u" =~ ^[A-Za-z0-9._-]{3,32}$ ]]; then
        log_warning "maintenance" "Недопустимые символы в логине — оставлен '${cur_u}'."
        new_u="$cur_u"
    fi

    printf '%bНовый пароль (от 10 символов; Enter = сгенерировать автоматически): %b' "$UI_BOLD" "$UI_RESET"
    IFS= read -rs new_p || return 1
    printf '\n'
    if [[ -z "$new_p" || ${#new_p} -lt 10 ]]; then
        [[ -n "$new_p" ]] && log_warning "maintenance" "Пароль короче 10 символов — сгенерирован криптостойкий пароль."
        new_p="$gen_p"
    fi

    if ! ui_confirm "Применить новые учётные данные и перевыпустить токен подписок?" "Y"; then
        return 0
    fi

    backup_create "pre-rotate-portal" >/dev/null || return 1
    secrets_ensure_portal "$new_u" "$new_p" --rotate || return 1
    if portal_install_and_configure; then
        local portal_d sub_tok
        portal_d="$(jq -r '.domains.roles.portal // empty' "$OMEGA_CONFIG_FILE")"
        sub_tok="$(secrets_get '.portal.sub_token')"
        printf '\n%bНовые данные доступа к порталу (сохраните, в лог не записываются):%b\n' "$UI_YELLOW" "$UI_RESET"
        printf '  Логин:        %s\n' "$new_u"
        printf '  Пароль:       %s\n' "$new_p"
        printf '  HAPP JSON:    https://%s/sub/happ/%s\n' "$portal_d" "$sub_tok"
        printf '  Karing Base64: https://%s/sub/%s\n' "$portal_d" "$sub_tok"
        log_success "maintenance" "Доступ портала и токен подписки обновлены; старые сессии и ссылки отозваны."
    fi
}

_maint_require_modules() {
    declare -F omega_require_files >/dev/null 2>&1 || return 0
    omega_require_files "$@"
}

# Вспомогательное пересоздание конфигов и синхронизация маршрутов Caddy + портала после ротации
_maint_apply_rotated_stack() {
    local need_caddy="$1" need_xray="$2" need_awg="$3" need_telemt="$4"
    local req_mods=("modules/portal.sh")

    if [[ "$need_caddy" -eq 1 ]]; then
        req_mods+=("modules/caddy.sh")
    fi
    if [[ "$need_xray" -eq 1 ]]; then
        req_mods+=("modules/xray.sh")
    fi
    if [[ "$need_awg" -eq 1 ]] && protocols_is_enabled amneziawg; then
        req_mods+=("modules/amneziawg.sh")
    fi
    if [[ "$need_telemt" -eq 1 || "$need_caddy" -eq 1 ]] && protocols_is_enabled telemt; then
        req_mods+=("modules/caddy.sh" "modules/telemt.sh")
    fi
    _maint_require_modules "${req_mods[@]}" || return 1

    if [[ "$need_caddy" -eq 1 ]]; then
        state_update_jq '.proxy.components.caddy = "rotating"'
        caddy_install_and_configure || return 1
    fi
    if [[ "$need_xray" -eq 1 ]]; then
        state_update_jq '.proxy.components.xray = "rotating"'
        xray_install_and_configure || return 1
    fi
    if [[ "$need_awg" -eq 1 ]] && protocols_is_enabled amneziawg; then
        state_update_jq '.proxy.components.amneziawg = "rotating"'
        amneziawg_install_and_configure || return 1
    fi
    if [[ "$need_telemt" -eq 1 || "$need_caddy" -eq 1 ]] && protocols_is_enabled telemt; then
        state_update_jq '.proxy.components.telemt = "rotating"'
        telemt_install_and_configure || return 1
    fi

    portal_install_and_configure || return 1
}

# 4. Подменю ротации секретов и ключей
_maint_rotate_menu() {
    local r_choice xray_bin awg_port
    xray_bin="${OMEGA_XRAY_BIN:-/usr/local/bin/xray}"

    while true; do
        ui_header "Ротация ключей и секретов"
        printf '  1. Портал авторизации (логин, пароль, сессии, токен подписки)\n'
        printf '  2. VLESS XHTTP + gRPC (UUID, XHTTP path, gRPC serviceName, ключи ML-KEM)\n'
        printf '  3. Hysteria 2 (auth + Salamander)\n'
        printf '  4. NaiveProxy (логин и пароль forwardproxy)\n'
        printf '  5. AmneziaWG 3.1 (ключи сервера/клиента, PSK, HeaderProtectionKey)\n'
        printf '  6. TeleMT (секрет, base_path, внутренний SOCKS5 Xray)\n'
        printf '  7. Mieru (логин и пароль Mieru)\n'
        printf '  8. Полная ротация ВСЕХ протоколов и токена портала\n'
        printf '  9. TeleMT MTProto (секрет ee, порт сохраняется)\n'
        printf '  10. TrustTunnel (логин, пароль, TLS auth key)\n'
        printf '  0. Назад\n'
        ui_line
        printf '%bВыберите раздел [0-10]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r r_choice || return 0

        case "$r_choice" in
            1)
                _maint_rotate_portal_access
                ui_pause
                ;;
            2)
                if ui_confirm "Ротировать ключи VLESS XHTTP + gRPC (потребуется обновить подписки клиентов)?" "N"; then
                    backup_create "pre-rotate-xhttp" >/dev/null || return 1
                    secrets_ensure_xhttp_path --rotate || return 1
                    secrets_ensure_grpc_service --rotate || return 1
                    secrets_ensure_xray_xhttp "$xray_bin" --rotate || return 1
                    _maint_apply_rotated_stack 1 1 0 0 && \
                        log_success "maintenance" "Ключи VLESS XHTTP + gRPC ротированы; проверьте обновление подписки в клиентах."
                fi
                ui_pause
                ;;
            3)
                if ui_confirm "Ротировать ключи Hysteria 2 (auth + Salamander)?" "N"; then
                    backup_create "pre-rotate-hysteria2" >/dev/null || return 1
                    secrets_ensure_hysteria --rotate || return 1
                    _maint_apply_rotated_stack 0 1 0 0 && \
                        log_success "maintenance" "Ключи Hysteria 2 ротированы и синхронизированы с порталом."
                fi
                ui_pause
                ;;
            4)
                if ! protocols_is_enabled naive; then
                    log_warning "maintenance" "Протокол NaiveProxy не установлен на этом сервере."
                elif ui_confirm "Ротировать учётные данные NaiveProxy?" "N"; then
                    backup_create "pre-rotate-naive" >/dev/null || return 1
                    secrets_ensure_naive --rotate || return 1
                    _maint_apply_rotated_stack 1 0 0 0 && \
                        log_success "maintenance" "Ключи NaiveProxy ротированы и синхронизированы с порталом."
                fi
                ui_pause
                ;;
            5)
                if ! protocols_is_enabled amneziawg; then
                    log_warning "maintenance" "Протокол AmneziaWG 3.1 не установлен на этом сервере."
                elif ui_confirm "Ротировать ключи AmneziaWG 3.1 (старый .conf и vpn:// перестанут работать)?" "N"; then
                    awg_port="$(secrets_get '.amneziawg.port')"
                    backup_create "pre-rotate-amneziawg" >/dev/null || return 1
                    secrets_ensure_amneziawg "$awg_port" --rotate || return 1
                    _portal_sanitize_awg_i1
                    _maint_apply_rotated_stack 0 0 1 0 && \
                        log_success "maintenance" "Ключи AmneziaWG 3.1 ротированы; скачайте новый ключ vpn:// или .conf на портале."
                fi
                ui_pause
                ;;
            6)
                if ! protocols_is_enabled telemt; then
                    log_warning "maintenance" "Протокол TeleMT не установлен на этом сервере."
                elif ui_confirm "Ротировать секрет TeleMT, путь Web Proxy и внутренний SOCKS5 Xray?" "N"; then
                    backup_create "pre-rotate-telemt" >/dev/null || return 1
                    secrets_ensure_telemt --rotate || return 1
                    secrets_ensure_xray_socks --rotate || return 1
                    _maint_apply_rotated_stack 0 1 0 1 && \
                        log_success "maintenance" "Ключи TeleMT и SOCKS5 ротированы; обновите ссылку tg://webproxy с портала."
                fi
                ui_pause
                ;;
            7)
                if ! protocols_is_enabled mieru; then
                    log_warning "maintenance" "Протокол Mieru не установлен на этом сервере."
                elif ui_confirm "Ротировать учётные данные Mieru (порты и egress сохранятся)?" "N"; then
                    backup_create "pre-rotate-mieru" >/dev/null || return 1
                    secrets_ensure_mieru --rotate || return 1
                    if mieru_install_and_configure && portal_install_and_configure; then
                        log_success "maintenance" "Ключи Mieru ротированы и синхронизированы с порталом и подпиской Karing."
                    fi
                fi
                ui_pause
                ;;
            8)
                if ui_confirm "Выполнить ПОЛНУЮ ротацию ключей всех установленных протоколов и токена подписок портала?" "N"; then
                    local cur_u cur_p
                    cur_u="$(secrets_get '.portal.user')"
                    cur_p="$(secrets_get '.portal.password')"
                    backup_create "pre-rotate-all" >/dev/null || return 1
                    protocols_is_enabled naive && { secrets_ensure_naive --rotate || return 1; }
                    secrets_ensure_xhttp_path --rotate || return 1
                    secrets_ensure_grpc_service --rotate || return 1
                    secrets_ensure_xray_xhttp "$xray_bin" --rotate || return 1
                    secrets_ensure_hysteria --rotate || return 1
                    secrets_ensure_xray_socks --rotate || return 1
                    if protocols_is_enabled amneziawg; then
                        awg_port="$(secrets_get '.amneziawg.port')"
                        secrets_ensure_amneziawg "$awg_port" --rotate || return 1
                        _portal_sanitize_awg_i1
                    fi
                    protocols_is_enabled telemt && { secrets_ensure_telemt --rotate || return 1; }
                    protocols_is_enabled mieru && { secrets_ensure_mieru --rotate || return 1; }
                    protocols_is_enabled telemt_mtproto && { secrets_ensure_telemt_mtproto --rotate || return 1; }
                    protocols_is_enabled trusttunnel && { secrets_ensure_trusttunnel --rotate || return 1; }
                    secrets_ensure_portal "$cur_u" "$cur_p" --rotate || return 1
                    if _maint_apply_rotated_stack 1 1 1 1 \
                        && { ! protocols_is_enabled mieru || mieru_install_and_configure; } \
                        && { ! protocols_is_enabled telemt_mtproto || telemt_mtproto_install_and_configure; } \
                        && { ! protocols_is_enabled trusttunnel || trusttunnel_install_and_configure --keep-port; } \
                        && { { ! protocols_is_enabled mieru && ! protocols_is_enabled telemt_mtproto && ! protocols_is_enabled trusttunnel; } || portal_install_and_configure; }; then
                        log_success "maintenance" "Полная ротация установленных протоколов и токена портала завершена (логин/пароль портала сохранены)."
                    fi
                fi
                ui_pause
                ;;
            9)
                if ! protocols_is_enabled telemt_mtproto && [[ ! -f "$OMEGA_TELEMT_MTPROTO_CONF" ]]; then
                    log_warning "maintenance" "TeleMT MTProto не установлен на этом сервере."
                elif ui_confirm "Ротировать секрет ee TeleMT MTProto (порт сохранится)?" "N"; then
                    telemt_mtproto_rotate_secret
                fi
                ui_pause
                ;;
            10)
                if ! protocols_is_enabled trusttunnel && [[ ! -f "$OMEGA_TRUSTTUNNEL_CONF" ]]; then
                    log_warning "maintenance" "TrustTunnel не установлен на этом сервере."
                elif ui_confirm "Ротировать учётные данные TrustTunnel (порт и домен сохранятся)?" "N"; then
                    trusttunnel_rotate_credentials
                fi
                ui_pause
                ;;
            0)
                return 0
                ;;
            *)
                log_warning "maintenance" "Введите число от 0 до 10."
                ;;
        esac
    done
}

# 5. Обновление geo-баз и бинарников
_maint_update_geodata() {
    log_info "maintenance" "Обновление geo-баз Xray (geoip.dat / geosite.dat)..."
    xray_download_geodata || return 1
    systemctl restart xray.service
    if systemctl is-active --quiet xray.service; then
        log_success "maintenance" "Geo-базы обновлены, xray.service активен."
    else
        log_error "maintenance" "Служба xray.service не перешла в состояние active после обновления geo-баз!"
        return 1
    fi
}

_maint_update_xray() {
    backup_create "pre-update-xray" >/dev/null || return 1
    xray_install_binary 1 || return 1
    systemctl restart xray.service
    if systemctl is-active --quiet xray.service; then
        local ver
        ver="$("${OMEGA_XRAY_BIN:-/usr/local/bin/xray}" version 2>/dev/null | awk 'NR==1 {print $2}' || echo "?")"
        log_success "maintenance" "Xray-core обновлён до ${ver}, служба активна."
    else
        log_error "maintenance" "xray.service не запустился после обновления бинарника!"
        return 1
    fi
}

_maint_update_telemt() {
    backup_create "pre-update-telemt" >/dev/null || return 1
    telemt_install_binary 1 || return 1
    tproxy_build_binary 1 || return 1

    systemctl restart telemt.service || true
    local wait_i telemt_up=0 ready=0 listen_out=""
    for (( wait_i = 1; wait_i <= 25; wait_i++ )); do
        listen_out="$(ss -H -tln 2>/dev/null || true)"
        if systemctl is-active --quiet telemt.service \
            && grep -Fq '127.0.0.1:2398' <<< "$listen_out"; then
            telemt_up=1
            break
        fi
        sleep 1
    done

    if [[ "$telemt_up" -eq 1 ]]; then
        systemctl restart tproxy-server.service || true
        for (( wait_i = 1; wait_i <= 15; wait_i++ )); do
            if systemctl is-active --quiet telemt.service \
                && systemctl is-active --quiet tproxy-server.service \
                && curl -4fsS --max-time 3 "http://${OMEGA_TPROXY_ADMIN:-127.0.0.1:8081}/readyz" >/dev/null 2>&1; then
                ready=1
                break
            fi
            sleep 1
        done
    fi

    if [[ "$ready" -eq 1 ]]; then
        log_success "maintenance" "TeleMT и tproxy-server обновлены и прошли /readyz."
        return 0
    fi

    log_error "maintenance" "Ошибка запуска telemt.service или tproxy-server.service после обновления!"
    journalctl -u telemt.service -u tproxy-server.service -n 20 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
    return 1
}

_maint_update_caddy() {
    backup_create "pre-update-caddy" >/dev/null || return 1
    caddy_build_binary 1 || return 1
    chown -R caddy:caddy /var/log/caddy
    systemctl restart caddy.service
    sleep 1
    if systemctl is-active --quiet caddy.service; then
        local ver
        ver="$("${OMEGA_CADDY_BIN:-/usr/local/bin/caddy}" version 2>/dev/null | awk '{print $1}' || echo "?")"
        log_success "maintenance" "Caddy + NaiveProxy пересобран (${ver}) и активен."
    else
        log_error "maintenance" "caddy.service не запустился после пересборки!"
        return 1
    fi
}

_maint_update_menu() {
    local u_choice
    while true; do
        ui_header "Обновление компонентов и geo-баз"
        printf '  1. Обновить geo-базы Xray (geoip.dat / geosite.dat)\n'
        printf '  2. Обновить Xray-core (SHA-256)\n'
        printf '  3. Обновить TeleMT и tproxy-server\n'
        printf '  4. Пересобрать Caddy + NaiveProxy (xcaddy + Go)\n'
        printf '  5. Обновить бинарник Mieru (mita, SHA-256)\n'
        printf '  6. Обновить ВСЁ последовательно\n'
        printf '  7. Обновить бинарник TeleMT MTProto (SHA-256, независимо от Web Proxy)\n'
        printf '  8. Обновить бинарник TrustTunnel (SHA-256)\n'
        printf '  0. Назад\n'
        ui_line
        printf '%bВыберите пункт [0-8]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r u_choice || return 0

        case "$u_choice" in
            1) _maint_require_modules "modules/xray.sh" && _maint_update_geodata; ui_pause ;;
            2) ui_confirm "Обновить бинарник Xray-core?" "Y" && _maint_require_modules "modules/xray.sh" && _maint_update_xray; ui_pause ;;
            3)
                if ! protocols_is_enabled telemt; then
                    log_warning "maintenance" "TeleMT не установлен на этом сервере."
                else
                    ui_confirm "Обновить TeleMT и пересобрать tproxy-server?" "Y" && _maint_require_modules "modules/caddy.sh" "modules/telemt.sh" && _maint_update_telemt
                fi
                ui_pause
                ;;
            4) ui_confirm "Пересобрать Caddy + NaiveProxy (занимает 2-4 минуты)?" "N" && _maint_require_modules "modules/caddy.sh" && _maint_update_caddy; ui_pause ;;
            5)
                if ! protocols_is_enabled mieru && [[ ! -x "$OMEGA_MIERU_BIN" ]]; then
                    log_warning "maintenance" "Mieru не установлен на этом сервере."
                else
                    ui_confirm "Обновить бинарник Mieru (mita)?" "Y" && _maint_require_modules "modules/mieru.sh" && mieru_update_binary
                fi
                ui_pause
                ;;
            6)
                if ui_confirm "Выполнить последовательное обновление всех установленных компонентов?" "N"; then
                    local upd_mods=("modules/xray.sh" "modules/caddy.sh")
                    if protocols_is_enabled telemt; then upd_mods+=("modules/telemt.sh"); fi
                    if protocols_is_enabled mieru; then upd_mods+=("modules/mieru.sh"); fi
                    if protocols_is_enabled telemt_mtproto; then upd_mods+=("modules/telemt_mtproto.sh"); fi
                    if protocols_is_enabled trusttunnel; then upd_mods+=("modules/trusttunnel.sh"); fi
                    if _maint_require_modules "${upd_mods[@]}"; then
                        _maint_update_geodata \
                            && _maint_update_xray \
                            && { ! protocols_is_enabled telemt || _maint_update_telemt; } \
                            && { ! protocols_is_enabled mieru || mieru_update_binary; } \
                            && { ! protocols_is_enabled telemt_mtproto || telemt_mtproto_update_binary; } \
                            && { ! protocols_is_enabled trusttunnel || trusttunnel_update; } \
                            && _maint_update_caddy
                    fi
                fi
                ui_pause
                ;;
            7)
                if ! protocols_is_enabled telemt_mtproto && [[ ! -x "$OMEGA_TELEMT_MTPROTO_BIN" ]]; then
                    log_warning "maintenance" "TeleMT MTProto не установлен на этом сервере."
                else
                    ui_confirm "Обновить изолированный бинарник TeleMT MTProto?" "Y" && _maint_require_modules "modules/telemt_mtproto.sh" && telemt_mtproto_update_binary
                fi
                ui_pause
                ;;
            8)
                if ! protocols_is_enabled trusttunnel && [[ ! -x "$OMEGA_TRUSTTUNNEL_BIN" ]]; then
                    log_warning "maintenance" "TrustTunnel не установлен на этом сервере."
                else
                    ui_confirm "Обновить бинарник TrustTunnel (с сохранением конфигов)?" "Y" && _maint_require_modules "modules/trusttunnel.sh" "modules/portal.sh" && trusttunnel_update
                fi
                ui_pause
                ;;
            0) return 0 ;;
            *) log_warning "maintenance" "Введите число от 0 до 8." ;;
        esac
    done
}

# 6. Резервные копии (age) и восстановление
_maint_backups_menu() {
    local b_choice bid svc
    while true; do
        ui_header "Резервные копии (age + SHA-256) и откат"
        printf '  1. Список резервных копий\n'
        printf '  2. Создать резервную копию сейчас\n'
        printf '  3. Проверить целостность резервной копии\n'
        printf '  4. Восстановить конфигурацию из резервной копии (откат)\n'
        printf '  0. Назад\n'
        ui_line
        printf '%bВыберите пункт [0-4]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r b_choice || return 0

        case "$b_choice" in
            1)
                backup_list
                ui_pause
                ;;
            2)
                local created_id
                created_id="$(backup_create "manual-maintenance")" || { ui_pause; continue; }
                log_success "maintenance" "Создана резервная копия: ${created_id}"
                ui_pause
                ;;
            3)
                backup_list
                printf '\n%bВведите ID резервной копии для проверки [Enter = отмена]: %b' "$UI_BOLD" "$UI_RESET"
                IFS= read -r bid || return 0
                [[ -n "$bid" ]] && backup_verify "$bid"
                ui_pause
                ;;
            4)
                backup_list
                printf '\n%bВведите ID резервной копии для полного восстановления [Enter = отмена]: %b' "$UI_BOLD" "$UI_RESET"
                IFS= read -r bid || return 0
                if [[ -z "$bid" ]]; then
                    continue
                fi
                if ! backup_verify "$bid"; then
                    ui_pause
                    continue
                fi
                if ui_confirm "Перезаписать текущие конфиги и секреты снимком '${bid}' и перезапустить службы?" "N"; then
                    backup_create "pre-manual-restore" >/dev/null || true
                    if backup_restore "$bid"; then
                        chown -R caddy:caddy /var/log/caddy 2>/dev/null || true
                        for svc in nftables.service fail2ban.service xray.service awg-quick@awg0.service telemt.service tproxy-server.service omega-portal.service caddy.service; do
                            systemctl restart "$svc" 2>/dev/null || log_warning "maintenance" "Не удалось перезапустить ${svc}"
                        done
                        log_success "maintenance" "Восстановление из '${bid}' и перезапуск служб завершены."
                    fi
                fi
                ui_pause
                ;;
            0)
                return 0
                ;;
            *)
                log_warning "maintenance" "Введите число от 0 до 4."
                ;;
        esac
    done
}

# 7. Сводка доступов и URL администратора (пароль скрыт до явного подтверждения)
_maint_show_access_summary() {
    local base_d portal_d xhttp_d hy2_d naive_d telemt_d
    base_d="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    portal_d="$(jq -r '.domains.roles.portal // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    xhttp_d="$(jq -r '.domains.roles.xhttp // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    hy2_d="$(jq -r '.domains.roles.hysteria // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    naive_d="$(jq -r '.domains.roles.naive // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    telemt_d="$(jq -r '.domains.roles.telemt // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"

    local p_user sub_tok awg_port xhttp_fp theme_name brand_name
    p_user="$(secrets_get '.portal.user')"
    sub_tok="$(secrets_get '.portal.sub_token')"
    awg_port="$(secrets_get '.amneziawg.port')"
    xhttp_fp="$(secrets_get '.xray_client.fingerprint')"
    [[ -z "$xhttp_fp" ]] && xhttp_fp="firefox"
    theme_name="$(jq -r '.theme // "-"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "-")"
    brand_name="$(jq -r '.brand // "-"' "${OMEGA_WWW_DIR}/theme.json" 2>/dev/null || echo "-")"

    ui_header "Сводка доступов ${OMEGA_APP_NAME}"
    printf '  Портал авторизации: https://%s/\n' "$base_d"
    printf '  Панель конфигов:    https://%s/\n' "$portal_d"
    printf '  Логин портала:      %s\n' "${p_user:--}"
    printf '  Тематика / uTLS FP: %s (%s) / %s\n' "$theme_name" "$brand_name" "$xhttp_fp"
    ui_line
    printf '  VLESS XHTTP домен:  %s (443/TCP, mode=stream-up, без flow)\n' "$xhttp_d"
    printf '  Hysteria 2 домен:   %s (443/UDP, Salamander)\n' "$hy2_d"
    if protocols_is_enabled naive; then
        printf '  NaiveProxy домен:   %s (443/TCP, forwardproxy)\n' "$naive_d"
    else
        printf '  NaiveProxy:         [отключён]\n'
    fi
    if protocols_is_enabled telemt; then
        printf '  TeleMT Web домен:   %s (443/TCP)\n' "$telemt_d"
    else
        printf '  TeleMT Web Proxy:   [отключён]\n'
    fi
    if protocols_is_enabled amneziawg; then
        printf '  AmneziaWG 3.1 порт: %s/UDP (MTU 1280)\n' "${awg_port:--}"
    else
        printf '  AmneziaWG 3.1:      [отключён]\n'
    fi
    if protocols_is_enabled mieru; then
        local m_tr m_tcp m_udp m_eg
        m_tr="$(secrets_get '.mieru.transport')"
        m_tcp="$(secrets_get '.mieru.tcp_port_range')"
        [[ -z "$m_tcp" || "$m_tcp" == "null" ]] && m_tcp="$(secrets_get '.mieru.tcp_port')"
        m_udp="$(secrets_get '.mieru.udp_port_range')"
        [[ -z "$m_udp" || "$m_udp" == "null" ]] && m_udp="$(secrets_get '.mieru.udp_port')"
        m_eg="$(secrets_get '.mieru.egress_mode')"
        [[ "$m_tcp" == "null" ]] && m_tcp=""
        [[ "$m_udp" == "null" ]] && m_udp=""
        printf '  Mieru (%s):         TCP=%s, UDP=%s (egress: %s)\n' "${m_tr:--}" "${m_tcp:-нет}" "${m_udp:-нет}" "${m_eg:-direct}"
    else
        printf '  Mieru:              [отключён]\n'
    fi
    if protocols_is_enabled telemt_mtproto; then
        local mt_p mt_sni
        mt_p="$(secrets_get '.telemt_mtproto.port')"
        mt_sni="$(jq -r '.domains.roles.telemt // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
        [[ "$mt_p" == "null" ]] && mt_p="-"
        printf '  TeleMT MTProto:     порт %s/TCP (Fake-TLS ee, SNI: %s)\n' "$mt_p" "$mt_sni"
    else
        printf '  TeleMT MTProto:     [отключён]\n'
    fi
    if protocols_is_enabled trusttunnel; then
        local tt_p tt_h
        tt_p="$(secrets_get '.trusttunnel.port')"
        tt_h="$(secrets_get '.trusttunnel.hostname')"
        [[ "$tt_p" == "null" || -z "$tt_p" ]] && tt_p="-"
        [[ "$tt_h" == "null" || -z "$tt_h" ]] && tt_h="-"
        printf '  TrustTunnel:        порт %s/TCP+UDP (HTTP/3+HTTP/2, SNI: %s)\n' "$tt_p" "$tt_h"
    else
        printf '  TrustTunnel:        [отключён]\n'
    fi
    ui_line
    if [[ -n "$sub_tok" && "$portal_d" != "-" ]]; then
        printf '  HAPP JSON URL:      https://%s/sub/happ/%s\n' "$portal_d" "$sub_tok"
        printf '  Karing Base64 URL:  https://%s/sub/%s\n' "$portal_d" "$sub_tok"
    fi

    if ui_confirm "Показать пароль портала на экране (в лог не записывается)?" "N"; then
        local p_pass
        p_pass="$(secrets_get '.portal.password')"
        printf '  %bПароль портала:%b     %s\n' "$UI_YELLOW" "$UI_RESET" "${p_pass:--}"
    fi
}

# Главный цикл меню обслуживания (Пункт 3)
maintenance_menu_run() {
    local m_choice
    while true; do
        ui_header "${OMEGA_APP_NAME} v${OMEGA_VERSION} — Обслуживание и обновление"
        printf '  1. Статус, диагностика стека, TLS и логи Fail2ban\n'
        printf '  2. Сменить тематику сайтов (все 6 доменов)\n'
        printf '  3. Сменить клиентский uTLS fingerprint (Xray)\n'
        printf '  4. Ротация пароля портала, токена подписок и ключей протоколов\n'
        printf '  5. Обновить geo-базы и бинарники (Xray, TeleMT, tproxy, Caddy)\n'
        printf '  6. Резервные копии (age) и откат конфигурации\n'
        printf '  7. Сводка доступов, доменов и URL подписок\n'
        printf '  8. Управление Mieru (установка, служба, обновление, удаление)\n'
        printf '  9. Управление TeleMT MTProto (установка, служба, обновление, удаление)\n'
        printf '  10. Управление TrustTunnel (установка, служба, обновление, удаление)\n'
        printf '  0. Вернуться в главное меню\n'
        ui_line
        printf '%bВыберите раздел [0-10]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r m_choice || return 0

        case "$m_choice" in
            1) _maint_status_and_audit; ui_pause ;;
            2) _maint_require_modules "modules/decoys.sh" && _maint_change_theme; ui_pause ;;
            3) _maint_require_modules "modules/portal.sh" && _maint_change_fingerprint; ui_pause ;;
            4)
                local rot_mods=("modules/caddy.sh" "modules/xray.sh" "modules/portal.sh")
                if protocols_is_enabled amneziawg; then rot_mods+=("modules/amneziawg.sh"); fi
                if protocols_is_enabled telemt; then rot_mods+=("modules/telemt.sh"); fi
                if protocols_is_enabled mieru || [[ -x "${OMEGA_MIERU_BIN:-/usr/local/bin/mita}" ]]; then
                    rot_mods+=("modules/mieru.sh")
                fi
                if protocols_is_enabled telemt_mtproto || [[ -f "${OMEGA_TELEMT_MTPROTO_CONF:-/etc/telemt-mtproto/config.toml}" ]]; then
                    rot_mods+=("modules/telemt_mtproto.sh")
                fi
                if protocols_is_enabled trusttunnel || [[ -f "${OMEGA_TRUSTTUNNEL_CONF:-/etc/trusttunnel/vpn.toml}" ]]; then
                    rot_mods+=("modules/trusttunnel.sh")
                fi
                if _maint_require_modules "${rot_mods[@]}"; then
                    _maint_rotate_menu
                else
                    ui_pause
                fi
                ;;
            5) _maint_update_menu ;;
            6) _maint_backups_menu ;;
            7) _maint_show_access_summary; ui_pause ;;
            8)
                if _maint_require_modules "modules/mieru.sh" "modules/portal.sh"; then
                    mieru_menu_run
                else
                    ui_pause
                fi
                ;;
            9)
                if _maint_require_modules "modules/telemt_mtproto.sh" "modules/portal.sh"; then
                    telemt_mtproto_menu_run
                else
                    ui_pause
                fi
                ;;
            10)
                if _maint_require_modules "modules/trusttunnel.sh" "modules/portal.sh"; then
                    trusttunnel_menu_run
                else
                    ui_pause
                fi
                ;;
            0) return 0 ;;
            *) log_warning "maintenance" "Некорректный выбор. Введите число от 0 до 10." ;;
        esac
    done
}
