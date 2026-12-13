#!/usr/bin/env bash
# Omega_Proxy — Этап 6 (v1.0.0-rc3): Изолированный модуль Mieru (mita server, TCP/UDP, DIRECT или Xray SOCKS5)

: "${OMEGA_MIERU_BIN:=/usr/local/bin/mita}"
: "${OMEGA_MIERU_ETC_DIR:=/etc/mita}"
: "${OMEGA_MIERU_SOCK:=/run/mita/mita.sock}"
: "${OMEGA_MIERU_NFT_FILE:=/etc/nftables.d/tables/40-mieru.nft}"
: "${OMEGA_MIERU_UNIT:=/etc/systemd/system/mita.service}"
: "${OMEGA_MIERU_USER:=mita}"

_MIERU_TMP_DIR=""

_mieru_cleanup_tmp() {
    if [[ -n "$_MIERU_TMP_DIR" && -d "$_MIERU_TMP_DIR" ]]; then
        rm -rf "$_MIERU_TMP_DIR"
        _MIERU_TMP_DIR=""
    fi
}

_mieru_cli() {
    MITA_UDS_PATH="$OMEGA_MIERU_SOCK" "$OMEGA_MIERU_BIN" "$@"
}

_mieru_ensure_user_and_dirs() {
    if ! id -u "$OMEGA_MIERU_USER" >/dev/null 2>&1; then
        useradd --system --home-dir "$OMEGA_MIERU_ETC_DIR" --no-create-home \
            --shell /usr/sbin/nologin --user-group "$OMEGA_MIERU_USER"
        log_info "mieru" "Создан системный пользователь '${OMEGA_MIERU_USER}' (без shell)."
    fi

    mkdir -p "$OMEGA_MIERU_ETC_DIR"
    chown "root:${OMEGA_MIERU_USER}" "$OMEGA_MIERU_ETC_DIR"
    chmod 0770 "$OMEGA_MIERU_ETC_DIR"
    find "$OMEGA_MIERU_ETC_DIR" -maxdepth 1 -type f \
        -exec chown "${OMEGA_MIERU_USER}:${OMEGA_MIERU_USER}" {} + 2>/dev/null || true
}

_mieru_check_time_sync() {
    if ! command -v timedatectl >/dev/null 2>&1; then
        return 0
    fi
    local synced
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
    if [[ "$synced" != "yes" ]]; then
        log_warning "mieru" "Системное время не синхронизировано по NTP (критично для XChaCha20-Poly1305 в Mieru)."
        systemctl enable --now systemd-timesyncd.service >/dev/null 2>&1 || true
        sleep 2
        synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
        if [[ "$synced" == "yes" ]]; then
            log_success "mieru" "Синхронизация времени NTP активирована."
        else
            log_warning "mieru" "Убедитесь, что системные часы сервера и клиента синхронизированы с точностью до 1 минуты."
        fi
    fi
}

_mieru_reload_firewall() {
    if ! nft -c -f "$OMEGA_NFT_CONF" >/dev/null 2>&1; then
        return 1
    fi
    systemctl reload nftables.service 2>/dev/null || systemctl restart nftables.service || return 1
    if systemctl is-active --quiet fail2ban.service 2>/dev/null; then
        systemctl reload fail2ban.service 2>/dev/null || systemctl restart fail2ban.service || true
    fi
    return 0
}

# Возвращает сохранённый диапазон (или одиночный порт из rc4) для tcp|udp
_mieru_get_port_spec() {
    local proto="$1"
    local val=""
    if [[ "$proto" == "tcp" ]]; then
        val="$(secrets_get '.mieru.tcp_port_range')"
        if [[ -z "$val" || "$val" == "null" ]]; then
            val="$(secrets_get '.mieru.tcp_port')"
        fi
    else
        val="$(secrets_get '.mieru.udp_port_range')"
        if [[ -z "$val" || "$val" == "null" ]]; then
            val="$(secrets_get '.mieru.udp_port')"
        fi
    fi
    [[ "$val" == "null" ]] && val=""
    printf '%s' "$val"
}

# Парсит спецификацию порта ("START-END" шириной 2..100 или одиночный "PORT") -> "START END"
_mieru_parse_port_spec() {
    local spec="$1"
    local require_range="${2:-0}"
    local s="" e="" width=0

    if [[ "$spec" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        s="${BASH_REMATCH[1]}"
        e="${BASH_REMATCH[2]}"
        (( s >= 1025 && e <= 65535 && s < e )) || return 1
        width=$(( e - s + 1 ))
        (( width >= 2 && width <= 100 )) || return 1
        printf '%s %s' "$s" "$e"
        return 0
    fi

    if [[ "$require_range" -eq 0 && "$spec" =~ ^[0-9]+$ ]]; then
        s="$spec"
        (( s >= 1025 && s <= 65535 )) || return 1
        printf '%s %s' "$s" "$s"
        return 0
    fi

    return 1
}

# Проверка отсутствия конфликтов всего диапазона со службами ОС, Omega_Proxy и другим диапазоном Mieru
_mieru_range_is_available() {
    local spec="$1"
    local other_spec="${2:-}"
    local allow_self="${3:-0}"
    local require_range="${4:-0}"

    local parsed s e
    parsed="$(_mieru_parse_port_spec "$spec" "$require_range")" || return 1
    read -r s e <<< "$parsed"

    if [[ -n "$other_spec" && "$other_spec" != "0" ]]; then
        local op os oe
        op="$(_mieru_parse_port_spec "$other_spec" 0)" || return 1
        read -r os oe <<< "$op"
        if (( s <= oe && os <= e )); then
            return 1
        fi
    fi

    local ssh_p="" awg_p="" mt_p=""
    ssh_p="$(state_get '.init.ssh_port' '22' 2>/dev/null)" || ssh_p="22"
    awg_p="$(secrets_get '.amneziawg.port' 2>/dev/null)" || awg_p=""
    mt_p="$(secrets_get '.telemt_mtproto.port' 2>/dev/null)" || mt_p=""

    local reserved_list=(22 53 80 443 2019 2398 5355 8080 8081 9090 9091 10443)
    local rp
    for rp in "$ssh_p" "$awg_p" "$mt_p"; do
        if [[ "$rp" =~ ^[0-9]+$ ]]; then
            reserved_list+=("$rp")
        fi
    done

    for rp in "${reserved_list[@]}"; do
        if (( rp >= s && rp <= e )); then
            return 1
        fi
    done

    local live_lines="" live_ports="" lp
    if [[ "$allow_self" -eq 1 ]]; then
        live_lines="$(ss -H -tulnp 2>/dev/null | grep -v '"mita"' || true)"
    else
        live_lines="$(ss -H -tuln 2>/dev/null || true)"
    fi
    live_ports="$(awk '{print $5}' <<< "$live_lines" | sed -nE 's/.*:([0-9]+)$/\1/p' | sort -un)"

    while IFS= read -r lp; do
        [[ "$lp" =~ ^[0-9]+$ ]] || continue
        if (( lp >= s && lp <= e )); then
            return 1
        fi
    done <<< "$live_ports"

    if declare -F ui_is_reserved_port >/dev/null 2>&1; then
        local p
        for (( p = s; p <= e; p++ )); do
            if ui_is_reserved_port "$p"; then
                return 1
            fi
        done
    fi

    return 0
}

_mieru_port_is_available() {
    local p="$1"
    local other_p="${2:-}"
    _mieru_range_is_available "$p" "$other_p" 0 0
}

# Автоподбор свободного блока (по умолчанию 20 портов) вне ephemeral-диапазона Linux (32768-60999)
# TCP: 20000-25999, UDP: 26000-31999
_mieru_pick_random_range() {
    local proto="${1:-tcp}"
    local other_spec="${2:-}"
    local size="${3:-20}"
    local base_min=20000 base_max=25999

    if [[ "$proto" == "udp" ]]; then
        base_min=26000
        base_max=31999
    fi

    local span=$(( base_max - base_min - size + 2 ))
    (( span > 0 )) || return 1

    local tries=0 offset cand_s cand_e cand_spec
    while (( tries < 120 )); do
        offset=$(( 16#$(openssl rand -hex 2) % span ))
        cand_s=$(( base_min + offset ))
        cand_e=$(( cand_s + size - 1 ))
        cand_spec="${cand_s}-${cand_e}"
        if _mieru_range_is_available "$cand_spec" "$other_spec" 0 1; then
            printf '%s' "$cand_spec"
            return 0
        fi
        tries=$((tries + 1))
    done
    return 1
}

# shellcheck disable=SC2120
_mieru_choose_transport_and_ports() {
    local reconfigure="${1:-0}"
    local cur_transport cur_tcp cur_udp
    cur_transport="$(secrets_get '.mieru.transport')"
    cur_tcp="$(_mieru_get_port_spec tcp)"
    cur_udp="$(_mieru_get_port_spec udp)"

    if [[ "$reconfigure" != "1" ]]         && [[ -n "$cur_transport" && "$cur_transport" != "null" ]]         && { [[ -n "$cur_tcp" ]] || [[ -n "$cur_udp" ]]; }; then
        log_info "mieru" "Используются сохранённые параметры транспорта Mieru: ${cur_transport} (TCP=${cur_tcp:-нет}, UDP=${cur_udp:-нет})."
        return 0
    fi

    ui_header "Настройка транспорта и диапазонов портов Mieru"
    printf 'Выберите транспортный режим Mieru:\n'
    printf '  1) TCP + UDP (два непересекающихся диапазона портов — рекомендуется)\n'
    printf '  2) Только TCP\n'
    printf '  3) Только UDP\n'

    local t_choice="" transport="TCP+UDP"
    while true; do
        printf '%bВаш выбор [1-3, по умолчанию 1]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r t_choice || return 1
        t_choice="${t_choice:-1}"
        case "$t_choice" in
            1) transport="TCP+UDP"; break ;;
            2) transport="TCP"; break ;;
            3) transport="UDP"; break ;;
            *) printf '%bВведите 1, 2 или 3.%b\n' "$UI_YELLOW" "$UI_RESET" ;;
        esac
    done

    local tcp_spec="" udp_spec="" raw_in="" def_r=""
    if [[ "$transport" == "TCP+UDP" || "$transport" == "TCP" ]]; then
        def_r="$(_mieru_pick_random_range tcp "" 20)" || return 1
        while true; do
            printf '%bДиапазон портов TCP для Mieru [START-END, 2-100 портов, Enter = %s]: %b' "$UI_BOLD" "$def_r" "$UI_RESET"
            IFS= read -r raw_in || return 1
            raw_in="${raw_in:-$def_r}"
            if _mieru_range_is_available "$raw_in" "" 1 1; then
                tcp_spec="$raw_in"
                break
            fi
            log_warning "mieru" "Диапазон '${raw_in}' некорректен (нужно START-END, 2..100 портов в 1025..65535) или пересекается с занятым портом."
        done
    fi

    if [[ "$transport" == "TCP+UDP" || "$transport" == "UDP" ]]; then
        def_r="$(_mieru_pick_random_range udp "${tcp_spec}" 20)" || return 1
        while true; do
            printf '%bДиапазон портов UDP для Mieru [START-END, 2-100 портов, Enter = %s]: %b' "$UI_BOLD" "$def_r" "$UI_RESET"
            IFS= read -r raw_in || return 1
            raw_in="${raw_in:-$def_r}"
            if _mieru_range_is_available "$raw_in" "${tcp_spec}" 1 1; then
                udp_spec="$raw_in"
                break
            fi
            log_warning "mieru" "Диапазон '${raw_in}' некорректен (нужно START-END, 2..100 портов в 1025..65535) или пересекается с TCP/занятым портом."
        done
    fi

    secrets_update_jq '
        .mieru.transport = $tr
        | .mieru.tcp_port_range = (if $tp != "" then $tp else null end)
        | .mieru.udp_port_range = (if $up != "" then $up else null end)
        | .mieru.tcp_port = (if ($tp | test("^[0-9]+$")) then ($tp | tonumber) else null end)
        | .mieru.udp_port = (if ($up | test("^[0-9]+$")) then ($up | tonumber) else null end)
    ' --arg tr "$transport" --arg tp "$tcp_spec" --arg up "$udp_spec"
}

_mieru_choose_egress_policy() {
    local cur_egress
    cur_egress="$(secrets_get '.mieru.egress_mode')"
    if [[ "$cur_egress" == "direct" || "$cur_egress" == "xray_socks5" ]]; then
        log_info "mieru" "Используется сохранённая политика исходящего трафика Mieru: ${cur_egress}."
        return 0
    fi

    ui_header "Выбор политики исходящего трафика (Egress) для Mieru"
    printf 'Выберите маршрут выхода трафика с сервера:\n'
    printf '  1) DIRECT       — прямой выход в интернет (100%% независимость от Xray) [по умолчанию]\n'
    printf '  2) Xray SOCKS5  — через локальный Xray 127.0.0.1:10443 (действует BLOCK РФ)\n'

    local e_choice="" e_mode="direct"
    while true; do
        printf '%bВаш выбор [1/2, по умолчанию 1]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r e_choice || return 1
        e_choice="${e_choice:-1}"
        case "$e_choice" in
            1) e_mode="direct"; break ;;
            2) e_mode="xray_socks5"; break ;;
            *) printf '%bВведите 1 или 2.%b\n' "$UI_YELLOW" "$UI_RESET" ;;
        esac
    done

    secrets_update_jq '.mieru.egress_mode = $em' --arg em "$e_mode"
    log_success "mieru" "Выбрана политика egress для Mieru: ${e_mode}."
}

# Загрузка официального .deb пакета mita, проверка SHA-256 и извлечение бинарника (Вариант 1)
mieru_install_binary() {
    trap '_mieru_cleanup_tmp' RETURN

    local force="${1:-0}"
    if [[ "$force" -ne 1 && -x "$OMEGA_MIERU_BIN" ]]; then
        local cur_ver
        cur_ver="$(state_get '.components.mieru.version' '')"
        if [[ -n "$cur_ver" ]]; then
            log_info "mieru" "Бинарник mita (${cur_ver}) уже установлен в ${OMEGA_MIERU_BIN} — пропуск."
            return 0
        fi
    fi

    local arch deb_arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64)  deb_arch="amd64" ;;
        aarch64) deb_arch="arm64" ;;
        *)
            log_error "mieru" "Неподдерживаемая архитектура: ${arch}"
            return 1
            ;;
    esac

    if ! command -v dpkg-deb >/dev/null 2>&1; then
        log_error "mieru" "Утилита dpkg-deb не найдена в системе."
        return 1
    fi

    _mieru_cleanup_tmp
    _MIERU_TMP_DIR="$(mktemp -d /tmp/omega-mieru-dl.XXXXXX)"

    log_info "mieru" "Получение данных о последнем официальном релизе enfein/mieru..."
    local rel_json tag ver deb_name sha_name deb_url sha_url
    rel_json="$(curl -4 -fsSL --retry 3 --retry-delay 2 --max-time 20 \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/enfein/mieru/releases/latest" 2>/dev/null || true)"

    if [[ -z "$rel_json" ]]; then
        log_error "mieru" "Не удалось получить метаданные релиза enfein/mieru с GitHub API."
        return 1
    fi

    tag="$(jq -r '.tag_name // empty' <<< "$rel_json")"
    ver="${tag#v}"
    if [[ -z "$ver" ]]; then
        log_error "mieru" "Не удалось определить версию релиза enfein/mieru."
        return 1
    fi

    deb_name="mita_${ver}_${deb_arch}.deb"
    sha_name="${deb_name}.sha256.txt"
    deb_url="$(jq -r --arg n "$deb_name" 'first(.assets[] | select(.name == $n) | .browser_download_url) // empty' <<< "$rel_json")"
    sha_url="$(jq -r --arg n "$sha_name" 'first(.assets[] | select(.name == $n) | .browser_download_url) // empty' <<< "$rel_json")"

    if [[ -z "$deb_url" || -z "$sha_url" ]]; then
        log_error "mieru" "В релизе ${tag} не найдены файлы ${deb_name} или ${sha_name}."
        return 1
    fi

    log_info "mieru" "Загрузка ${deb_name} и контрольной суммы SHA-256..."
    if ! curl -4 -fsSL --retry 3 --retry-delay 2 --max-time 60 "$deb_url" -o "${_MIERU_TMP_DIR}/${deb_name}" \
        || ! curl -4 -fsSL --retry 3 --retry-delay 2 --max-time 20 "$sha_url" -o "${_MIERU_TMP_DIR}/${sha_name}"; then
        log_error "mieru" "Ошибка загрузки пакета ${deb_name} с GitHub Releases."
        return 1
    fi

    local expected_sha actual_sha
    expected_sha="$(awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9a-fA-F]{64}$/) {print tolower($i); exit}}' "${_MIERU_TMP_DIR}/${sha_name}")"
    actual_sha="$(sha256sum "${_MIERU_TMP_DIR}/${deb_name}" | awk '{print $1}')"

    if [[ -z "$expected_sha" || "$expected_sha" != "$actual_sha" ]]; then
        log_error "mieru" "Несовпадение SHA-256 для ${deb_name}! Ожидалось: ${expected_sha:-пусто}, получено: ${actual_sha}"
        return 1
    fi
    log_success "mieru" "Контрольная сумма SHA-256 для ${deb_name} подтверждена."

    mkdir -p "${_MIERU_TMP_DIR}/extract"
    if ! dpkg-deb -x "${_MIERU_TMP_DIR}/${deb_name}" "${_MIERU_TMP_DIR}/extract"; then
        log_error "mieru" "Ошибка распаковки ${deb_name} через dpkg-deb."
        return 1
    fi

    local extracted_bin=""
    if [[ -f "${_MIERU_TMP_DIR}/extract/usr/bin/mita" ]]; then
        extracted_bin="${_MIERU_TMP_DIR}/extract/usr/bin/mita"
    elif [[ -f "${_MIERU_TMP_DIR}/extract/usr/local/bin/mita" ]]; then
        extracted_bin="${_MIERU_TMP_DIR}/extract/usr/local/bin/mita"
    else
        extracted_bin="$(find "${_MIERU_TMP_DIR}/extract" -type f -name 'mita' -print -quit 2>/dev/null || true)"
    fi

    if [[ -z "$extracted_bin" || ! -s "$extracted_bin" ]]; then
        log_error "mieru" "Внутри ${deb_name} не найден исполняемый файл mita."
        return 1
    fi

    local bin_sha
    bin_sha="$(sha256sum "$extracted_bin" | awk '{print $1}')"
    install -m 0755 -o root -g root "$extracted_bin" "$OMEGA_MIERU_BIN"
    state_update_jq '.components.mieru = ((.components.mieru // {}) + {version: $v, deb_sha256: $ds, bin_sha256: $bs, source: "enfein/mieru"})' \
        --arg v "$tag" --arg ds "$actual_sha" --arg bs "$bin_sha"

    log_success "mieru" "Бинарник mita ${tag} установлен в ${OMEGA_MIERU_BIN}."
}

_mieru_render_server_json() {
    local out_file="$1"
    local m_user m_pass m_tr m_tcp m_udp m_mtu m_egress
    m_user="$(secrets_get '.mieru.user')"
    m_pass="$(secrets_get '.mieru.password')"
    m_tr="$(secrets_get '.mieru.transport')"
    m_tcp="$(_mieru_get_port_spec tcp)"
    m_udp="$(_mieru_get_port_spec udp)"
    m_mtu="$(secrets_get '.mieru.mtu')"
    m_egress="$(secrets_get '.mieru.egress_mode')"
    [[ -z "$m_mtu" || "$m_mtu" == "null" ]] && m_mtu="1400"
    [[ -z "$m_egress" || "$m_egress" == "null" ]] && m_egress="direct"

    if [[ -z "$m_user" || -z "$m_pass" ]] || { [[ -z "$m_tcp" ]] && [[ -z "$m_udp" ]]; }; then
        log_error "mieru" "Неполные учётные данные или порты Mieru в ${OMEGA_SECRETS_FILE}."
        return 1
    fi

    local s_user="" s_pass=""
    if [[ "$m_egress" == "xray_socks5" ]]; then
        secrets_ensure_xray_socks || return 1
        s_user="$(secrets_get '.xray_socks.user')"
        s_pass="$(secrets_get '.xray_socks.pass')"
        if [[ -z "$s_user" || -z "$s_pass" ]]; then
            log_error "mieru" "Не найдены учётные данные локального Xray SOCKS5 для egress Mieru."
            return 1
        fi
    fi

    (
        umask 077
        jq -n \
            --arg user "$m_user" \
            --arg pass "$m_pass" \
            --arg tr "$m_tr" \
            --arg tcp "$m_tcp" \
            --arg udp "$m_udp" \
            --argjson mtu "$m_mtu" \
            --arg egress "$m_egress" \
            --arg su "$s_user" \
            --arg sp "$s_pass" '
            {
                portBindings: (
                    (if ($tcp != "" and ($tr == "TCP+UDP" or $tr == "TCP")) then
                        [if ($tcp | contains("-")) then {portRange: $tcp, protocol: "TCP"} else {port: ($tcp | tonumber), protocol: "TCP"} end]
                    else [] end)
                    +
                    (if ($udp != "" and ($tr == "TCP+UDP" or $tr == "UDP")) then
                        [if ($udp | contains("-")) then {portRange: $udp, protocol: "UDP"} else {port: ($udp | tonumber), protocol: "UDP"} end]
                    else [] end)
                ),
                users: [
                    {
                        name: $user,
                        password: $pass,
                        allowPrivateIP: false,
                        allowLoopbackIP: false
                    }
                ],
                mtu: $mtu,
                loggingLevel: "INFO",
                listenIPAddress: "0.0.0.0",
                dns: {
                    dualStack: "ONLY_IPv4"
                }
            }
            + (if $egress == "xray_socks5" then {
                egress: {
                    proxies: [
                        {
                            name: "xray-socks5",
                            protocol: "SOCKS5_PROXY_PROTOCOL",
                            host: "127.0.0.1",
                            port: 10443,
                            socks5Authentication: {
                                user: $su,
                                password: $sp
                            }
                        }
                    ],
                    rules: [
                        {
                            ipRanges: ["*"],
                            domainNames: ["*"],
                            action: "PROXY",
                            proxyNames: ["xray-socks5"]
                        }
                    ]
                }
            } else {} end)
        ' > "$out_file"
    )
    jq empty "$out_file"
}

_mieru_apply_firewall() {
    local m_tr m_tcp m_udp
    m_tr="$(secrets_get '.mieru.transport')"
    m_tcp="$(_mieru_get_port_spec tcp)"
    m_udp="$(_mieru_get_port_spec udp)"

    local rules=()
    if [[ -n "$m_tcp" && ( "$m_tr" == "TCP+UDP" || "$m_tr" == "TCP" ) ]]; then
        rules+=("tcp dport ${m_tcp} accept")
    fi
    if [[ -n "$m_udp" && ( "$m_tr" == "TCP+UDP" || "$m_tr" == "UDP" ) ]]; then
        rules+=("udp dport ${m_udp} accept")
    fi

    if (( ${#rules[@]} == 0 )); then
        log_error "mieru" "Не заданы порты Mieru для открытия в nftables."
        return 1
    fi

    local nft_dir tmp_nft tmp_conf live_chain r missing=0
    nft_dir="$(dirname "$OMEGA_MIERU_NFT_FILE")"
    mkdir -p "$nft_dir"
    chmod 0750 "$nft_dir"
    chown root:root "$nft_dir"
    if [[ ! -f "${nft_dir}/00-keep.nft" ]]; then
        printf '# Omega_Proxy — модульные таблицы nftables (AmneziaWG, Mieru, TeleMT MTProto)\n' > "${nft_dir}/00-keep.nft"
        chmod 0640 "${nft_dir}/00-keep.nft"
        chown root:root "${nft_dir}/00-keep.nft"
    fi
    if [[ -f "$OMEGA_NFT_CONF" ]] && ! grep -Fq 'include "/etc/nftables.d/tables/*.nft"' "$OMEGA_NFT_CONF"; then
        tmp_conf="$(mktemp "${OMEGA_NFT_DIR}/.nftables.conf.XXXXXX")" || return 1
        cp -a "$OMEGA_NFT_CONF" "$tmp_conf"
        printf '\n# Модульные таблицы протоколов (AmneziaWG, Mieru, TeleMT MTProto)\ninclude "/etc/nftables.d/tables/*.nft"\n' >> "$tmp_conf"
        chmod 0640 "$tmp_conf"
        chown root:root "$tmp_conf"
        if ! nft -c -f "$tmp_conf" >/dev/null 2>&1; then
            rm -f "$tmp_conf"
            log_error "mieru" "Ошибка проверки ${OMEGA_NFT_CONF} при добавлении include tables/*.nft."
            return 1
        fi
        mv -f "$tmp_conf" "$OMEGA_NFT_CONF"
    fi

    # Удаляем устаревший путь, если остался от предыдущей ревизии
    if [[ "$OMEGA_MIERU_NFT_FILE" != "${OMEGA_NFT_DIR}/40-mieru.nft" && -f "${OMEGA_NFT_DIR}/40-mieru.nft" ]]; then
        rm -f "${OMEGA_NFT_DIR}/40-mieru.nft"
    fi

    tmp_nft="$(mktemp "${nft_dir}/.40-mieru.XXXXXX")"
    {
        printf '# Omega_Proxy — изолированные правила firewall для Mieru\n'
        printf 'table inet omega_filter {\n'
        printf '    chain input {\n'
        for r in "${rules[@]}"; do
            printf '        %s\n' "$r"
        done
        printf '    }\n'
        printf '}\n'
    } > "$tmp_nft"
    chmod 0640 "$tmp_nft"
    chown root:root "$tmp_nft"
    mv -f "$tmp_nft" "$OMEGA_MIERU_NFT_FILE"

    if ! _mieru_reload_firewall; then
        rm -f "$OMEGA_MIERU_NFT_FILE"
        log_error "mieru" "Ошибка проверки/применения ${OMEGA_NFT_CONF} после добавления ${OMEGA_MIERU_NFT_FILE}."
        return 1
    fi

    live_chain="$(nft -n list chain inet omega_filter input 2>/dev/null || true)"
    for r in "${rules[@]}"; do
        if ! grep -Fq "$r" <<< "$live_chain"; then
            log_error "mieru" "Правило '${r}' не обнаружено в активной цепочке inet omega_filter input."
            missing=1
        fi
    done
    if [[ "$missing" -ne 0 ]]; then
        rm -f "$OMEGA_MIERU_NFT_FILE"
        _mieru_reload_firewall || true
        return 1
    fi

    log_success "mieru" "Порты Mieru открыты в ${OMEGA_MIERU_NFT_FILE} и подтверждены в активном ruleset (Fail2ban синхронизирован)."
}

_mieru_install_systemd_unit() {
    cat > "$OMEGA_MIERU_UNIT" <<EOF
[Unit]
Description=Omega_Proxy Mieru Proxy Server (mita)
Documentation=https://github.com/enfein/mieru
After=network-online.target time-sync.target
Wants=network-online.target

[Service]
Type=simple
User=${OMEGA_MIERU_USER}
Group=${OMEGA_MIERU_USER}
RuntimeDirectory=mita
RuntimeDirectoryMode=0750
Environment=MITA_UDS_PATH=${OMEGA_MIERU_SOCK}
ExecStart=${OMEGA_MIERU_BIN} run
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=true
ProtectSystem=full
ReadWritePaths=${OMEGA_MIERU_ETC_DIR}
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$OMEGA_MIERU_UNIT"
    systemctl daemon-reload
}

_mieru_rollback_install() {
    local reason="$1"
    local had_unit="$2"
    local had_nft="$3"
    local had_pb="$4"

    tx_rollback "$reason"

    if [[ "$had_unit" -eq 0 ]]; then
        systemctl stop mita.service 2>/dev/null || true
        systemctl disable mita.service 2>/dev/null || true
        rm -f "$OMEGA_MIERU_UNIT"
        systemctl daemon-reload
    fi
    if [[ "$had_pb" -eq 0 ]]; then
        rm -f "${OMEGA_MIERU_ETC_DIR}/server.conf.pb" "${OMEGA_MIERU_ETC_DIR}/metrics.pb"
    fi
    if [[ "$had_nft" -eq 0 && -f "$OMEGA_MIERU_NFT_FILE" ]]; then
        rm -f "$OMEGA_MIERU_NFT_FILE"
        _mieru_reload_firewall || true
    fi
}

_mieru_verify_port_spec() {
    local proto="$1"
    local spec="$2"
    local parsed s e expected bound=0 lp ss_out=""
    parsed="$(_mieru_parse_port_spec "$spec" 0)" || return 1
    read -r s e <<< "$parsed"
    expected=$(( e - s + 1 ))

    if [[ "$proto" == "tcp" ]]; then
        tx_verify_tcp_port "$s" || return 1
        tx_verify_tcp_port "$e" || return 1
        ss_out="$(ss -H -tln 2>/dev/null | awk '{print $4}' | sed -nE 's/.*:([0-9]+)$/\1/p' | sort -un)"
    else
        tx_verify_udp_port "$s" || return 1
        tx_verify_udp_port "$e" || return 1
        ss_out="$(ss -H -uln 2>/dev/null | awk '{print $4}' | sed -nE 's/.*:([0-9]+)$/\1/p' | sort -un)"
    fi

    while IFS= read -r lp; do
        [[ -z "$lp" ]] && continue
        if (( lp >= s && lp <= e )); then
            bound=$((bound + 1))
        fi
    done <<< "$ss_out"

    (( bound >= expected ))
}

_mieru_verify_ready() {
    local m_tr m_tcp m_udp
    m_tr="$(secrets_get '.mieru.transport')"
    m_tcp="$(_mieru_get_port_spec tcp)"
    m_udp="$(_mieru_get_port_spec udp)"

    local wait_i=0 ready=0 st_out=""
    while (( wait_i < 15 )); do
        if systemctl is-active --quiet mita.service && [[ -S "$OMEGA_MIERU_SOCK" ]]; then
            st_out="$(_mieru_cli status 2>/dev/null || true)"
            if grep -Fq 'RUNNING' <<< "$st_out"; then
                local ports_ok=1
                if [[ -n "$m_tcp" && ( "$m_tr" == "TCP+UDP" || "$m_tr" == "TCP" ) ]]; then
                    _mieru_verify_port_spec tcp "$m_tcp" || ports_ok=0
                fi
                if [[ -n "$m_udp" && ( "$m_tr" == "TCP+UDP" || "$m_tr" == "UDP" ) ]]; then
                    _mieru_verify_port_spec udp "$m_udp" || ports_ok=0
                fi
                if [[ "$ports_ok" -eq 1 ]]; then
                    ready=1
                    break
                fi
            fi
        fi
        sleep 1
        wait_i=$((wait_i + 1))
    done

    [[ "$ready" -eq 1 ]]
}

# Генерация официальной ссылки mierus:// для портала, сводки и подписки Karing
mieru_build_mierus_uri() {
    local pub_ip="${1:-}"
    if [[ -z "$pub_ip" ]]; then
        pub_ip="$(jq -r '.server_ipv4 // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"
    fi
    local m_user m_pass m_tr m_tcp m_udp m_mtu
    m_user="$(secrets_get '.mieru.user')"
    m_pass="$(secrets_get '.mieru.password')"
    m_tr="$(secrets_get '.mieru.transport')"
    m_tcp="$(_mieru_get_port_spec tcp)"
    m_udp="$(_mieru_get_port_spec udp)"
    m_mtu="$(secrets_get '.mieru.mtu')"
    [[ -z "$m_mtu" || "$m_mtu" == "null" ]] && m_mtu="1400"

    [[ -n "$pub_ip" && -n "$m_user" && -n "$m_pass" ]] || return 1

    python3 - "$pub_ip" "$m_user" "$m_pass" "$m_tr" "$m_tcp" "$m_udp" "$m_mtu" <<'PYEOF'
import sys
import urllib.parse

ip, user, pwd, tr, tcp_p, udp_p, mtu = sys.argv[1:8]
q_u = urllib.parse.quote(user, safe="")
q_p = urllib.parse.quote(pwd, safe="")

def build_one(port_val: str, proto: str, name: str) -> str:
    params = [
        ("mtu", str(mtu)),
        ("multiplexing", "MULTIPLEXING_LOW"),
        ("port", str(port_val)),
        ("profile", name),
        ("protocol", proto),
    ]
    return f"mierus://{q_u}:{q_p}@{ip}?{urllib.parse.urlencode(params)}#{name}"

out = []
if tcp_p and tr in ("TCP+UDP", "TCP"):
    out.append(build_one(tcp_p, "TCP", "Omega-Mieru-TCP"))
if udp_p and tr in ("TCP+UDP", "UDP"):
    out.append(build_one(udp_p, "UDP", "Omega-Mieru-UDP"))
print("\n".join(out))
PYEOF
}

# Установка и настройка изолированного стека Mieru
# shellcheck disable=SC2120
mieru_install_and_configure() {
    local reconfigure_ports="${1:-0}"
    _mieru_check_time_sync
    _mieru_ensure_user_and_dirs
    secrets_ensure_mieru || return 1
    _mieru_choose_transport_and_ports "$reconfigure_ports" || return 1
    _mieru_choose_egress_policy || return 1
    mieru_install_binary 0 || return 1

    local had_unit=0 had_nft=0 had_pb=0
    [[ -f "$OMEGA_MIERU_UNIT" ]] && had_unit=1
    [[ -f "$OMEGA_MIERU_NFT_FILE" ]] && had_nft=1
    [[ -f "${OMEGA_MIERU_ETC_DIR}/server.conf.pb" ]] && had_pb=1

    tx_begin "install-mieru" "mita" || return 1
    local st_dir st_json
    st_dir="$(tx_stage_dir)"
    if [[ -z "$st_dir" || ! -d "$st_dir" ]]; then
        _mieru_rollback_install "Отсутствует staging-каталог транзакции" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi
    st_json="${st_dir}/server.conf.json"

    if ! _mieru_render_server_json "$st_json"; then
        _mieru_rollback_install "Ошибка формирования конфигурации Mieru JSON" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi

    if ! _mieru_apply_firewall; then
        _mieru_rollback_install "Не удалось применить изолированные правила nftables для Mieru" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi

    _mieru_install_systemd_unit
    systemctl enable mita.service >/dev/null 2>&1

    if ! systemctl restart mita.service; then
        journalctl -u mita.service -n 20 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        _mieru_rollback_install "Сбой запуска службы mita.service" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi

    local wait_sock=0
    while (( wait_sock < 10 )); do
        [[ -S "$OMEGA_MIERU_SOCK" ]] && break
        sleep 1
        wait_sock=$((wait_sock + 1))
    done

    if [[ ! -S "$OMEGA_MIERU_SOCK" ]]; then
        journalctl -u mita.service -n 20 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        _mieru_rollback_install "Управляющий сокет ${OMEGA_MIERU_SOCK} не появился" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi

    # Останавливаем прокси перед заменой конфигурации согласно официальной документации mita
    _mieru_cli stop >/dev/null 2>&1 || true

    if ! _mieru_cli replace config "$st_json" >/dev/null 2>&1; then
        _mieru_cli replace config "$st_json" 2>&1 | sed 's/^/  /' >&2 || true
        _mieru_rollback_install "Команда 'mita replace config' отклонила конфигурацию Mieru" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi

    if ! _mieru_cli start >/dev/null 2>&1; then
        _mieru_cli start 2>&1 | sed 's/^/  /' >&2 || true
        _mieru_rollback_install "Команда 'mita start' не смогла запустить прокси Mieru" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi

    if ! _mieru_verify_ready; then
        journalctl -u mita.service -n 20 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        _mieru_rollback_install "Health-check Mieru не пройден (mita status != RUNNING или порт не слушается)" "$had_unit" "$had_nft" "$had_pb"
        return 1
    fi

    tx_commit

    local m_tr m_tcp m_udp m_egress
    m_tr="$(secrets_get '.mieru.transport')"
    m_tcp="$(_mieru_get_port_spec tcp)"
    m_udp="$(_mieru_get_port_spec udp)"
    m_egress="$(secrets_get '.mieru.egress_mode')"

    state_update_jq '
        .proxy.components.mieru = "installed"
        | .components.mieru = ((.components.mieru // {}) + {
            transport: $tr,
            tcp_port_range: (if $tp != "" then $tp else null end),
            udp_port_range: (if $up != "" then $up else null end),
            tcp_port: (if ($tp | test("^[0-9]+$")) then ($tp | tonumber) else null end),
            udp_port: (if ($up | test("^[0-9]+$")) then ($up | tonumber) else null end),
            egress: $eg
        })
    ' --arg tr "$m_tr" --arg tp "$m_tcp" --arg up "$m_udp" --arg eg "${m_egress:-direct}"

    log_success "mieru" "Mieru установлен и запущен (транспорт: ${m_tr}, TCP: ${m_tcp:-нет}, UDP: ${m_udp:-нет}, egress: ${m_egress})."
}

mieru_start() {
    systemctl start mita.service
    local wait_sock=0
    while (( wait_sock < 10 )); do
        [[ -S "$OMEGA_MIERU_SOCK" ]] && break
        sleep 1
        wait_sock=$((wait_sock + 1))
    done
    _mieru_cli start >/dev/null 2>&1 || true
    if _mieru_verify_ready; then
        log_success "mieru" "Служба Mieru (mita.service) запущена и переведена в RUNNING."
        return 0
    fi
    log_error "mieru" "Не удалось перевести Mieru в состояние RUNNING."
    return 1
}

mieru_stop() {
    if [[ -S "$OMEGA_MIERU_SOCK" ]]; then
        _mieru_cli stop >/dev/null 2>&1 || true
    fi
    systemctl stop mita.service 2>/dev/null || true
    log_success "mieru" "Служба Mieru (mita.service) остановлена."
}

mieru_restart() {
    mieru_stop
    mieru_start
}

mieru_status() {
    ui_header "Состояние изолированного компонента Mieru"
    local svc_st m_tr m_eg m_tcp m_udp
    svc_st="$(systemctl is-active mita.service 2>/dev/null || echo "inactive")"
    m_tr="$(secrets_get '.mieru.transport')"
    m_eg="$(secrets_get '.mieru.egress_mode')"
    m_tcp="$(_mieru_get_port_spec tcp)"
    m_udp="$(_mieru_get_port_spec udp)"

    printf '  Служба mita.service:   %s\n' "$svc_st"
    printf '  Бинарник:              %s\n' "$( [[ -x "$OMEGA_MIERU_BIN" ]] && echo "$OMEGA_MIERU_BIN" || echo "не установлен" )"
    printf '  Транспорт / egress:    %s / %s\n' "${m_tr:--}" "${m_eg:--}"
    printf '  Диапазоны (TCP / UDP): %s / %s\n' "${m_tcp:-нет}" "${m_udp:-нет}"
    if [[ -S "$OMEGA_MIERU_SOCK" ]]; then
        printf '  Статус демона mita:\n'
        _mieru_cli status 2>/dev/null | sed 's/^/    /' || true
    fi
}

# Независимое обновление бинарника Mieru с откатом и без перезапуска других служб
mieru_update_binary() {
    if [[ ! -x "$OMEGA_MIERU_BIN" ]]; then
        log_error "mieru" "Mieru не установлен на сервере."
        return 1
    fi

    local bak_id bin_bak
    backup_create "pre-update-mieru" bak_id || return 1
    bin_bak="$(mktemp /tmp/mita-bin-bak.XXXXXX)"
    cp -a "$OMEGA_MIERU_BIN" "$bin_bak"

    if ! mieru_install_binary 1; then
        mv -f "$bin_bak" "$OMEGA_MIERU_BIN"
        chmod 0755 "$OMEGA_MIERU_BIN"
        log_error "mieru" "Ошибка загрузки/проверки нового бинарника Mieru. Предыдущий бинарник сохранён."
        return 1
    fi

    if ! mieru_restart; then
        log_warning "mieru" "Новая версия mita не прошла health-check — выполняется откат бинарника..."
        mv -f "$bin_bak" "$OMEGA_MIERU_BIN"
        chmod 0755 "$OMEGA_MIERU_BIN"
        mieru_restart || backup_restore "$bak_id"
        return 1
    fi

    rm -f "$bin_bak"
    log_success "mieru" "Бинарник Mieru успешно обновлён без перезапуска остальных служб."
}

# Переустановка Mieru (с опциональным сбросом портов/пароля/egress)
mieru_reinstall() {
    local bak_id
    backup_create "pre-reinstall-mieru" bak_id || return 1

    local reconf_ports=0
    if ui_confirm "Сбросить текущие диапазоны портов, пароль и политику egress Mieru (выбрать заново)?" "N"; then
        secrets_update_jq 'del(.mieru)'
        reconf_ports=1
    elif ui_confirm "Изменить только транспорт / диапазоны портов Mieru (пароль и egress сохранятся)?" "N"; then
        reconf_ports=1
    fi

    if ! mieru_install_and_configure "$reconf_ports"; then
        log_error "mieru" "Переустановка Mieru завершилась ошибкой. Восстановление из снимка ${bak_id}..."
        backup_restore "$bak_id" && mieru_restart || true
        return 1
    fi

    if [[ -f "$OMEGA_PORTAL_CONF" ]] && declare -F portal_install_and_configure >/dev/null 2>&1; then
        portal_install_and_configure || log_warning "mieru" "Не удалось автоматически обновить портал; обновите его через 4 -> 4 -> 6."
    fi
    log_success "mieru" "Переустановка Mieru завершена."
}

# Полное изолированное удаление Mieru без воздействия на остальные компоненты
mieru_uninstall() {
    ui_print_plan "Полное изолированное удаление Mieru" \
        "Создание контрольной резервной копии (age + SHA-256)" \
        "Остановка и отключение только службы mita.service" \
        "Удаление /usr/local/bin/mita, /etc/mita и /etc/nftables.d/tables/40-mieru.nft (с синхронизацией Fail2ban)" \
        "Очистка секции .mieru в secrets.json, флага .protocols.mieru в config.json и синхронизация портала"

    if ! ui_confirm "Удалить Mieru с сервера (остальные службы не затрагиваются)?" "N"; then
        return 0
    fi

    backup_create "pre-uninstall-mieru" >/dev/null || return 1

    mieru_stop
    systemctl disable mita.service >/dev/null 2>&1 || true
    rm -f "$OMEGA_MIERU_UNIT" "$OMEGA_MIERU_BIN"
    systemctl daemon-reload

    rm -rf "$OMEGA_MIERU_ETC_DIR"
    rm -f "${OMEGA_NFT_DIR}/40-mieru.nft" 2>/dev/null || true
    if [[ -f "$OMEGA_MIERU_NFT_FILE" ]]; then
        rm -f "$OMEGA_MIERU_NFT_FILE"
        _mieru_reload_firewall || log_warning "mieru" "Не удалось перезагрузить nftables после удаления ${OMEGA_MIERU_NFT_FILE}."
    fi

    if id -u "$OMEGA_MIERU_USER" >/dev/null 2>&1; then
        userdel "$OMEGA_MIERU_USER" 2>/dev/null || true
    fi

    secrets_update_jq 'del(.mieru)'
    if [[ -f "$OMEGA_CONFIG_FILE" ]]; then
        local tmp_c admin_g
        admin_g="$(state_get '.init.admin_user' 'root')"
        tmp_c="$(mktemp "${OMEGA_ETC_DIR}/.config.XXXXXX")"
        chmod 0640 "$tmp_c"
        jq '.protocols.mieru = false' "$OMEGA_CONFIG_FILE" > "$tmp_c"
        jq empty "$tmp_c"
        chown "root:${admin_g}" "$tmp_c" 2>/dev/null || chown root:root "$tmp_c"
        mv -f "$tmp_c" "$OMEGA_CONFIG_FILE"
    fi

    state_update_jq '.proxy.components.mieru = "removed" | del(.components.mieru)'

    if [[ -f "$OMEGA_PORTAL_CONF" ]] && declare -F portal_install_and_configure >/dev/null 2>&1; then
        portal_install_and_configure || log_warning "mieru" "Не удалось автоматически пересобрать портал после удаления Mieru."
    fi

    log_success "mieru" "Mieru полностью удалён. Все остальные компоненты Omega_Proxy работают в штатном режиме."
}

# Независимое меню управления Mieru
mieru_menu_run() {
    local m_choice
    while true; do
        ui_header "${OMEGA_APP_NAME} v${OMEGA_VERSION} — Управление Mieru"
        printf '  Статус службы: %s\n' "$(systemctl is-active mita.service 2>/dev/null || echo "не установлена")"
        ui_line
        printf '  1. Установить / настроить Mieru\n'
        printf '  2. Состояние и параметры Mieru\n'
        printf '  3. Запустить Mieru\n'
        printf '  4. Остановить Mieru\n'
        printf '  5. Перезапустить Mieru\n'
        printf '  6. Обновить бинарник Mieru (без перезапуска других служб)\n'
        printf '  7. Переустановить Mieru\n'
        printf '  8. Полностью удалить Mieru\n'
        printf '  0. Назад\n'
        ui_line
        printf '%bВыберите действие [0-8]: %b' "$UI_BOLD" "$UI_RESET"
        IFS= read -r m_choice || return 0

        case "$m_choice" in
            1)
                if mieru_install_and_configure; then
                    if [[ -f "$OMEGA_CONFIG_FILE" ]]; then
                        local tmp_c admin_g
                        admin_g="$(state_get '.init.admin_user' 'root')"
                        tmp_c="$(mktemp "${OMEGA_ETC_DIR}/.config.XXXXXX")"
                        chmod 0640 "$tmp_c"
                        jq '.protocols.mieru = true' "$OMEGA_CONFIG_FILE" > "$tmp_c"
                        jq empty "$tmp_c"
                        chown "root:${admin_g}" "$tmp_c" 2>/dev/null || chown root:root "$tmp_c"
                        mv -f "$tmp_c" "$OMEGA_CONFIG_FILE"
                    fi
                    if [[ -f "$OMEGA_PORTAL_CONF" ]] && declare -F portal_install_and_configure >/dev/null 2>&1; then
                        portal_install_and_configure || true
                    fi
                fi
                ui_pause
                ;;
            2) mieru_status; ui_pause ;;
            3) mieru_start; ui_pause ;;
            4) mieru_stop; ui_pause ;;
            5) mieru_restart; ui_pause ;;
            6) mieru_update_binary; ui_pause ;;
            7) mieru_reinstall; ui_pause ;;
            8) mieru_uninstall; ui_pause ;;
            0) return 0 ;;
            *) log_warning "mieru" "Введите число от 0 до 8." ;;
        esac
    done
}
