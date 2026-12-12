#!/usr/bin/env bash
# Omega_Proxy — Этап 10: Смена IP-адреса сервера и/или домена без переустановки

_migrate_validate_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local o1 o2 o3 o4
    IFS='.' read -r o1 o2 o3 o4 <<< "$ip"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 )) || return 1
    return 0
}

_migrate_detect_ip() {
    local ip=""
    if declare -F _portal_detect_public_ipv4 >/dev/null 2>&1; then
        ip="$(_portal_detect_public_ipv4 2>/dev/null || true)"
    fi
    if [[ -z "$ip" ]]; then
        ip="$(curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    fi
    if [[ -z "$ip" ]]; then
        ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
    fi
    printf '%s' "$ip"
}

_migrate_clean_dir_contents() {
    local target_dir="$1"
    [[ -d "$target_dir" ]] || return 0
    find "$target_dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

_migrate_get_config_domains() {
    [[ -f "$OMEGA_CONFIG_FILE" ]] || return 0
    jq -r '[.domains.base, .domains.roles.xhttp, .domains.roles.naive, .domains.roles.telemt, .domains.roles.hysteria, .domains.roles.portal] | map(select(. != null and . != "")) | .[]' "$OMEGA_CONFIG_FILE" 2>/dev/null || true
}

_migrate_restart_all_services() {
    local awg_unit="awg-quick@${OMEGA_AWG_IFACE:-awg0}.service"
    local svc
    chown -R caddy:caddy /var/log/caddy 2>/dev/null || true
    for svc in nftables.service fail2ban.service xray.service "$awg_unit" telemt.service tproxy-server.service omega-portal.service caddy.service; do
        systemctl restart "$svc" 2>/dev/null \vert{}\vert{} log_warning "migrate" "Не удалось перезапустить ${svc}."
    done
    if protocols_is_enabled mieru && systemctl is-enabled --quiet mita.service 2>/dev/null; then
        systemctl restart mita.service 2>/dev/null || log_warning "migrate" "Не удалось перезапустить mita.service."
    fi
    if protocols_is_enabled telemt_mtproto && systemctl is-enabled --quiet telemt-mtproto.service 2>/dev/null; then
        systemctl restart telemt-mtproto.service 2>/dev/null || log_warning "migrate" "Не удалось перезапустить telemt-mtproto.service."
    fi
    if protocols_is_enabled trusttunnel && systemctl is-enabled --quiet trusttunnel.service 2>/dev/null; then
        systemctl restart trusttunnel.service 2>/dev/null || log_warning "migrate" "Не удалось перезапустить trusttunnel.service."
    fi
}

_migrate_offer_rollback() {
    local bak_id="$1"
    local failed_stage="$2"

    log_error "migrate" "Сбой миграции на этапе '${failed_stage}'."
    log_warning "migrate" "Доступна резервная копия состояния до миграции: ${bak_id}"
    if ui_confirm "Восстановить рабочую конфигурацию из снимка '${bak_id}' прямо сейчас?" "Y"; then
        if backup_restore "$bak_id"; then
            _migrate_restart_all_services
            log_success "migrate" "Откат на снимок '${bak_id}' выполнен."
        else
            log_error "migrate" "Откат не удался. Восстановите снимок вручную через Пункт 3 -> 6 -> 4 (ID: ${bak_id})."
        fi
    fi
}

_migrate_check_dns_records() {
    local expected_ip="$1"
    local domains=() dom resolved="" mismatches=0

    mapfile -t domains < <(_migrate_get_config_domains)
    if (( ${#domains[@]} == 0 )); then
        log_warning "migrate" "В ${OMEGA_CONFIG_FILE} не найдены домены для проверки DNS."
        return 0
    fi

    log_info "migrate" "Проверка A-записей DNS для всех ${#domains[@]} доменов (ожидается ${expected_ip})..."
    for dom in "${domains[@]}"; do
        resolved=""
        if command -v dig >/dev/null 2>&1; then
            resolved="$(dig +short A "$dom" @1.1.1.1 2>/dev/null \vert{} grep -E '^[0-9.]+$' | head -n 1 || true)"
        fi
        if [[ -z "$resolved" ]]; then
            resolved="$(getent ahostsv4 "$dom" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
        fi

        if [[ "$resolved" == "$expected_ip" ]]; then
            printf '  %b[OK]%b   %-38s -> %s\n' "$UI_GREEN" "$UI_RESET" "$dom" "$resolved"
        else
            printf '  %b[WARN]%b %-38s -> %s (ожидается %s)\n' "$UI_YELLOW" "$UI_RESET" "$dom" "${resolved:-нет записи}" "$expected_ip"
            mismatches=$((mismatches + 1))
        fi
    done

    if (( mismatches > 0 )); then
        log_warning "migrate" "Обнаружены несовпадения DNS (${mismatches} из ${#domains[@]}). Обновите A-записи до продолжения."
        ui_confirm "Продолжить миграцию несмотря на несовпадения DNS?" "N" || return 1
    else
        log_success "migrate" "Все ${#domains[@]} A-записей указывают на ${expected_ip}."
    fi
    return 0
}

_migrate_update_config_ip() {
    local new_ip="$1"
    local now_iso tmp_cfg
    now_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp_cfg="$(mktemp "${OMEGA_ETC_DIR}/config.json.XXXXXX")"
    chmod 0640 "$tmp_cfg"
    if ! jq --arg ip "$new_ip" --arg ts "$now_iso" '.server_ipv4 = $ip \vert{} .updated_at =$ts' "$OMEGA_CONFIG_FILE" > "$tmp_cfg"; then
        rm -f "$tmp_cfg"
        log_error "migrate" "Не удалось обновить server_ipv4 в ${OMEGA_CONFIG_FILE}."
        return 1
    fi
    chown root:root "$tmp_cfg"
    mv -f "$tmp_cfg" "$OMEGA_CONFIG_FILE"
    log_success "migrate" "Обновлён server_ipv4=${new_ip} в ${OMEGA_CONFIG_FILE}."
}

_migrate_cleanup_old_www() {
    local old_d new_d keep
    local new_domains=()
    mapfile -t new_domains < <(_migrate_get_config_domains)

    for old_d in "$@"; do
        [[ -n "$old_d" && "$old_d" != "/" && "$old_d" != "." && "$old_d" != ".." && "$old_d" != *"/"* ]] || continue
        keep=0
        for new_d in "${new_domains[@]}"; do
            if [[ "$old_d" == "$new_d" ]]; then
                keep=1
                break
            fi
        done
        if [[ "$keep" -eq 0 && -d "${OMEGA_WWW_DIR}/${old_d}" ]]; then
            rm -rf "${OMEGA_WWW_DIR:?}/${old_d}"
            log_info "migrate" "Удалён каталог устаревшего домена: ${OMEGA_WWW_DIR}/${old_d}"
        fi
    done
}

_migrate_wait_telemt_ready() {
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

    [[ "$ready" -eq 1 ]]
}

# Режим 1: Смена IP-адреса сервера (домены, TLS и секреты сохраняются)
_migrate_mode_ip() {
    local old_ip det_ip new_ip="" bak_id
    old_ip="$(jq -r '.server_ipv4 // "не задан"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "не задан")"
    det_ip="$(_migrate_detect_ip)"

    ui_print_plan "Режим 1 — Смена IP-адреса сервера без переустановки" \
        "Проверка нового внешнего IPv4 и A-записей DNS для всех 6 доменов" \
        "Создание контрольной шифрованной резервной копии (age + SHA-256)" \
        "Обновление server_ipv4 в config.json и актуализация NAT/MSS правил AmneziaWG 3.1" \
        "Пересборка portal.json (новый Endpoint для AmneziaWG .conf и vpn://) и перезапуск TeleMT/tproxy"

    printf '  IPv4 в config.json:    %b%s%b\n' "$UI_CYAN" "$old_ip" "$UI_RESET"
    printf '  Обнаруженный IPv4 ОС:  %b%s%b\n\n' "$UI_GREEN" "${det_ip:-не определён}" "$UI_RESET"

    while true; do
        printf '%bУкажите новый внешний IPv4 [Enter = %s, 0 = отмена]: %b' "$UI_BOLD" "${det_ip:-отмена}" "$UI_RESET"
        IFS= read -r new_ip || return 0
        [[ "$new_ip" == "0" ]] && return 0
        [[ -z "$new_ip" ]] && new_ip="$det_ip"
        if [[ -z "$new_ip" ]]; then
            return 0
        fi
        if _migrate_validate_ipv4 "$new_ip"; then
            break
        fi
        log_warning "migrate" "Некорректный формат IPv4: '${new_ip}'."
    done

    if [[ -n "$det_ip" && "$new_ip" != "$det_ip" ]]; then
        log_warning "migrate" "Введённый IPv4 (${new_ip}) отличается от текущего внешнего IPv4 сервера (${det_ip})."
        log_warning "migrate" "Портал генерирует Endpoint AmneziaWG по фактическому внешнему IPv4 сервера."
    fi

    _migrate_check_dns_records "$new_ip" || return 0

    if ! ui_confirm "Применить смену IPv4 (${old_ip} ->${new_ip})?" "Y"; then
        return 0
    fi

    bak_id="$(backup_create "pre-migrate-ip")" || return 1

    if ! _migrate_update_config_ip "$new_ip"; then
        _migrate_offer_rollback "$bak_id" "Обновление config.json"
        return 1
    fi

    if protocols_is_enabled amneziawg; then
        if ! amneziawg_install_and_configure; then
            _migrate_offer_rollback "$bak_id" "AmneziaWG 3.1 (NAT/MSS)"
            return 1
        fi
    fi

    if protocols_is_enabled telemt; then
        if ! _migrate_wait_telemt_ready; then
            _migrate_offer_rollback "$bak_id" "Перезапуск TeleMT и tproxy-server"
            return 1
        fi
    fi

    if ! portal_install_and_configure; then
        _migrate_offer_rollback "$bak_id" "Портал (обновление Endpoint AmneziaWG)"
        return 1
    fi

    log_success "migrate" "Смена IP-адреса завершена (${old_ip} ->${new_ip}). Обновите конфиг AmneziaWG (vpn:// или .conf) на клиентах."
}

# Режим 2: Смена домена и/или поддоменов (IPv4 и все секреты сохраняются)
_migrate_mode_domain() {
    local old_base bak_id new_base new_portal
    local old_domains=()
    old_base="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    mapfile -t old_domains < <(_migrate_get_config_domains)

    ui_print_plan "Режим 2 — Смена домена и/или поддоменов без переустановки" \
        "Создание контрольной шифрованной резервной копии (age + SHA-256)" \
        "Сохранение всех секретов (UUID, ML-KEM, Hysteria 2, Naive, AmneziaWG, TeleMT, пароль и токен портала)" \
        "Настройка нового домена/поддоменов и выпуск новых сертификатов ACME TLS" \
        "Пересборка конфигов Caddy, Xray, TeleMT, сайтов (очистка старых доменов) и портала"

    printf '  Текущий базовый домен: %b%s%b\n\n' "$UI_CYAN" "$old_base" "$UI_RESET"
    if ! ui_confirm "Приступить к смене домена / поддоменов?" "N"; then
        return 0
    fi

    bak_id="$(backup_create "pre-migrate-domain")" || return 1

    if ! domains_configure_interactive; then
        _migrate_offer_rollback "$bak_id" "Настройка новых доменов"
        return 1
    fi

    # Очистка старых сертификатов перед выпуском на новый домен (откат защищён снимком bak_id)
    _migrate_clean_dir_contents "$OMEGA_CADDY_CERT_DIR"
    _migrate_clean_dir_contents "$OMEGA_XRAY_CERT_DIR"
    _migrate_clean_dir_contents "/var/lib/caddy/.local/share/caddy/certificates"

    if ! acme_configure_interactive; then
        _migrate_offer_rollback "$bak_id" "Выпуск новых сертификатов ACME TLS"
        return 1
    fi

    if ! caddy_install_and_configure; then
        _migrate_offer_rollback "$bak_id" "Caddy + NaiveProxy"
        return 1
    fi
    if ! xray_install_and_configure; then
        _migrate_offer_rollback "$bak_id" "Xray (сертификаты и Hysteria 2 SNI)"
        return 1
    fi
    if protocols_is_enabled telemt; then
        if ! telemt_install_and_configure; then
            _migrate_offer_rollback "$bak_id" "TeleMT (tls_domain) и tproxy-server"
            return 1
        fi
    fi
    if protocols_is_enabled telemt_mtproto; then
        if ! telemt_mtproto_install_and_configure; then
            _migrate_offer_rollback "$bak_id" "TeleMT MTProto (Self-SNI-Steal)"
            return 1
        fi
    fi
    if protocols_is_enabled trusttunnel; then
        if ! trusttunnel_install_and_configure --keep-port; then
            _migrate_offer_rollback "$bak_id" "TrustTunnel (TLS/SNI)"
            return 1
        fi
    fi
    if ! decoys_install_and_configure 1; then
        _migrate_offer_rollback "$bak_id" "Публикация сайтов на новых доменах"
        return 1
    fi

    _migrate_cleanup_old_www "${old_domains[@]}"

    if ! portal_install_and_configure; then
        _migrate_offer_rollback "$bak_id" "Портал авторизации и конфигов"
        return 1
    fi

    new_base="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    new_portal="$(jq -r '.domains.roles.portal // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    log_success "migrate" "Домен успешно обновлён: ${old_base} -> ${new_base} (панель: https://${new_portal}/)."
    log_info "migrate" "Все ключи и AmneziaWG сохранены. Обновите ссылки подписок HAPP/Karing и tg://webproxy на клиентах."
}

# Режим 3: Одновременная смена IP-адреса и домена (бинарники и секреты сохраняются)
_migrate_mode_ip_and_domain() {
    local old_ip old_base det_ip new_ip="" bak_id new_base new_portal
    local old_domains=()
    old_ip="$(jq -r '.server_ipv4 // "не задан"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "не задан")"
    old_base="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    det_ip="$(_migrate_detect_ip)"
    mapfile -t old_domains < <(_migrate_get_config_domains)

    ui_print_plan "Режим 3 — Одновременная смена IP-адреса и домена без переустановки" \
        "Создание контрольной шифрованной резервной копии (age + SHA-256)" \
        "Сохранение бинарников, периметра Этапа 1 и всех секретов в secrets.json" \
        "Обновление server_ipv4, настройка новых доменов и выпуск свежих ACME TLS сертификатов" \
        "Пересборка всех 5 стеков (Caddy, Xray, AmneziaWG, TeleMT, сайты) и портала"

    printf '  Текущие настройки: IPv4=%b%s%b | Домен=%b%s%b\n' "$UI_CYAN" "$old_ip" "$UI_RESET" "$UI_CYAN" "$old_base" "$UI_RESET"
    printf '  Обнаруженный IPv4: %b%s%b\n\n' "$UI_GREEN" "${det_ip:-не определён}" "$UI_RESET"

    while true; do
        printf '%bУкажите новый внешний IPv4 [Enter = %s, 0 = отмена]: %b' "$UI_BOLD" "${det_ip:-отмена}" "$UI_RESET"
        IFS= read -r new_ip || return 0
        [[ "$new_ip" == "0" ]] && return 0
        [[ -z "$new_ip" ]] && new_ip="$det_ip"
        [[ -z "$new_ip" ]] && return 0
        if _migrate_validate_ipv4 "$new_ip"; then
            break
        fi
        log_warning "migrate" "Некорректный формат IPv4: '${new_ip}'."
    done

    if ! ui_confirm "Приступить к одновременной смене IPv4 (${new_ip}) и домена?" "N"; then
        return 0
    fi

    bak_id="$(backup_create "pre-migrate-ip-domain")" || return 1

    if ! domains_configure_interactive; then
        _migrate_offer_rollback "$bak_id" "Настройка новых доменов"
        return 1
    fi

    if ! _migrate_update_config_ip "$new_ip"; then
        _migrate_offer_rollback "$bak_id" "Фиксация нового IPv4 в config.json"
        return 1
    fi

    _migrate_clean_dir_contents "$OMEGA_CADDY_CERT_DIR"
    _migrate_clean_dir_contents "$OMEGA_XRAY_CERT_DIR"
    _migrate_clean_dir_contents "/var/lib/caddy/.local/share/caddy/certificates"

    if ! acme_configure_interactive; then
        _migrate_offer_rollback "$bak_id" "Выпуск новых сертификатов ACME TLS"
        return 1
    fi

    if ! caddy_install_and_configure; then
        _migrate_offer_rollback "$bak_id" "Caddy + NaiveProxy"
        return 1
    fi
    if ! xray_install_and_configure; then
        _migrate_offer_rollback "$bak_id" "Xray (VLESS XHTTP + Hysteria 2)"
        return 1
    fi
    if protocols_is_enabled amneziawg; then
        if ! amneziawg_install_and_configure; then
            _migrate_offer_rollback "$bak_id" "AmneziaWG 3.1 (NAT/MSS)"
            return 1
        fi
    fi
    if protocols_is_enabled telemt; then
        if ! telemt_install_and_configure; then
            _migrate_offer_rollback "$bak_id" "TeleMT + tproxy-server"
            return 1
        fi
    fi
    if protocols_is_enabled telemt_mtproto; then
        if ! telemt_mtproto_install_and_configure; then
            _migrate_offer_rollback "$bak_id" "TeleMT MTProto (Self-SNI-Steal)"
            return 1
        fi
    fi
    if protocols_is_enabled trusttunnel; then
        if ! trusttunnel_install_and_configure --keep-port; then
            _migrate_offer_rollback "$bak_id" "TrustTunnel (TLS/SNI)"
            return 1
        fi
    fi
    if ! decoys_install_and_configure 1; then
        _migrate_offer_rollback "$bak_id" "Публикация сайтов на новых доменах"
        return 1
    fi

    _migrate_cleanup_old_www "${old_domains[@]}"

    if ! portal_install_and_configure; then
        _migrate_offer_rollback "$bak_id" "Портал авторизации и конфигов"
        return 1
    fi

    new_base="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    new_portal="$(jq -r '.domains.roles.portal // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    log_success "migrate" "Миграция IP и домена завершена: ${old_ip} -> ${new_ip},${old_base} -> ${new_base} (панель: https://${new_portal}/)."
    log_info "migrate" "Выдайте клиентам обновлённые подписки HAPP/Karing, ключ AmneziaWG и ссылку tg://webproxy."
}

_migrate_require_modules() {
    declare -F omega_require_files >/dev/null 2>&1 || return 0
    omega_require_files "$@"
}

# Главный цикл меню смены IP и/или домена (Пункт 5)
migrate_menu_run() {
    local m_choice cur_ip cur_base
    while true; do
        cur_ip="$(jq -r '.server_ipv4 // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
        cur_base="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"

        ui_header "${OMEGA_APP_NAME} v${OMEGA_VERSION} — Смена IP и/или домена"
        printf '  Текущий IPv4: %b%s%b | Текущий домен: %b%s%b\n' "$UI_CYAN" "$cur_ip" "$UI_RESET" "$UI_CYAN" "$cur_base" "$UI_RESET"
        printf '  Бинарники, периметр Этапа 1 и ключи протоколов (secrets.json) сохраняются.\n'
        ui_line
        printf '  1. Сменить только IP-адрес сервера     (обновляет DNS-проверку, AWG NAT и Endpoint)\n'
        printf '  2. Сменить только домен / поддомены    (новые ACME TLS, Caddy, Xray, TeleMT, сайты, портал)\n'
        printf '  3. Сменить IP-адрес и домен вместе     (полная миграция реквизитов)\n'
        printf '  0. Вернуться в главное меню\n'
        ui_line
        printf '%bВыберите режим [0-3]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r m_choice || return 0

        case "$m_choice" in
            1)
                local ip_mods=("modules/portal.sh")
                if protocols_is_enabled amneziawg; then ip_mods+=("modules/amneziawg.sh"); fi
                _migrate_require_modules "${ip_mods[@]}" && _migrate_mode_ip
                ui_pause
                ;;
            2)
                local dom_mods=("modules/caddy.sh" "modules/xray.sh" "modules/decoys.sh" "modules/portal.sh")
                if protocols_is_enabled telemt; then dom_mods+=("modules/telemt.sh"); fi
                if protocols_is_enabled telemt_mtproto; then dom_mods+=("modules/telemt_mtproto.sh"); fi
                if protocols_is_enabled trusttunnel; then dom_mods+=("modules/trusttunnel.sh"); fi
                _migrate_require_modules "${dom_mods[@]}" && _migrate_mode_domain
                ui_pause
                ;;
            3)
                local both_mods=("modules/caddy.sh" "modules/xray.sh" "modules/decoys.sh" "modules/portal.sh")
                if protocols_is_enabled amneziawg; then both_mods+=("modules/amneziawg.sh"); fi
                if protocols_is_enabled telemt; then both_mods+=("modules/telemt.sh"); fi
                if protocols_is_enabled telemt_mtproto; then both_mods+=("modules/telemt_mtproto.sh"); fi
                if protocols_is_enabled trusttunnel; then both_mods+=("modules/trusttunnel.sh"); fi
                _migrate_require_modules "${both_mods[@]}" && _migrate_mode_ip_and_domain
                ui_pause
                ;;
            0) return 0 ;;
            *) log_warning "migrate" "Некорректный выбор. Введите число от 0 до 3." ;;
        esac
    done
}
