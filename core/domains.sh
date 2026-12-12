#!/usr/bin/env bash
# Omega_Proxy — выбор протоколов, конфигурация доменов, автогенерация/ручной ввод нейтральных поддоменов и проверка DNS A/AAAA

readonly _OMEGA_NEUTRAL_PREFIXES=(
    assets sync status docs console edge core metrics static hub
    cloud office desk ops build repo drive cdn vault workspace
    catalog board registry storage telemetry
)

readonly _OMEGA_FORBIDDEN_SUBDOMAIN_RE='(vpn|proxy|xray|vless|hysteria|hy2|naive|telemt|mtproto|amnezia|awg|wireguard|shadowsocks|trojan|cloak|bypass|trusttunnel)'

# Сессионный выбор опциональных протоколов до записи config.json
OMEGA_SEL_PROTO_SET=0
OMEGA_SEL_NAIVE=1
OMEGA_SEL_AWG=1
OMEGA_SEL_TELEMT=1
OMEGA_SEL_MIERU=0
OMEGA_SEL_TELEMT_MTPROTO=0

protocols_reset_selection() {
    OMEGA_SEL_PROTO_SET=0
    OMEGA_SEL_NAIVE=1
    OMEGA_SEL_AWG=1
    OMEGA_SEL_TELEMT=1
    OMEGA_SEL_MIERU=0
    OMEGA_SEL_TELEMT_MTPROTO=0
    OMEGA_SEL_TRUSTTUNNEL=0
}

# Проверка, включён ли протокол (Xray включён всегда; для старых config.json без .protocols — всё включено)
protocols_is_enabled() {
    local proto="$1"
    case "$proto" in
        xray) return 0 ;;
        naive)
            if [[ "${OMEGA_SEL_PROTO_SET:-0}" -eq 1 ]]; then
                [[ "${OMEGA_SEL_NAIVE:-1}" -eq 1 ]] && return 0 || return 1
            fi
            ;;
        amneziawg)
            if [[ "${OMEGA_SEL_PROTO_SET:-0}" -eq 1 ]]; then
                [[ "${OMEGA_SEL_AWG:-1}" -eq 1 ]] && return 0 || return 1
            fi
            ;;
        telemt)
            if [[ "${OMEGA_SEL_PROTO_SET:-0}" -eq 1 ]]; then
                [[ "${OMEGA_SEL_TELEMT:-1}" -eq 1 ]] && return 0 || return 1
            fi
            ;;
        mieru)
            if [[ "${OMEGA_SEL_PROTO_SET:-0}" -eq 1 ]]; then
                [[ "${OMEGA_SEL_MIERU:-0}" -eq 1 ]] && return 0 || return 1
            fi
            if [[ -f "$OMEGA_CONFIG_FILE" ]] && jq -e '.protocols != null' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1; then
                jq -e '.protocols.mieru == true' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1
                return
            fi
            return 1
            ;;
        telemt_mtproto)
            if [[ "${OMEGA_SEL_PROTO_SET:-0}" -eq 1 ]]; then
                [[ "${OMEGA_SEL_TELEMT_MTPROTO:-0}" -eq 1 ]] && return 0 || return 1
            fi
            if [[ -f "$OMEGA_CONFIG_FILE" ]] && jq -e '.protocols != null' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1; then
                jq -e '.protocols.telemt_mtproto == true' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1
                return
            fi
            return 1
            ;;
        trusttunnel)
            if [[ "${OMEGA_SEL_PROTO_SET:-0}" -eq 1 ]]; then
                [[ "${OMEGA_SEL_TRUSTTUNNEL:-0}" -eq 1 ]] && return 0 || return 1
            fi
            if [[ -f "$OMEGA_CONFIG_FILE" ]] && jq -e '.protocols != null' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1; then
                jq -e '.protocols.trusttunnel == true' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1
                return
            fi
            return 1
            ;;
        *) return 1 ;;
    esac

    if [[ -f "$OMEGA_CONFIG_FILE" ]] && jq -e '.protocols != null' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1; then
        jq -e --arg p "$proto" '.protocols[$p] == true' "$OMEGA_CONFIG_FILE" >/dev/null 2>&1
        return
    fi
    return 0
}

# Интерактивный выбор опциональных протоколов перед настройкой доменов и установкой
protocols_select_interactive() {
    ui_header "Выбор устанавливаемых протоколов"
    printf '  Обязательный стек (устанавливается всегда): %bCaddy + Xray (VLESS XHTTP + Hysteria 2) + сайты + портал%b\n' "$UI_CYAN" "$UI_RESET"
    printf '  Опциональные протоколы: NaiveProxy, AmneziaWG 3.1, TeleMT Web Proxy, Mieru (TCP/UDP), TrustTunnel (HTTP/3 + HTTP/2)\n\n'

    OMEGA_SEL_NAIVE=1
    OMEGA_SEL_AWG=1
    OMEGA_SEL_TELEMT=1
    OMEGA_SEL_MIERU=1
    OMEGA_SEL_TELEMT_MTPROTO=0
    OMEGA_SEL_TRUSTTUNNEL=1

    if ! ui_confirm "Установить все протоколы (VLESS XHTTP + Hysteria 2, NaiveProxy, AmneziaWG 3.1, TeleMT Web, Mieru, TrustTunnel)?" "Y"; then
        if ui_confirm "Установить протокол NaiveProxy (HTTP/2 forwardproxy)?" "Y"; then
            OMEGA_SEL_NAIVE=1
        else
            OMEGA_SEL_NAIVE=0
        fi
        if ui_confirm "Установить протокол AmneziaWG 3.1 (UDP VPN, поддомен не требуется)?" "Y"; then
            OMEGA_SEL_AWG=1
        else
            OMEGA_SEL_AWG=0
        fi
        if ui_confirm "Установить протокол TeleMT (Telegram Web Proxy)?" "Y"; then
            OMEGA_SEL_TELEMT=1
        else
            OMEGA_SEL_TELEMT=0
        fi
        if ui_confirm "Установить протокол Mieru (TCP/UDP, поддомен не требуется)?" "Y"; then
            OMEGA_SEL_MIERU=1
        else
            OMEGA_SEL_MIERU=0
        fi
        if ui_confirm "Установить протокол TrustTunnel (HTTP/3 + HTTP/2 HTTPS-туннель)?" "Y"; then
            OMEGA_SEL_TRUSTTUNNEL=1
        else
            OMEGA_SEL_TRUSTTUNNEL=0
        fi
    fi

    # Запрос установки обычного TeleMT MTProto выполняется строго в процессе установки TeleMT Web Proxy.
    # Если он уже установлен на сервере и TeleMT Web Proxy включён — сохраняем флаг, иначе 0.
    if [[ "$OMEGA_SEL_TELEMT" -eq 1 ]] \
        && { [[ -f "${OMEGA_TELEMT_MTPROTO_CONF:-/etc/telemt-mtproto/config.toml}" ]] \
            || [[ -f "${OMEGA_TELEMT_MTPROTO_UNIT:-/etc/systemd/system/telemt-mtproto.service}" ]]; }; then
        OMEGA_SEL_TELEMT_MTPROTO=1
    else
        OMEGA_SEL_TELEMT_MTPROTO=0
    fi

    OMEGA_SEL_PROTO_SET=1

    local sub_cnt=3
    [[ "$OMEGA_SEL_NAIVE" -eq 1 ]] && sub_cnt=$((sub_cnt + 1))
    [[ "$OMEGA_SEL_TELEMT" -eq 1 ]] && sub_cnt=$((sub_cnt + 1))
    [[ "$OMEGA_SEL_TRUSTTUNNEL" -eq 1 ]] && sub_cnt=$((sub_cnt + 1))

    printf '\n  Итоговая конфигурация протоколов:\n'
    printf '    Xray (VLESS XHTTP + Hysteria 2) : %bвключён (обязательный)%b\n' "$UI_GREEN" "$UI_RESET"
    printf '    NaiveProxy                      : %b%s%b\n' \
        "$( [[ "$OMEGA_SEL_NAIVE" -eq 1 ]] && echo "$UI_GREEN" || echo "$UI_YELLOW" )" \
        "$( [[ "$OMEGA_SEL_NAIVE" -eq 1 ]] && echo "включён" || echo "пропущен" )" "$UI_RESET"
    printf '    AmneziaWG 3.1                   : %b%s%b\n' \
        "$( [[ "$OMEGA_SEL_AWG" -eq 1 ]] && echo "$UI_GREEN" || echo "$UI_YELLOW" )" \
        "$( [[ "$OMEGA_SEL_AWG" -eq 1 ]] && echo "включён" || echo "пропущен" )" "$UI_RESET"
    printf '    TeleMT (Telegram Web Proxy)     : %b%s%b\n' \
        "$( [[ "$OMEGA_SEL_TELEMT" -eq 1 ]] && echo "$UI_GREEN" || echo "$UI_YELLOW" )" \
        "$( [[ "$OMEGA_SEL_TELEMT" -eq 1 ]] && echo "включён" || echo "пропущен" )" "$UI_RESET"
    printf '    Mieru (TCP/UDP)                 : %b%s%b\n' \
        "$( [[ "$OMEGA_SEL_MIERU" -eq 1 ]] && echo "$UI_GREEN" || echo "$UI_YELLOW" )" \
        "$( [[ "$OMEGA_SEL_MIERU" -eq 1 ]] && echo "включён" || echo "пропущен" )" "$UI_RESET"
    printf '    TrustTunnel (HTTP/3 + HTTP/2)   : %b%s%b\n' \
        "$( [[ "$OMEGA_SEL_TRUSTTUNNEL" -eq 1 ]] && echo "$UI_GREEN" || echo "$UI_YELLOW" )" \
        "$( [[ "$OMEGA_SEL_TRUSTTUNNEL" -eq 1 ]] && echo "включён" || echo "пропущен" )" "$UI_RESET"
    printf '    Требуется поддоменов            : %b%d%b (+ 1 основной домен = %d доменов)\n' \
        "$UI_CYAN" "$sub_cnt" "$UI_RESET" "$((sub_cnt + 1))"
}

# Сохранение флагов .protocols в существующий config.json (когда домены переиспользуются)
protocols_save_to_config() {
    [[ -f "$OMEGA_CONFIG_FILE" ]] || return 0
    local p_naive="false" p_awg="false" p_telemt="false" p_mieru="false" p_mtproto="false" p_tt="false" now tmp admin_group
    protocols_is_enabled naive && p_naive="true"
    protocols_is_enabled amneziawg && p_awg="true"
    protocols_is_enabled telemt && p_telemt="true"
    protocols_is_enabled mieru && p_mieru="true"
    protocols_is_enabled telemt_mtproto && p_mtproto="true"
    protocols_is_enabled trusttunnel && p_tt="true"

    admin_group="$(state_get '.init.admin_user' 'root')"
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp="$(mktemp "${OMEGA_ETC_DIR}/.config.XXXXXX")"
    chmod 0640 "$tmp"

    jq \
        --arg now "$now" \
        --argjson pn "$p_naive" \
        --argjson pa "$p_awg" \
        --argjson pt "$p_telemt" \
        --argjson pm "$p_mieru" \
        --argjson pmt "$p_mtproto" \
        --argjson ptt "$p_tt" \
        '.updated_at = $now
        | .protocols = {xray: true, naive: $pn, amneziawg: $pa, telemt: $pt, mieru: $pm, telemt_mtproto: $pmt, trusttunnel: $ptt}
        | (if $pn then . else del(.domains.roles.naive) end)
        | (if $pt then . else del(.domains.roles.telemt) end)
        | (if $ptt then . else del(.domains.roles.trusttunnel) end)' \
        "$OMEGA_CONFIG_FILE" > "$tmp"

    jq empty "$tmp"
    chown "root:${admin_group}" "$tmp" 2>/dev/null || chown root:root "$tmp"
    chmod 0640 "$tmp"
    mv -f "$tmp" "$OMEGA_CONFIG_FILE"
}

_domains_ensure_dns_tools() {
    if command -v dig >/dev/null 2>&1; then
        return 0
    fi
    log_info "domains" "Установка утилиты dig (dnsutils) для точной проверки DNS A/AAAA..."
    DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends dnsutils >/dev/null 2>&1 || \
    DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends bind9-dnsutils >/dev/null 2>&1 || true
}

_domains_validate_fqdn() {
    local fqdn="$1"
    (( ${#fqdn} >= 4 && ${#fqdn} <= 253 )) || return 1
    [[ "$fqdn" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}

_domains_validate_label() {
    local label="$1"
    (( ${#label} >= 1 && ${#label} <= 63 )) || return 1
    [[ "$label" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

# Криптостойкий выбор уникальных нейтральных поддоменов только для активных ролей
_domains_generate_neutral_set() {
    local base_domain="$1"
    local -n _out_map="$2"
    local roles=(xhttp)
    protocols_is_enabled naive && roles+=(naive)
    protocols_is_enabled telemt && roles+=(telemt)
    protocols_is_enabled trusttunnel && roles+=(trusttunnel)
    roles+=(hysteria portal)

    _out_map=()
    local used_prefixes=()
    local role idx prefix suffix candidate u_p dup

    for role in "${roles[@]}"; do
        while true; do
            idx=$(( 16#$(openssl rand -hex 2) % ${#_OMEGA_NEUTRAL_PREFIXES[@]} ))
            prefix="${_OMEGA_NEUTRAL_PREFIXES[$idx]}"
            dup=0
            for u_p in "${used_prefixes[@]}"; do
                [[ "$u_p" == "$prefix" ]] && dup=1 && break
            done
            [[ "$dup" -eq 0 ]] && break
        done
        used_prefixes+=("$prefix")
        suffix="$(secrets_gen_alnum 4 | tr '[:upper:]' '[:lower:]')"
        candidate="${prefix}-${suffix}.${base_domain}"
        _out_map["$role"]="$candidate"
    done
}

# Запрос DNS A-записей (строго по IPv4)
_domains_query_a() {
    local host="$1"
    if command -v dig >/dev/null 2>&1; then
        dig -4 +short +time=4 +tries=2 A "$host" @1.1.1.1 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u
    else
        getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}' | sort -u
    fi
}

# Запрос DNS AAAA-записей (выявление "висящих" IPv6-записей)
_domains_query_aaaa() {
    local host="$1"
    if command -v dig >/dev/null 2>&1; then
        dig -4 +short +time=4 +tries=2 AAAA "$host" @1.1.1.1 2>/dev/null | grep -E '^[0-9a-fA-F:]+$' | sort -u
    else
        getent ahostsv6 "$host" 2>/dev/null | awk '{print $1}' | sort -u
    fi
}

# Pre-flight проверка DNS для базового домена, активных ролей и опционально wildcard *.<base>
domains_verify_dns() {
    local base_domain="$1"
    local expected_ip="$2"
    local check_wildcard="${3:-1}"
    shift 3
    local hosts=("$@")

    _domains_ensure_dns_tools
    log_info "domains" "Pre-flight проверка DNS (ожидаемый IPv4: ${expected_ip}, отсутствие AAAA)..."

    local all_hosts=("$base_domain" "${hosts[@]}")
    if [[ "$check_wildcard" -eq 1 ]]; then
        local probe_host
        probe_host="chk-$(secrets_gen_alnum 6 | tr '[:upper:]' '[:lower:]').${base_domain}"
        all_hosts+=("$probe_host")
    fi

    local has_err=0 h a_recs aaaa_recs
    for h in "${all_hosts[@]}"; do
        a_recs="$(_domains_query_a "$h" | paste -sd ',' -)"
        aaaa_recs="$(_domains_query_aaaa "$h" | paste -sd ',' -)"

        if [[ -z "$a_recs" ]]; then
            log_error "domains" "DNS A-запись отсутствует для: ${h}"
            has_err=1
        elif ! grep -Fqx "$expected_ip" <<< "${a_recs//,/$'\n'}"; then
            log_error "domains" "DNS A-запись для ${h} указывает на [${a_recs}], а ожидается [${expected_ip}]."
            has_err=1
        else
            log_success "domains" "A-запись OK: ${h} -> ${expected_ip}"
        fi

        if [[ -n "$aaaa_recs" ]]; then
            log_error "domains" "Обнаружена AAAA (IPv6) запись для ${h}: [${aaaa_recs}]. Поскольку IPv6 на VPS отключён, удалите AAAA-запись в DNS!"
            has_err=1
        fi
    done

    if [[ "$has_err" -ne 0 ]]; then
        log_warning "domains" "Найдены проблемы DNS. Обновите A-записи (и удалите AAAA) у регистратора/DNS-провайдера."
        return 1
    fi

    log_success "domains" "Все проверки DNS (A-записи, wildcard, отсутствие AAAA) успешно пройдены."
    return 0
}

domains_save_config() {
    local base_domain="$1"
    local xhttp_d="$2"
    local naive_d="$3"
    local telemt_d="$4"
    local hy2_d="$5"
    local portal_d="$6"
    local mode_label="$7"
    local tt_d="${8:-}"

    local p_naive="false" p_awg="false" p_telemt="false" p_mieru="false" p_mtproto="false" p_tt="false"
    protocols_is_enabled naive && p_naive="true"
    protocols_is_enabled amneziawg && p_awg="true"
    protocols_is_enabled telemt && p_telemt="true"
    protocols_is_enabled mieru && p_mieru="true"
    protocols_is_enabled telemt_mtproto && p_mtproto="true"
    protocols_is_enabled trusttunnel && p_tt="true"

    local admin_group tmp now
    admin_group="$(state_get '.init.admin_user' 'root')"
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    mkdir -p "$OMEGA_ETC_DIR"
    tmp="$(mktemp "${OMEGA_ETC_DIR}/.config.XXXXXX")"
    chmod 0640 "$tmp"

    local jq_roles='({xhttp: $xhttp, hysteria: $hy2, portal: $portal}
        + (if $naive != "" then {naive: $naive} else {} end)
        + (if $telemt != "" then {telemt: $telemt} else {} end)
        + (if $tt != "" then {trusttunnel: $tt} else {} end))'

    if [[ -f "$OMEGA_CONFIG_FILE" ]] && jq empty "$OMEGA_CONFIG_FILE" >/dev/null 2>&1; then
        jq \
            --arg now "$now" \
            --arg ip "$OMEGA_PRIMARY_IPV4" \
            --arg base "$base_domain" \
            --arg mode "$mode_label" \
            --arg xhttp "$xhttp_d" \
            --arg naive "$naive_d" \
            --arg telemt "$telemt_d" \
            --arg hy2 "$hy2_d" \
            --arg portal "$portal_d" \
            --arg tt "$tt_d" \
            --argjson pn "$p_naive" \
            --argjson pa "$p_awg" \
            --argjson pt "$p_telemt" \
            --argjson pm "$p_mieru" \
            --argjson pmt "$p_mtproto" \
            --argjson ptt "$p_tt" \
            ".updated_at = \$now
            | .server_ipv4 = \$ip
            | .protocols = {xray: true, naive: \$pn, amneziawg: \$pa, telemt: \$pt, mieru: \$pm, telemt_mtproto: \$pmt, trusttunnel: \$ptt}
            | .domains = {
                base: \$base,
                generation_mode: \$mode,
                roles: ${jq_roles}
            }" "$OMEGA_CONFIG_FILE" > "$tmp"
    else
        jq -n \
            --arg now "$now" \
            --arg ip "$OMEGA_PRIMARY_IPV4" \
            --arg base "$base_domain" \
            --arg mode "$mode_label" \
            --arg xhttp "$xhttp_d" \
            --arg naive "$naive_d" \
            --arg telemt "$telemt_d" \
            --arg hy2 "$hy2_d" \
            --arg portal "$portal_d" \
            --arg tt "$tt_d" \
            --argjson pn "$p_naive" \
            --argjson pa "$p_awg" \
            --argjson pt "$p_telemt" \
            --argjson pm "$p_mieru" \
            --argjson pmt "$p_mtproto" \
            --argjson ptt "$p_tt" \
            "{
                updated_at: \$now,
                server_ipv4: \$ip,
                protocols: {xray: true, naive: \$pn, amneziawg: \$pa, telemt: \$pt, mieru: \$pm, telemt_mtproto: \$pmt, trusttunnel: \$ptt},
                domains: {
                    base: \$base,
                    generation_mode: \$mode,
                    roles: ${jq_roles}
                }
            }" > "$tmp"
    fi

    jq empty "$tmp"
    chown "root:${admin_group}" "$tmp" 2>/dev/null || chown root:root "$tmp"
    chmod 0640 "$tmp"
    mv -f "$tmp" "$OMEGA_CONFIG_FILE"
    log_success "domains" "Конфигурация доменов и протоколов сохранена в ${OMEGA_CONFIG_FILE}."
}

domains_configure_interactive() {
    ui_header "Настройка доменов и нейтральных поддоменов"

    local role_keys=(xhttp)
    local role_titles=("Xray VLESS XHTTP")
    if protocols_is_enabled naive; then
        role_keys+=(naive)
        role_titles+=("NaiveProxy")
    fi
    if protocols_is_enabled telemt; then
        role_keys+=(telemt)
        role_titles+=("TeleMT Web Proxy")
    fi
    if protocols_is_enabled trusttunnel; then
        role_keys+=(trusttunnel)
        role_titles+=("TrustTunnel (HTTP/3 + HTTP/2)")
    fi
    role_keys+=(hysteria portal)
    role_titles+=("Xray Hysteria 2" "Портал конфигураций")

    local sub_count="${#role_keys[@]}"
    local base_domain=""
    while true; do
        printf '%bВведите основной домен (например, example.com): %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r base_domain || return 1
        base_domain="${base_domain,,}"
        base_domain="${base_domain// /}"
        base_domain="${base_domain%.}"
        if _domains_validate_fqdn "$base_domain"; then
            break
        fi
        log_warning "domains" "Некорректный формат домена: '${base_domain}'."
    done

    printf '\nВыберите способ формирования %d нейтральных поддоменов:\n' "$sub_count"
    printf '  1) Автоматическая генерация %d нейтральных корпоративных поддоменов (рекомендуется)\n' "$sub_count"
    printf '  2) Ввести %d поддоменов вручную\n' "$sub_count"

    local sub_choice=""
    while true; do
        printf '%bВаш выбор [1/2, по умолчанию 1]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r sub_choice || return 1
        sub_choice="${sub_choice:-1}"
        [[ "$sub_choice" == "1" || "$sub_choice" == "2" ]] && break
        printf '%bВведите 1 или 2.%b\n' "$UI_YELLOW" "$UI_RESET"
    done

    local -A role_map=()
    local gen_mode="auto"
    local i r_key r_title

    if [[ "$sub_choice" == "1" ]]; then
        while true; do
            _domains_generate_neutral_set "$base_domain" role_map
            printf '\nСгенерированные нейтральные поддомены (%d):\n' "$sub_count"
            for (( i = 0; i < sub_count; i++ )); do
                r_key="${role_keys[$i]}"
                r_title="${role_titles[$i]}"
                printf '  %-20s : %b%s%b\n' "$r_title" "$UI_CYAN" "${role_map[$r_key]}" "$UI_RESET"
            done
            printf '\n'

            if ui_confirm "Использовать эти поддомены? (N — сгенерировать заново)" "Y"; then
                break
            fi
        done
    else
        gen_mode="manual"
        local raw_in fqdn dup existing_k
        printf '\nМожно вводить короткое имя (например, docs-01 -> docs-01.%s) или полный FQDN.\n' "$base_domain"
        for (( i = 0; i < sub_count; i++ )); do
            r_key="${role_keys[$i]}"
            r_title="${role_titles[$i]}"
            while true; do
                printf '%bПоддомен для [%s]: %b' "$UI_BOLD" "$r_title" "$UI_RESET"
                IFS= read -r raw_in || return 1
                raw_in="${raw_in,,}"
                raw_in="${raw_in// /}"
                raw_in="${raw_in%.}"

                if [[ "$raw_in" == *.* ]]; then
                    fqdn="$raw_in"
                else
                    if ! _domains_validate_label "$raw_in"; then
                        log_warning "domains" "Некорректная метка поддомена '${raw_in}'."
                        continue
                    fi
                    fqdn="${raw_in}.${base_domain}"
                fi

                if ! _domains_validate_fqdn "$fqdn"; then
                    log_warning "domains" "Некорректный FQDN: '${fqdn}'."
                    continue
                fi

                if [[ "$fqdn" == "$base_domain" ]]; then
                    log_warning "domains" "Поддомен роли не должен совпадать с корневым доменом '${base_domain}'."
                    continue
                fi

                dup=0
                for existing_k in "${!role_map[@]}"; do
                    if [[ "${role_map[$existing_k]}" == "$fqdn" ]]; then
                        dup=1
                        break
                    fi
                done
                if [[ "$dup" -eq 1 ]]; then
                    log_warning "domains" "Домен '${fqdn}' уже назначен другой роли. Каждый сервис требует уникальный поддомен."
                    continue
                fi

                if [[ "$fqdn" =~ $_OMEGA_FORBIDDEN_SUBDOMAIN_RE ]]; then
                    log_warning "domains" "Имя '${fqdn}' содержит маркер прокси/VPN. По требованиям ТЗ имена должны быть нейтральными."
                    if ! ui_confirm "Всё равно оставить '${fqdn}'?" "N"; then
                        continue
                    fi
                fi

                role_map["$r_key"]="$fqdn"
                break
            done
        done
    fi

    # Проверка DNS перед сохранением (только активные поддомены)
    local all_subs=()
    for (( i = 0; i < sub_count; i++ )); do
        r_key="${role_keys[$i]}"
        all_subs+=("${role_map[$r_key]}")
    done

    while true; do
        if domains_verify_dns "$base_domain" "$OMEGA_PRIMARY_IPV4" 1 "${all_subs[@]}"; then
            break
        fi
        printf '\n'
        if ui_confirm "Повторить проверку DNS сейчас? (N — продолжить без прохождения DNS, НЕ рекомендуется)" "Y"; then
            continue
        else
            log_warning "domains" "Пользователь продолжил при непройденной проверке DNS. Получение TLS-сертификата может завершиться ошибкой."
            break
        fi
    done

    domains_save_config \
        "$base_domain" \
        "${role_map[xhttp]}" \
        "${role_map[naive]:-}" \
        "${role_map[telemt]:-}" \
        "${role_map[hysteria]}" \
        "${role_map[portal]}" \
        "$gen_mode" \
        "${role_map[trusttunnel]:-}"
}
