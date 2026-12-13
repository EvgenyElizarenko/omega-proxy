#!/usr/bin/env bash
# Omega_Proxy — Этап 9: Безопасная переустановка (ремонт, сброс ключей, полная с нуля, точечная)

_reinstall_clean_dir_contents() {
    local target_dir="$1"
    [[ -d "$target_dir" ]] || return 0
    find "$target_dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

_reinstall_stop_proxy_services() {
    local awg_unit="awg-quick@${OMEGA_AWG_IFACE:-awg0}.service"
    local svc
    for svc in omega-portal.service trusttunnel.service telemt-mtproto.service mita.service tproxy-server.service telemt.service "$awg_unit" xray.service caddy.service; do
        systemctl stop "$svc" 2>/dev/null || true
    done
}

_reinstall_restart_all_services() {
    local awg_unit="awg-quick@${OMEGA_AWG_IFACE:-awg0}.service"
    local svc
    chown -R caddy:caddy /var/log/caddy 2>/dev/null || true
    for svc in nftables.service fail2ban.service xray.service "$awg_unit" telemt.service tproxy-server.service omega-portal.service caddy.service; do
        systemctl restart "$svc" 2>/dev/null || log_warning "reinstall" "Не удалось перезапустить ${svc}."
    done
    if protocols_is_enabled trusttunnel && systemctl is-enabled --quiet trusttunnel.service 2>/dev/null; then
        systemctl restart trusttunnel.service 2>/dev/null || log_warning "reinstall" "Не удалось перезапустить trusttunnel.service."
    fi
}

_reinstall_offer_rollback() {
    local bak_id="$1"
    local failed_stage="$2"

    log_error "reinstall" "Сбой переустановки на этапе '${failed_stage}'."
    log_warning "reinstall" "Доступна резервная копия состояния до переустановки: ${bak_id}"
    if ui_confirm "Восстановить рабочую конфигурацию из снимка '${bak_id}' прямо сейчас?" "Y"; then
        if backup_restore "$bak_id"; then
            _reinstall_restart_all_services
            log_success "reinstall" "Откат на снимок '${bak_id}' выполнен."
        else
            log_error "reinstall" "Откат не удался. Попробуйте восстановление вручную через Пункт 3 -> 6 -> 4 (ID: ${bak_id})."
        fi
    fi
}

_reinstall_rebuild_all_binaries() {
    log_info "reinstall" "Запуск принудительного обновления/пересборки всех бинарников..."
    caddy_build_binary 1 || return 1
    xray_install_binary 1 || return 1
    if protocols_is_enabled telemt; then
        telemt_install_binary 1 || return 1
        tproxy_build_binary 1 || return 1
    fi
    log_success "reinstall" "Все бинарники (Caddy, Xray, TeleMT, tproxy-server) пересобраны/обновлены."
}

_reinstall_run_stack_pipeline() {
    local force_theme="${1:-0}"
    local bak_id="$2"
    local offer_mtproto="${3:-0}"

    resources_check_and_prepare_swap

    if ! caddy_install_and_configure; then
        _reinstall_offer_rollback "$bak_id" "Caddy + NaiveProxy"
        return 1
    fi
    if ! xray_install_and_configure; then
        _reinstall_offer_rollback "$bak_id" "Xray (VLESS XHTTP + Hysteria 2)"
        return 1
    fi
    if protocols_is_enabled amneziawg; then
        if ! amneziawg_install_and_configure; then
            _reinstall_offer_rollback "$bak_id" "AmneziaWG 3.1"
            return 1
        fi
    else
        state_update_jq '.proxy.components.amneziawg = "disabled"'
    fi
    if protocols_is_enabled telemt; then
        if [[ "$offer_mtproto" -eq 1 ]]; then
            if ! telemt_install_and_configure --offer-mtproto; then
                _reinstall_offer_rollback "$bak_id" "TeleMT + tproxy-server"
                return 1
            fi
        else
            if ! telemt_install_and_configure; then
                _reinstall_offer_rollback "$bak_id" "TeleMT + tproxy-server"
                return 1
            fi
        fi
    else
        state_update_jq '.proxy.components.telemt = "disabled" | .proxy.components.tproxy_server = "disabled"'
    fi
    if protocols_is_enabled mieru; then
        if ! mieru_install_and_configure; then
            _reinstall_offer_rollback "$bak_id" "Mieru"
            return 1
        fi
    else
        state_update_jq '.proxy.components.mieru = "disabled"'
    fi
    if [[ "$offer_mtproto" -ne 1 ]]; then
        if protocols_is_enabled telemt_mtproto; then
            if ! telemt_mtproto_install_and_configure; then
                _reinstall_offer_rollback "$bak_id" "TeleMT MTProto"
                return 1
            fi
        else
            state_update_jq '.proxy.components.telemt_mtproto = "disabled"'
        fi
    elif ! protocols_is_enabled telemt; then
        state_update_jq '.proxy.components.telemt_mtproto = "disabled"'
    fi
    if protocols_is_enabled trusttunnel; then
        if ! trusttunnel_install_and_configure --keep-port; then
            _reinstall_offer_rollback "$bak_id" "TrustTunnel"
            return 1
        fi
    else
        state_update_jq '.proxy.components.trusttunnel = "disabled"'
    fi
    if ! decoys_install_and_configure "$force_theme"; then
        _reinstall_offer_rollback "$bak_id" "Единое оформление сайтов (Decoys)"
        return 1
    fi
    if ! portal_install_and_configure; then
        _reinstall_offer_rollback "$bak_id" "Портал авторизации и конфигов"
        return 1
    fi

    state_update_jq '.proxy.installed = true | .proxy.status = "installed"'
    return 0
}

# Режим 1: Мягкая переустановка (ремонт) с сохранением доменов, ACME и секретов
_reinstall_mode_repair() {
    ui_print_plan "Режим 1 — Мягкая переустановка (ремонт конфигов и служб)" \
        "Создание контрольной шифрованной резервной копии (age + SHA-256)" \
        "Сохранение всех доменов, ACME-сертификатов, secrets.json и клиентских подписок" \
        "Последовательная пересборка конфигов Caddy, Xray, AmneziaWG, TeleMT, сайтов и портала" \
        "Опциональная пересборка бинарников и опциональная смена тематики сайтов"

    if ! ui_confirm "Выполнить мягкую переустановку (ремонт)?" "Y"; then
        return 0
    fi

    local rebuild_bins=0 regen_theme=0
    if ui_confirm "Принудительно пересобрать/перезагрузить бинарники (Caddy, Xray, TeleMT, tproxy-server)?" "N"; then
        rebuild_bins=1
    fi
    if ui_confirm "Сгенерировать новую тематику сайтов при переустановке?" "N"; then
        regen_theme=1
    fi

    local bak_id
    bak_id="$(backup_create "pre-reinstall-repair")" || return 1

    if [[ "$rebuild_bins" -eq 1 ]]; then
        if ! _reinstall_rebuild_all_binaries; then
            _reinstall_offer_rollback "$bak_id" "Пересборка бинарников"
            return 1
        fi
    fi

    if _reinstall_run_stack_pipeline "$regen_theme" "$bak_id"; then
        log_success "reinstall" "Мягкая переустановка завершена. Все ключи и подписки клиентов сохранены."
    fi
}

# Режим 2: Чистая переустановка с новыми ключами (текущие домены и ACME сохраняются)
_reinstall_mode_fresh_keys() {
    local base_d
    base_d="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"

    ui_print_plan "Режим 2 — Чистая переустановка с генерацией новых ключей" \
        "Создание резервной копии перед очисткой (age + SHA-256)" \
        "Сохранение текущих доменов (${base_d}), ACME-сертификатов и периметра Этапа 1 (SSH/nftables)" \
        "Полный сброс secrets.json, ключей всех 5 протоколов, пароля и токена портала" \
        "Чистая перегенерация конфигов, сайтов (новая тематика), выбор uTLS fingerprint и пароля портала"

    log_warning "reinstall" "Все текущие клиентские конфиги (HAPP, Karing, AmneziaWG, TeleMT) перестанут работать!"
    if ! ui_confirm "Сбросить секреты и выполнить чистую переустановку на домене ${base_d}?" "N"; then
        return 0
    fi

    local rebuild_bins=0
    if ui_confirm "Принудительно пересобрать/перезагрузить бинарники (Caddy, Xray, TeleMT, tproxy-server)?" "N"; then
        rebuild_bins=1
    fi

    local bak_id
    bak_id="$(backup_create "pre-reinstall-fresh-keys")" || return 1

    log_info "reinstall" "Остановка прокси-служб и очистка конфигов/секретов (домены и ACME сохраняются)..."
    _reinstall_stop_proxy_services

    secrets_secure_delete "$OMEGA_SECRETS_FILE"
    rm -f "${OMEGA_CADDY_ETC_DIR}/Caddyfile"
    _reinstall_clean_dir_contents "$OMEGA_CADDY_CONF_DIR"
    rm -f "$OMEGA_XRAY_CONF_FILE"
    rm -f "$OMEGA_AWG_CONF"
    rm -f "${OMEGA_TELEMT_ETC_DIR}/telemt.toml"
    _reinstall_clean_dir_contents "$OMEGA_TPROXY_ETC_DIR"
    _reinstall_clean_dir_contents "$OMEGA_PORTAL_ETC_DIR"
    rm -f "${OMEGA_MIERU_ETC_DIR:-/etc/mita}/server.conf.pb" "${OMEGA_MIERU_ETC_DIR:-/etc/mita}/metrics.pb"
    rm -f "${OMEGA_TELEMT_MTPROTO_CONF:-/etc/telemt-mtproto/config.toml}"
    rm -f "${OMEGA_TRUSTTUNNEL_CONF:-/etc/trusttunnel/vpn.toml}" \
          "${OMEGA_TRUSTTUNNEL_HOSTS:-/etc/trusttunnel/hosts.toml}" \
          "${OMEGA_TRUSTTUNNEL_CREDS:-/etc/trusttunnel/credentials.toml}" \
          "${OMEGA_TRUSTTUNNEL_RULES:-/etc/trusttunnel/rules.toml}"
    _reinstall_clean_dir_contents "$OMEGA_WWW_DIR"

    state_update_jq '
        .proxy.installed = false
        | .proxy.status = "reinstalling"
        | .proxy.components = {}
        | del(.components.decoys, .components.portal, .xray_client)
    '

    if [[ "$rebuild_bins" -eq 1 ]]; then
        if ! _reinstall_rebuild_all_binaries; then
            _reinstall_offer_rollback "$bak_id" "Пересборка бинарников"
            return 1
        fi
    fi

    if _reinstall_run_stack_pipeline 1 "$bak_id"; then
        log_success "reinstall" "Чистая переустановка с новыми ключами завершена. Выдайте клиентам новые конфиги с портала."
    fi
}

# Режим 3: Полная переустановка с нуля (новые домены, ACME и ключи; Этап 1 не затрагивается)
_reinstall_mode_full_scratch() {
    ui_print_plan "Режим 3 — Полная переустановка с нуля (новые домены, ACME и ключи)" \
        "Создание контрольной резервной копии (age + SHA-256) перед очисткой" \
        "НЕПРИКОСНОВЕННО: пользователь omega, SSH-порт/ключи, 10-ssh.nft, IPv6=off, swap и архивы бэкапов" \
        "Удаление config.json, secrets.json, ACME/сертификатов, прокси-конфигов, сайтов и правил nftables (20/30/AWG)" \
        "Интерактивная настройка новых доменов, ACME TLS и развёртывание всех 5 стеков + портала с нуля"

    log_warning "reinstall" "Будут удалены домены, сертификаты, все ключи и сайты. SSH и базовый firewall сохранятся."
    if ! ui_confirm "Продолжить полную переустановку с нуля?" "N"; then
        return 0
    fi

    local confirm_word=""
    printf '%bДля подтверждения введите слово RESET (или нажмите Enter для отмены): %b' "$UI_BOLD" "$UI_RESET"
    IFS= read -r confirm_word || return 0
    if [[ "$confirm_word" != "RESET" ]]; then
        log_info "reinstall" "Полная переустановка отменена."
        return 0
    fi

    local rebuild_bins=0
    if ui_confirm "Принудительно пересобрать/перезагрузить бинарники (Caddy, Xray, TeleMT, tproxy-server)?" "N"; then
        rebuild_bins=1
    fi

    local bak_id
    bak_id="$(backup_create "pre-reinstall-full")" || return 1

    log_info "reinstall" "Остановка прокси-служб и полная очистка прокси-артефактов (Этап 1 не затрагивается)..."
    _reinstall_stop_proxy_services
    systemctl disable --now omega-acme-renew.timer omega-xray-geodata-update.timer 2>/dev/null || true

    # Очистка секретов, конфигов доменов, ACME и сертификатов
    secrets_secure_delete "$OMEGA_SECRETS_FILE"
    secrets_secure_delete "$OMEGA_DNS_ENV_FILE"
    rm -f "$OMEGA_CONFIG_FILE"
    _reinstall_clean_dir_contents "$OMEGA_ACME_DIR"
    _reinstall_clean_dir_contents "$OMEGA_CADDY_CERT_DIR"
    _reinstall_clean_dir_contents "$OMEGA_XRAY_CERT_DIR"
    _reinstall_clean_dir_contents "/var/lib/caddy/.local/share/caddy/certificates"

    # Очистка конфигов прокси-служб и сайтов
    rm -f "${OMEGA_CADDY_ETC_DIR}/Caddyfile"
    _reinstall_clean_dir_contents "$OMEGA_CADDY_CONF_DIR"
    rm -f "$OMEGA_XRAY_CONF_FILE"
    rm -f "$OMEGA_AWG_CONF"
    rm -f "${OMEGA_TELEMT_ETC_DIR}/telemt.toml"
    _reinstall_clean_dir_contents "$OMEGA_TPROXY_ETC_DIR"
    _reinstall_clean_dir_contents "$OMEGA_TRUSTTUNNEL_ETC_DIR"
    _reinstall_clean_dir_contents "$OMEGA_TRUSTTUNNEL_CERT_DIR"
    _reinstall_clean_dir_contents "$OMEGA_PORTAL_ETC_DIR"
    _reinstall_clean_dir_contents "$OMEGA_WWW_DIR"

    # Снятие джейла портала (sshd и recidive не затрагиваются)
    rm -f /etc/fail2ban/jail.d/omega-portal.local
    systemctl reload fail2ban.service 2>/dev/null || systemctl restart fail2ban.service 2>/dev/null || true

    # Удаление ТОЛЬКО прокси-правил nftables (10-ssh.nft остаётся неприкосновенным!)
    rm -f "${OMEGA_NFT_DIR}/20-proxy.nft" "${OMEGA_NFT_DIR}/30-amneziawg.nft"
    _reinstall_clean_dir_contents "${OMEGA_NFT_DIR}/forward"
    _reinstall_clean_dir_contents "${OMEGA_NFT_DIR}/tables"
    if nft -c -f "$OMEGA_NFT_CONF" >/dev/null 2>&1; then
        systemctl restart nftables.service 2>/dev/null || true
    else
        log_warning "reinstall" "Проверка ${OMEGA_NFT_CONF} после очистки прокси-правил не прошла — правила перезапишутся при установке."
    fi

    state_update_jq '
        .proxy.installed = false
        | .proxy.status = "reinstalling"
        | .proxy.components = {}
        | del(.components.decoys, .components.portal, .components.amneziawg, .components.trusttunnel, .xray_client)
    '

    if [[ "$rebuild_bins" -eq 1 ]]; then
        if ! _reinstall_rebuild_all_binaries; then
            _reinstall_offer_rollback "$bak_id" "Пересборка бинарников"
            return 1
        fi
    fi

    protocols_select_interactive
    if ! domains_configure_interactive; then
        protocols_reset_selection
        _reinstall_offer_rollback "$bak_id" "Настройка доменов"
        return 1
    fi
    protocols_reset_selection
    if ! acme_configure_interactive; then
        _reinstall_offer_rollback "$bak_id" "Настройка ACME TLS"
        return 1
    fi

    if _reinstall_run_stack_pipeline 1 "$bak_id" 1; then
        log_success "reinstall" "Полная переустановка с нуля успешно завершена."
    fi
}

_reinstall_require_modules() {
    declare -F omega_require_files >/dev/null 2>&1 || return 0
    omega_require_files "$@"
}

_reinstall_require_enabled_stack() {
    local mods=("modules/caddy.sh" "modules/xray.sh" "modules/decoys.sh" "modules/portal.sh")
    if protocols_is_enabled amneziawg; then mods+=("modules/amneziawg.sh"); fi
    if protocols_is_enabled telemt; then
        mods+=("modules/telemt.sh" "modules/telemt_mtproto.sh")
    elif protocols_is_enabled telemt_mtproto || [[ -f "${OMEGA_TELEMT_MTPROTO_CONF:-/etc/telemt-mtproto/config.toml}" ]]; then
        mods+=("modules/telemt_mtproto.sh")
    fi
    if protocols_is_enabled mieru || [[ -x "${OMEGA_MIERU_BIN:-/usr/local/bin/mita}" ]]; then
        mods+=("modules/mieru.sh")
    fi
    if protocols_is_enabled trusttunnel || [[ -x "${OMEGA_TRUSTTUNNEL_BIN:-/opt/trusttunnel/bin/trusttunnel_endpoint}" ]]; then
        mods+=("modules/trusttunnel.sh")
    fi
    _reinstall_require_modules "${mods[@]}"
}

# Режим 4: Точечная переустановка отдельного компонента
_reinstall_mode_component() {
    local c_choice bak_id

    while true; do
        ui_header "Точечная переустановка компонента"
        printf '  1. Caddy + NaiveProxy (с синхронизацией маршрутов TeleMT и портала)\n'
        printf '  2. Xray-core (VLESS XHTTP + Hysteria 2 + geo-базы)\n'
        printf '  3. AmneziaWG 3.1 (DKMS, интерфейс awg0, NAT/MSS)\n'
        printf '  4. TeleMT + tproxy-server (Telegram Web Proxy)\n'
        printf '  5. Единое оформление сайтов (6 доменов, новая тематика)\n'
        printf '  6. Портал авторизации и конфигов (omega-portal + Fail2ban)\n'
        printf '  7. Mieru (TCP/UDP, DIRECT или Xray SOCKS5)\n'
        printf '  8. TeleMT MTProto (Fake-TLS ee + Self-SNI-Steal)\n'
        printf '  9. TrustTunnel (HTTP/3 QUIC + HTTP/2 TLS)\n'
        printf '  0. Назад\n'
        ui_line
        printf '%bВыберите компонент [0-9]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r c_choice || return 0

        case "$c_choice" in
            1)
                if ui_confirm "Переустановить Caddy + NaiveProxy?" "Y"; then
                    local caddy_mods=("modules/caddy.sh" "modules/portal.sh")
                    if protocols_is_enabled telemt; then caddy_mods+=("modules/telemt.sh"); fi
                    _reinstall_require_modules "${caddy_mods[@]}" || { ui_pause; continue; }
                    bak_id="$(backup_create "pre-reinstall-caddy")" || { ui_pause; continue; }
                    if ui_confirm "Пересобрать бинарник Caddy через xcaddy + Go?" "N"; then
                        if ! caddy_build_binary 1; then
                            _reinstall_offer_rollback "$bak_id" "Сборка Caddy"
                            ui_pause
                            continue
                        fi
                    fi
                    if caddy_install_and_configure && { ! protocols_is_enabled telemt || telemt_install_and_configure; } && portal_install_and_configure; then
                        log_success "reinstall" "Caddy переустановлен; маршруты активных сервисов и портала синхронизированы."
                    else
                        _reinstall_offer_rollback "$bak_id" "Caddy + синхронизация маршрутов"
                    fi
                fi
                ui_pause
                ;;
            2)
                if ui_confirm "Переустановить Xray-core (VLESS XHTTP + Hysteria 2)?" "Y"; then
                    _reinstall_require_modules "modules/xray.sh" "modules/portal.sh" || { ui_pause; continue; }
                    bak_id="$(backup_create "pre-reinstall-xray")" || { ui_pause; continue; }
                    if ui_confirm "Перезагрузить бинарник Xray-core с GitHub (SHA-256)?" "N"; then
                        if ! xray_install_binary 1; then
                            _reinstall_offer_rollback "$bak_id" "Загрузка Xray-core"
                            ui_pause
                            continue
                        fi
                    fi
                    if xray_install_and_configure && portal_install_and_configure; then
                        log_success "reinstall" "Xray-core переустановлен и синхронизирован с порталом."
                    else
                        _reinstall_offer_rollback "$bak_id" "Xray-core"
                    fi
                fi
                ui_pause
                ;;
            3)
                if ! protocols_is_enabled amneziawg; then
                    log_warning "reinstall" "AmneziaWG 3.1 не установлен на этом сервере."
                elif ui_confirm "Переустановить AmneziaWG 3.1?" "Y"; then
                    _reinstall_require_modules "modules/amneziawg.sh" "modules/portal.sh" || { ui_pause; continue; }
                    bak_id="$(backup_create "pre-reinstall-amneziawg")" || { ui_pause; continue; }
                    if amneziawg_install_and_configure && portal_install_and_configure; then
                        log_success "reinstall" "AmneziaWG 3.1 переустановлен и синхронизирован с порталом."
                    else
                        _reinstall_offer_rollback "$bak_id" "AmneziaWG 3.1"
                    fi
                fi
                ui_pause
                ;;
            4)
                if ! protocols_is_enabled telemt; then
                    log_warning "reinstall" "TeleMT не установлен на этом сервере."
                elif ui_confirm "Переустановить TeleMT + tproxy-server?" "Y"; then
                    _reinstall_require_modules "modules/caddy.sh" "modules/telemt.sh" "modules/telemt_mtproto.sh" "modules/portal.sh" || { ui_pause; continue; }
                    bak_id="$(backup_create "pre-reinstall-telemt")" || { ui_pause; continue; }
                    if ui_confirm "Перезагрузить TeleMT и пересобрать tproxy-server?" "N"; then
                        if ! telemt_install_binary 1 || ! tproxy_build_binary 1; then
                            _reinstall_offer_rollback "$bak_id" "Сборка TeleMT/tproxy"
                            ui_pause
                            continue
                        fi
                    fi
                    if telemt_install_and_configure --offer-mtproto && portal_install_and_configure; then
                        log_success "reinstall" "TeleMT и tproxy-server переустановлены и синхронизированы с порталом."
                    else
                        _reinstall_offer_rollback "$bak_id" "TeleMT + tproxy-server"
                    fi
                fi
                ui_pause
                ;;
            5)
                if ui_confirm "Пересоздать единое оформление на всех 6 доменах (новая тематика)?" "Y"; then
                    _reinstall_require_modules "modules/decoys.sh" || { ui_pause; continue; }
                    if decoys_install_and_configure 1; then
                        log_success "reinstall" "Сайты на всех 6 доменах пересозданы и проверены по HTTPS."
                    fi
                fi
                ui_pause
                ;;
            6)
                if ui_confirm "Переустановить портал авторизации и конфигов (omega-portal)?" "Y"; then
                    _reinstall_require_modules "modules/portal.sh" || { ui_pause; continue; }
                    bak_id="$(backup_create "pre-reinstall-portal")" || { ui_pause; continue; }
                    if portal_install_and_configure; then
                        log_success "reinstall" "Портал omega-portal переустановлен и проверен."
                    else
                        _reinstall_offer_rollback "$bak_id" "Портал omega-portal"
                    fi
                fi
                ui_pause
                ;;
            7)
                if ! protocols_is_enabled mieru && [[ ! -x "$OMEGA_MIERU_BIN" ]]; then
                    log_warning "reinstall" "Mieru не установлен на этом сервере. Установить его можно через Пункт 3 -> 8 -> 1."
                elif ui_confirm "Переустановить Mieru (mita)?" "Y"; then
                    _reinstall_require_modules "modules/mieru.sh" "modules/portal.sh" || { ui_pause; continue; }
                    mieru_reinstall
                fi
                ui_pause
                ;;
            8)
                if ! protocols_is_enabled telemt_mtproto && [[ ! -x "$OMEGA_TELEMT_MTPROTO_BIN" ]]; then
                    log_warning "reinstall" "TeleMT MTProto не установлен на этом сервере. Установить его можно через Пункт 3 -> 9 -> 1."
                elif ui_confirm "Переустановить TeleMT MTProto (без влияния на TeleMT Web Proxy)?" "Y"; then
                    _reinstall_require_modules "modules/telemt_mtproto.sh" "modules/portal.sh" || { ui_pause; continue; }
                    telemt_mtproto_reinstall
                fi
                ui_pause
                ;;
            9)
                if ! protocols_is_enabled trusttunnel && [[ ! -x "$OMEGA_TRUSTTUNNEL_BIN" ]]; then
                    log_warning "reinstall" "TrustTunnel не установлен на этом сервере. Установить его можно через Пункт 3 -> 10 -> 1."
                elif ui_confirm "Переустановить TrustTunnel (перезагрузить бинарник и пересобрать конфиги)?" "Y"; then
                    _reinstall_require_modules "modules/trusttunnel.sh" "modules/portal.sh" || { ui_pause; continue; }
                    if trusttunnel_install_and_configure --force-bin && portal_install_and_configure; then
                        log_success "reinstall" "TrustTunnel переустановлен и синхронизирован с порталом и подпиской Karing."
                    fi
                fi
                ui_pause
                ;;
            0)
                return 0
                ;;
            *)
                log_warning "reinstall" "Введите число от 0 до 9."
                ;;
        esac
    done
}

# Главный цикл меню переустановки (Пункт 4)
reinstall_menu_run() {
    local r_choice
    while true; do
        ui_header "${OMEGA_APP_NAME} v${OMEGA_VERSION} — Переустановка"
        printf '  Периметр Этапа 1 (пользователь omega, SSH, 10-ssh.nft, бэкапы age) всегда сохраняется.\n'
        ui_line
        printf '  1. Мягкая переустановка / ремонт    (домены, ACME и ключи СОХРАНЯЮТСЯ)\n'
        printf '  2. Чистая переустановка с ключами   (домены и ACME сохраняются, ключи НОВЫЕ)\n'
        printf '  3. Полная переустановка с нуля      (новые домены, ACME и ключи)\n'
        printf '  4. Точечная переустановка одного компонента\n'
        printf '  0. Вернуться в главное меню\n'
        ui_line
        printf '%bВыберите режим [0-4]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r r_choice || return 0

        case "$r_choice" in
            1) _reinstall_require_enabled_stack && _reinstall_mode_repair; ui_pause ;;
            2) _reinstall_require_enabled_stack && _reinstall_mode_fresh_keys; ui_pause ;;
            3)
                _reinstall_require_modules \
                    "modules/caddy.sh" "modules/xray.sh" "modules/amneziawg.sh" \
                    "modules/telemt.sh" "modules/telemt_mtproto.sh" "modules/mieru.sh" \
                    "modules/trusttunnel.sh" "modules/decoys.sh" "modules/portal.sh" \
                    && _reinstall_mode_full_scratch
                ui_pause
                ;;
            4) _reinstall_mode_component ;;
            0) return 0 ;;
            *) log_warning "reinstall" "Некорректный выбор. Введите число от 0 до 4." ;;
        esac
    done
}
