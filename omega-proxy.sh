#!/usr/bin/env bash
# Omega_Proxy — интерактивная система управления прокси-инфраструктурой
# Целевые ОС: Debian 13, Ubuntu 24.04 LTS

set -Eeuo pipefail
umask 077
ulimit -c 0
unset HISTFILE

OMEGA_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly OMEGA_ROOT

# Предварительная проверка базовых файлов до загрузки
for _req in \
    "core/constants.sh" \
    "core/logging.sh" \
    "core/ui.sh" \
    "core/lock.sh" \
    "core/checks.sh" \
    "core/state.sh" \
    "core/secrets.sh" \
    "core/backup.sh" \
    "core/transaction.sh" \
    "core/resources.sh" \
    "core/domains.sh" \
    "core/acme.sh" \
    "modules/caddy.sh" \
    "modules/xray.sh" \
    "modules/amneziawg.sh" \
    "modules/telemt.sh" \
    "modules/mieru.sh" \
    "modules/telemt_mtproto.sh" \
    "modules/decoys.sh" \
    "modules/portal.sh" \
    "modules/maintenance.sh" \
    "modules/reinstall.sh" \
    "modules/migrate.sh" \
    "modules/init_server.sh"; do
    if [[ ! -r "${OMEGA_ROOT}/${_req}" ]]; then
        printf '[ERROR] Отсутствует обязательный модуль: %s/%s\n' "$OMEGA_ROOT" "$_req" >&2
        exit 1
    fi
done

# shellcheck source=core/constants.sh
source "${OMEGA_ROOT}/core/constants.sh"
# shellcheck source=core/logging.sh
source "${OMEGA_ROOT}/core/logging.sh"
# shellcheck source=core/ui.sh
source "${OMEGA_ROOT}/core/ui.sh"
# shellcheck source=core/lock.sh
source "${OMEGA_ROOT}/core/lock.sh"
# shellcheck source=core/checks.sh
source "${OMEGA_ROOT}/core/checks.sh"
# shellcheck source=core/state.sh
source "${OMEGA_ROOT}/core/state.sh"
# shellcheck source=core/secrets.sh
source "${OMEGA_ROOT}/core/secrets.sh"
# shellcheck source=core/backup.sh
source "${OMEGA_ROOT}/core/backup.sh"
# shellcheck source=core/transaction.sh
source "${OMEGA_ROOT}/core/transaction.sh"
# shellcheck source=core/resources.sh
source "${OMEGA_ROOT}/core/resources.sh"
# shellcheck source=core/domains.sh
source "${OMEGA_ROOT}/core/domains.sh"
# shellcheck source=core/acme.sh
source "${OMEGA_ROOT}/core/acme.sh"
# shellcheck source=modules/caddy.sh
source "${OMEGA_ROOT}/modules/caddy.sh"
# shellcheck source=modules/xray.sh
source "${OMEGA_ROOT}/modules/xray.sh"
# shellcheck source=modules/amneziawg.sh
source "${OMEGA_ROOT}/modules/amneziawg.sh"
# shellcheck source=modules/telemt.sh
source "${OMEGA_ROOT}/modules/telemt.sh"
# shellcheck source=modules/mieru.sh
source "${OMEGA_ROOT}/modules/mieru.sh"
# shellcheck source=modules/telemt_mtproto.sh
source "${OMEGA_ROOT}/modules/telemt_mtproto.sh"
# shellcheck source=modules/decoys.sh
source "${OMEGA_ROOT}/modules/decoys.sh"
# shellcheck source=modules/portal.sh
source "${OMEGA_ROOT}/modules/portal.sh"
# shellcheck source=modules/maintenance.sh
source "${OMEGA_ROOT}/modules/maintenance.sh"
# shellcheck source=modules/reinstall.sh
source "${OMEGA_ROOT}/modules/reinstall.sh"
# shellcheck source=modules/migrate.sh
source "${OMEGA_ROOT}/modules/migrate.sh"
# shellcheck source=modules/init_server.sh
source "${OMEGA_ROOT}/modules/init_server.sh"

_global_cleanup() {
    local rc=$?
    if [[ "$rc" -ne 0 && "${TX_ACTIVE:-0}" -eq 1 ]]; then
        tx_rollback "Аварийное завершение процесса (код ${rc})" 2>/dev/null || true
    fi
    _caddy_cleanup_build 2>/dev/null || true
    _telemt_cleanup_build 2>/dev/null || true
    _telemt_mtproto_cleanup_tmp 2>/dev/null || true
    _init_cleanup_temp 2>/dev/null || true
    lock_release 2>/dev/null || true
    if [[ "$rc" -ne 0 ]]; then
        log_debug "main" "Завершение работы с кодом ${rc}."
    fi
}
trap '_global_cleanup' EXIT
trap 'printf "\n"; log_warning "main" "Получен сигнал прерывания. Выполняется безопасная очистка..."; exit 130' INT TERM

_render_main_menu() {
    local init_status proxy_installed admin_user ssh_port
    init_status="$(state_get '.init.status' 'not_started')"
    proxy_installed="$(state_get '.proxy.installed' 'false')"
    admin_user="$(state_get '.init.admin_user' 'не задан')"
    ssh_port="$(state_get '.init.ssh_port' '22')"

    local st_init st_install st_ops
    case "$init_status" in
        completed)       st_init="${UI_GREEN}[выполнено]${UI_RESET}" ;;
        awaiting_reboot) st_init="${UI_YELLOW}[ожидает reboot / --resume-init]${UI_RESET}" ;;
        *)               st_init="${UI_YELLOW}[требуется]${UI_RESET}" ;;
    esac

    if [[ "$init_status" == "completed" ]]; then
        if [[ "$(state_get '.proxy.status' '')" == "installed" ]]; then
            if [[ "$(state_get '.proxy.components.portal' '')" == "installed" \
                && "$(state_get '.components.decoys.design_version' '')" == "$OMEGA_PORTAL_DESIGN_VER" ]]; then
                st_install="${UI_GREEN}[установлено — 5 стеков + портал авторизации и конфигов]${UI_RESET}"
            else
                st_install="${UI_CYAN}[Этап 7 — единое оформление + портал авторизации и конфигов]${UI_RESET}"
            fi
        else
            st_install="${UI_CYAN}[доступно — полный стек прокси + заглушки]${UI_RESET}"
        fi
    else
        st_install="${UI_DIM}[заблокировано до завершения Пункта 1]${UI_RESET}"
    fi

    if [[ "$proxy_installed" == "true" ]]; then
        st_ops="${UI_CYAN}[доступно]${UI_RESET}"
    else
        st_ops="${UI_DIM}[недоступно — Omega_Proxy не установлен]${UI_RESET}"
    fi

    ui_header "${OMEGA_APP_NAME} v${OMEGA_VERSION} — Главное меню"
    printf '  ОС: %s %s (%s) | Админ: %s | SSH: %s/tcp | IPv6: %s\n' \
        "$OMEGA_OS_ID" "$OMEGA_OS_VERSION" "$OMEGA_ARCH" "$admin_user" "$ssh_port" \
        "$( [[ "$OMEGA_HAS_IPV6" -eq 1 ]] && echo "активен" || echo "отключён" )"
    ui_line
    printf '  1. Начальная настройка сервера                                %b\n' "$st_init"
    printf '  2. Установка Omega_Proxy                                      %b\n' "$st_install"
    printf '  3. Обслуживание и обновление компонентов                      %b\n' "$st_ops"
    printf '  4. Переустановка Omega_Proxy                                  %b\n' "$st_ops"
    printf '  5. Смена IP-адреса сервера и/или домена без переустановки     %b\n' "$st_ops"
    printf '  0. Выход\n'
    ui_line
}

_omega_print_install_summary() {
    local base_d portal_d p_user p_pass
    base_d="$(jq -r '.domains.base // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    portal_d="$(jq -r '.domains.roles.portal // "-"' "$OMEGA_CONFIG_FILE" 2>/dev/null || echo "-")"
    p_user="$(secrets_get '.portal.user')"
    p_pass="$(secrets_get '.portal.password')"

    local happ_sub_url happ_url karing_sub_url karing_url
    local vless_uri vless_grpc_uri hy2_uri naive_uri awg_vpn_uri telemt_tg_url telemt_tme_url mieru_uri mieru_tcp_uri mieru_udp_uri telemt_mtproto_tg_url telemt_mtproto_tme_url
    local xhttp_d hy2_d naive_d telemt_d xhttp_fp awg_port mieru_tr mieru_ports mieru_egress telemt_mtproto_port telemt_mtproto_sni

    if [[ -r "$OMEGA_PORTAL_CONF" ]]; then
        happ_sub_url="$(jq -r '.clients.happ_sub_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        happ_url="$(jq -r '.clients.happ_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        karing_sub_url="$(jq -r '.clients.karing_sub_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        karing_url="$(jq -r '.clients.karing_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        vless_uri="$(jq -r '.clients.vless_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        vless_grpc_uri="$(jq -r '.clients.vless_grpc_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        hy2_uri="$(jq -r '.clients.hy2_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        naive_uri="$(jq -r '.clients.naive_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        awg_vpn_uri="$(jq -r '.clients.awg_vpn_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        telemt_tg_url="$(jq -r '.clients.telemt_tg_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        telemt_tme_url="$(jq -r '.clients.telemt_tme_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        xhttp_d="$(jq -r '.clients.xhttp_domain // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        hy2_d="$(jq -r '.clients.hy2_domain // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        naive_d="$(jq -r '.clients.naive_domain // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        telemt_d="$(jq -r '.clients.telemt_domain // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        mieru_uri="$(jq -r '.clients.mieru_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        mieru_tcp_uri="$(jq -r '.clients.mieru_tcp_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        mieru_udp_uri="$(jq -r '.clients.mieru_udp_uri // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        mieru_tr="$(jq -r '.clients.mieru_transport // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        mieru_ports="$(jq -r '.clients.mieru_ports // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        mieru_egress="$(jq -r '.clients.mieru_egress // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        telemt_mtproto_tg_url="$(jq -r '.clients.telemt_mtproto_tg_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        telemt_mtproto_tme_url="$(jq -r '.clients.telemt_mtproto_tme_url // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        telemt_mtproto_port="$(jq -r '.clients.telemt_mtproto_port // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        telemt_mtproto_sni="$(jq -r '.clients.telemt_mtproto_sni // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        xhttp_fp="$(jq -r '.clients.xhttp_fp // "firefox"' "$OMEGA_PORTAL_CONF" 2>/dev/null || echo "firefox")"
    fi
    awg_port="$(secrets_get '.amneziawg.port')"

    ui_header "${OMEGA_APP_NAME} v${OMEGA_VERSION} — Итоговая сводка установки"
    printf '  %bСохраните эти данные сейчас (пароль и ключи не записываются в журнал установки).%b\n' "$UI_YELLOW" "$UI_RESET"
    ui_line

    printf '%b1. Портал авторизации и панель конфигураций:%b\n' "$UI_BOLD" "$UI_RESET"
    printf '  Портал авторизации (вход): %bhttps://%s/%b\n' "$UI_CYAN" "$base_d" "$UI_RESET"
    printf '  Панель конфигураций:       %bhttps://%s/%b\n' "$UI_CYAN" "$portal_d" "$UI_RESET"
    ui_line

    printf '%b2. Учётные данные для входа:%b\n' "$UI_BOLD" "$UI_RESET"
    printf '  Логин:  %b%s%b\n' "$UI_GREEN" "${p_user:--}" "$UI_RESET"
    printf '  Пароль: %b%s%b\n' "$UI_GREEN" "${p_pass:--}" "$UI_RESET"
    ui_line

    printf '%b3. Ссылки на конфигурации протоколов:%b\n' "$UI_BOLD" "$UI_RESET"
    printf '  [VLESS XHTTP] (%s, mode=stream-up, fp=%s):\n    %s\n' "${xhttp_d:--}" "${xhttp_fp:-firefox}" "${vless_uri:--}"
    if [[ -n "$vless_grpc_uri" ]]; then
        printf '  [VLESS gRPC]  (%s, mode=gun, fp=%s):\n    %s\n' "${xhttp_d:--}" "${xhttp_fp:-firefox}" "$vless_grpc_uri"
    fi
    printf '  [Hysteria 2]  (%s, 443/UDP, Salamander):\n    %s\n' "${hy2_d:--}" "${hy2_uri:--}"
    if protocols_is_enabled naive && [[ -n "$naive_uri" ]]; then
        printf '  [NaiveProxy]  (%s, 443/TCP):\n    %s\n' "${naive_d:--}" "$naive_uri"
    fi
    if protocols_is_enabled amneziawg && [[ -n "$awg_vpn_uri" ]]; then
        printf '  [AmneziaWG 3.1] (порт %s/UDP, MTU 1280):\n' "${awg_port:--}"
        printf '    Ключ vpn://:  %s\n' "$awg_vpn_uri"
        printf '    Файл .conf:   https://%s/download/amneziawg.conf (после входа в портал)\n' "$portal_d"
    fi
    if protocols_is_enabled telemt && [[ -n "$telemt_tg_url" ]]; then
        printf '  [TeleMT Web Proxy] (%s):\n' "${telemt_d:--}"
        printf '    Telegram URI: %s\n' "$telemt_tg_url"
        printf '    Web ссылка:   %s\n' "${telemt_tme_url:--}"
    fi
    if protocols_is_enabled mieru && { [[ -n "$mieru_tcp_uri" ]] || [[ -n "$mieru_udp_uri" ]] || [[ -n "$mieru_uri" ]]; }; then
        printf '  [Mieru] (%s, порты: %s, egress: %s):\n' "${mieru_tr:--}" "${mieru_ports:--}" "${mieru_egress:-direct}"
        [[ -n "$mieru_tcp_uri" ]] && printf '    TCP (Omega-Mieru-TCP): %s\n' "$mieru_tcp_uri"
        [[ -n "$mieru_udp_uri" ]] && printf '    UDP (Omega-Mieru-UDP): %s\n' "$mieru_udp_uri"
        if [[ -z "$mieru_tcp_uri" && -z "$mieru_udp_uri" ]]; then
            printf '    Ссылка mierus://:      %s\n' "$mieru_uri"
        fi
    fi
    if protocols_is_enabled telemt_mtproto && [[ -n "$telemt_mtproto_tg_url" ]]; then
        printf '  [TeleMT MTProto] (порт: %s/TCP, Fake-TLS ee, SNI: %s):\n' "${telemt_mtproto_port:--}" "${telemt_mtproto_sni:--}"
        printf '    Telegram URI: %s\n' "$telemt_mtproto_tg_url"
        printf '    Web ссылка:   %s\n' "${telemt_mtproto_tme_url:--}"
    fi
    ui_line

    printf '%b4. Ссылки на подписки:%b\n' "$UI_BOLD" "$UI_RESET"
    printf '  [HAPP JSON + маршрутизация]\n'
    printf '    URL подписки: %s\n' "${happ_sub_url:--}"
    printf '    Deep Link:    %s\n' "${happ_url:--}"
    printf '  [Karing Base64]\n'
    printf '    URL подписки: %s\n' "${karing_sub_url:--}"
    printf '    Deep Link:    %s\n' "${karing_url:--}"
    ui_line

    printf '%b5. Текущий статус работы сервисов:%b\n' "$UI_BOLD" "$UI_RESET"
    local svcs=(caddy.service xray.service)
    protocols_is_enabled amneziawg && svcs+=("awg-quick@${OMEGA_AWG_IFACE:-awg0}.service")
    protocols_is_enabled telemt && svcs+=(telemt.service tproxy-server.service)
    protocols_is_enabled mieru && svcs+=(mita.service)
    protocols_is_enabled telemt_mtproto && svcs+=(telemt-mtproto.service)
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
}

main_loop() {
    local choice init_status proxy_installed

    while true; do
        _render_main_menu
        printf '%bВыберите пункт [0-5]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r choice || break

        init_status="$(state_get '.init.status' 'not_started')"
        proxy_installed="$(state_get '.proxy.installed' 'false')"

        case "$choice" in
            1)
                if [[ "$init_status" == "awaiting_reboot" ]]; then
                    log_warning "main" "Обнаружено незавершённое состояние после перезагрузки."
                    if ui_confirm "Запустить проверку завершения (--resume-init)?" "Y"; then
                        init_server_resume
                    fi
                else
                    init_server_run
                fi
                ;;
            2)
                if [[ "$init_status" != "completed" ]]; then
                    log_warning "main" "Пункт 2 недоступен: сначала завершите Пункт 1 (начальную настройку и проверку после перезагрузки)."
                else
                    protocols_select_interactive
                    local plan_steps=(
                        "Проверка RAM и настройка защищённого /swapfile 2 ГБ (если RAM < 2 ГБ)"
                        "Создание контрольной шифрованной резервной копии (age + SHA-256)"
                        "Настройка доменов (только для выбранных протоколов) и ACME TLS"
                        "Сборка и настройка фронтенда Caddy (80/443 TCP; 443 UDP свободен)"
                        "Установка Xray-core (VLESS XHTTP + vlessenc + Hysteria 2 + BLOCK РФ + автообновление geo-баз)"
                    )
                    protocols_is_enabled naive && plan_steps+=("Настройка NaiveProxy (HTTP/2 forwardproxy + probe_resistance)")
                    protocols_is_enabled amneziawg && plan_steps+=("Установка AmneziaWG 3.1 DKMS (MTU 1280, nftables NAT/MSS, kernel watchdog)")
                    protocols_is_enabled telemt && plan_steps+=("Установка TeleMT (SOCKS5 Xray) + tproxy-server (Telegram Web Proxy)")
                    protocols_is_enabled mieru && plan_steps+=("Установка Mieru (TCP/UDP, DIRECT или Xray SOCKS5)")
                    plan_steps+=(
                        "Генерация единого оформления Zensical на активных доменах"
                        "Развёртывание портала авторизации (Fail2ban) и панели конфигов/подписок"
                    )
                    ui_print_plan "Установка ${OMEGA_APP_NAME} v${OMEGA_VERSION}" "${plan_steps[@]}"
                    if ui_confirm "Приступить к установке выбранных компонентов?" "Y"; then
                        resources_check_and_prepare_swap
                        backup_create "pre-install-foundation" >/dev/null
                        local reuse_net=0 existing_dom="" existing_acme="" missing_sub=0
                        if [[ -f "$OMEGA_CONFIG_FILE" ]]; then
                            existing_dom="$(jq -r '.domains.base // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"
                            existing_acme="$(jq -r '.acme.mode // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"
                            if protocols_is_enabled naive && [[ -z "$(jq -r '.domains.roles.naive // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)" ]]; then
                                missing_sub=1
                            fi
                            if protocols_is_enabled telemt && [[ -z "$(jq -r '.domains.roles.telemt // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)" ]]; then
                                missing_sub=1
                            fi
                        fi
                        if [[ -n "$existing_dom" && -n "$existing_acme" && "$missing_sub" -eq 0 ]]; then
                            if ui_confirm "Использовать уже настроенные домены (${existing_dom}) и ACME (${existing_acme})?" "Y"; then
                                reuse_net=1
                                protocols_save_to_config
                            fi
                        elif [[ -n "$existing_dom" && "$missing_sub" -eq 1 ]]; then
                            log_info "main" "Для выбранных протоколов требуются дополнительные поддомены — запускаем настройку доменов."
                        fi
                        if [[ "$reuse_net" -eq 0 ]]; then
                            domains_configure_interactive
                            acme_configure_interactive
                        fi
                        caddy_install_and_configure
                        xray_install_and_configure
                        if protocols_is_enabled amneziawg; then
                            amneziawg_install_and_configure
                        else
                            state_update_jq '.proxy.components.amneziawg = "disabled"'
                            log_info "main" "AmneziaWG 3.1 пропущен по выбору пользователя."
                        fi
                        if protocols_is_enabled telemt; then
                            telemt_install_and_configure --offer-mtproto
                        else
                            state_update_jq '.proxy.components.telemt = "disabled" | .proxy.components.tproxy_server = "disabled" | .proxy.components.telemt_mtproto = "disabled"'
                            log_info "main" "TeleMT и tproxy-server пропущены по выбору пользователя."
                        fi
                        if protocols_is_enabled mieru; then
                            mieru_install_and_configure
                        else
                            state_update_jq '.proxy.components.mieru = "disabled"'
                            log_info "main" "Mieru пропущен по выбору пользователя."
                        fi
                        decoys_install_and_configure
                        portal_install_and_configure
                        state_update_jq '.proxy.installed = true | .proxy.status = "installed"'
                        log_success "main" "Установка выбранных компонентов ${OMEGA_APP_NAME} успешно завершена."
                        _omega_print_install_summary
                    fi
                    protocols_reset_selection
                fi
                ui_pause
                ;;
            3)
                if [[ "$proxy_installed" != "true" ]]; then
                    log_warning "main" "Нельзя открыть обслуживание: Omega_Proxy ещё не установлен."
                    ui_pause
                else
                    maintenance_menu_run
                fi
                ;;
            4)
                if [[ "$proxy_installed" != "true" ]]; then
                    log_warning "main" "Нельзя выполнить переустановку: отсутствует установленная конфигурация Omega_Proxy."
                    ui_pause
                else
                    reinstall_menu_run
                fi
                ;;
            5)
                if [[ "$proxy_installed" != "true" ]]; then
                    log_warning "main" "Нельзя сменить IP/домен: Omega_Proxy ещё не установлен."
                    ui_pause
                else
                    migrate_menu_run
                fi
                ;;
            0)
                log_info "main" "Завершение работы ${OMEGA_APP_NAME}."
                break
                ;;
            *)
                log_warning "main" "Некорректный выбор. Введите число от 0 до 5."
                ;;
        esac
    done
}

main() {
    check_root_privileges
    log_init
    lock_acquire

    # Проверка целостности SHA-256 перед выполнением логики
    verify_script_integrity "$OMEGA_ROOT"

    check_supported_os
    check_arch_and_kernel
    check_resources
    check_network_and_ip
    state_init_file

    if [[ "${1:-}" == "--resume-init" ]]; then
        init_server_resume
    fi

    main_loop
}

main "$@"
