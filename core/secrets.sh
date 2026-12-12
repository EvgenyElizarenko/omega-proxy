#!/usr/bin/env bash
# Omega_Proxy — криптостойкий CSPRNG и инициализация защищённого хранилища секретов

secrets_init_storage() {
    mkdir -p "$OMEGA_SECRETS_DIR" "$OMEGA_KEYS_DIR"
    chown root:root "$OMEGA_SECRETS_DIR" "$OMEGA_KEYS_DIR"
    chmod 0700 "$OMEGA_SECRETS_DIR" "$OMEGA_KEYS_DIR"
}

# Криптостойкая строка ровно заданной длины (по умолчанию 25 символов [A-Za-z0-9])
secrets_gen_alnum() {
    local target_len="${1:-25}"
    local out="" chunk
    while (( ${#out} < target_len )); do
        chunk="$(openssl rand -base64 64 | tr -dc 'A-Za-z0-9')"
        out+="$chunk"
    done
    printf '%s' "${out:0:target_len}"
}

secrets_gen_hex() {
    local bytes="${1:-16}"
    openssl rand -hex "$bytes"
}

# Безопасное удаление временного файла в tmpfs с перезаписью
secrets_secure_delete() {
    local target="$1"
    [[ -f "$target" ]] || return 0
    local size
    size="$(stat -c%s "$target" 2>/dev/null || echo 4096)"
    if (( size > 0 )); then
        dd if=/dev/urandom of="$target" bs=1 count="$size" conv=notrunc status=none 2>/dev/null || true
    fi
    rm -f "$target"
}

# Инициализация централизованного защищённого хранилища секретов (0600 root:root)
secrets_init_vault() {
    secrets_init_storage
    if [[ -f "$OMEGA_SECRETS_FILE" ]] && jq empty "$OMEGA_SECRETS_FILE" >/dev/null 2>&1; then
        chown root:root "$OMEGA_SECRETS_FILE"
        chmod 0600 "$OMEGA_SECRETS_FILE"
        return 0
    fi

    local tmp now
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp="$(mktemp "${OMEGA_SECRETS_DIR}/.secrets.XXXXXX")"
    chmod 0600 "$tmp"
    chown root:root "$tmp"

    jq -n --arg now "$now" '{schema_version: 1, created_at: $now, updated_at: $now}' > "$tmp"
    jq empty "$tmp"
    mv -f "$tmp" "$OMEGA_SECRETS_FILE"
    chmod 0600 "$OMEGA_SECRETS_FILE"
    chown root:root "$OMEGA_SECRETS_FILE"
}

secrets_get() {
    local jq_expr="$1"
    [[ -r "$OMEGA_SECRETS_FILE" ]] || return 0
    jq -r "${jq_expr} // empty" "$OMEGA_SECRETS_FILE" 2>/dev/null || true
}

secrets_update_jq() {
    local jq_filter="$1"
    shift
    secrets_init_vault

    local tmp now
    now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tmp="$(mktemp "${OMEGA_SECRETS_DIR}/.secrets.XXXXXX")"
    chmod 0600 "$tmp"
    chown root:root "$tmp"

    if ! jq --arg now "$now" "$@" "(${jq_filter}) | .updated_at = \$now" "$OMEGA_SECRETS_FILE" > "$tmp"; then
        secrets_secure_delete "$tmp"
        return 1
    fi
    if ! jq empty "$tmp" >/dev/null 2>&1; then
        secrets_secure_delete "$tmp"
        return 1
    fi
    mv -f "$tmp" "$OMEGA_SECRETS_FILE"
    chmod 0600 "$OMEGA_SECRETS_FILE"
    chown root:root "$OMEGA_SECRETS_FILE"
}

# Гарантирует наличие секретов NaiveProxy (не перезаписывает существующие без флага --rotate)
# shellcheck disable=SC2120
secrets_ensure_naive() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" && -n "$(secrets_get '.naive.user')" && -n "$(secrets_get '.naive.pass')" ]]; then
        return 0
    fi
    local n_user n_pass n_name
    n_user="$(secrets_gen_alnum 16)"
    n_pass="$(secrets_gen_alnum 32)"
    n_name="$(secrets_gen_alnum 25)"
    secrets_update_jq '.naive = {user: $u, pass: $p, config_name: $n}' \
        --arg u "$n_user" --arg p "$n_pass" --arg n "$n_name"
}

# Гарантирует наличие 25-символьного CSPRNG-пути XHTTP (не перезаписывает без --rotate)
# shellcheck disable=SC2120
secrets_ensure_xhttp_path() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" && -n "$(secrets_get '.xhttp.path')" ]]; then
        return 0
    fi
    local x_path
    x_path="$(secrets_gen_alnum 25)"
    secrets_update_jq '.xhttp = ((.xhttp // {}) + {path: $p})' --arg p "$x_path"
}

# Гарантирует наличие 25-символьного CSPRNG-имени сервиса VLESS gRPC (не перезаписывает без --rotate)
# shellcheck disable=SC2120
secrets_ensure_grpc_service() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" && -n "$(secrets_get '.grpc.service_name')" ]]; then
        return 0
    fi
    local g_svc
    g_svc="$(secrets_gen_alnum 25)"
    secrets_update_jq '.grpc = ((.grpc // {}) + {service_name: $s})' --arg s "$g_svc"
}

# Гарантирует наличие UUID и постквантовой пары VLESS Encryption (vlessenc) для XHTTP
# shellcheck disable=SC2120
secrets_ensure_xray_xhttp() {
    local xray_bin="${1:-$OMEGA_XRAY_BIN}"
    local rotate="${2:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.xhttp.uuid')" \
        && -n "$(secrets_get '.xhttp.path')" \
        && -n "$(secrets_get '.xhttp.decryption')" \
        && -n "$(secrets_get '.xhttp.encryption')" \
        && -n "$(secrets_get '.xhttp.config_name')" ]]; then
        return 0
    fi

    secrets_ensure_xhttp_path "$rotate"

    local uuid x_name raw_enc pq_block dec_val enc_val
    uuid="$("$xray_bin" uuid)"
    x_name="$(secrets_gen_alnum 25)"
    raw_enc="$("$xray_bin" vlessenc)"

    # Извлекаем постквантовую пару ML-KEM-768 + X25519 (приоритетно секция Post-Quantum)
    pq_block="$(awk '/Post-Quantum|ML-KEM-768/{flag=1} flag{print}' <<< "$raw_enc")"
    [[ -z "$pq_block" ]] && pq_block="$raw_enc"

    dec_val="$(sed -nE 's/.*"decryption"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' <<< "$pq_block" | tail -n1)"
    enc_val="$(sed -nE 's/.*"encryption"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' <<< "$pq_block" | tail -n1)"

    if [[ -z "$uuid" || -z "$dec_val" || -z "$enc_val" ]]; then
        log_error "secrets" "Не удалось сгенерировать UUID или постквантовые ключи vlessenc через ${xray_bin}."
        return 1
    fi

    secrets_update_jq '.xhttp = ((.xhttp // {}) + {uuid: $u, decryption: $d, encryption: $e, config_name: $n})' \
        --arg u "$uuid" --arg d "$dec_val" --arg e "$enc_val" --arg n "$x_name"
}

# Гарантирует наличие секретов Hysteria 2 (auth + salamander password)
# shellcheck disable=SC2120
secrets_ensure_hysteria() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.hysteria.auth')" \
        && -n "$(secrets_get '.hysteria.salamander')" \
        && -n "$(secrets_get '.hysteria.config_name')" ]]; then
        return 0
    fi
    local hy_auth hy_obfs hy_name
    hy_auth="$(secrets_gen_alnum 32)"
    hy_obfs="$(secrets_gen_alnum 32)"
    hy_name="$(secrets_gen_alnum 25)"
    secrets_update_jq '.hysteria = {auth: $a, salamander: $s, config_name: $n}' \
        --arg a "$hy_auth" --arg s "$hy_obfs" --arg n "$hy_name"
}

# Гарантирует наличие учётных данных локального SOCKS5 Xray для TeleMT
# shellcheck disable=SC2120
secrets_ensure_xray_socks() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.xray_socks.user')" \
        && -n "$(secrets_get '.xray_socks.pass')" ]]; then
        return 0
    fi
    local s_user s_pass
    s_user="$(secrets_gen_alnum 16)"
    s_pass="$(secrets_gen_alnum 32)"
    secrets_update_jq '.xray_socks = {user: $u, pass: $p}' --arg u "$s_user" --arg p "$s_pass"
}

_secrets_rand_int() {
    local min="$1" max="$2"
    local span=$(( max - min + 1 ))
    local raw
    raw=$(( 16#$(openssl rand -hex 4) ))
    printf '%d' $(( (raw % span) + min ))
}

# Гарантирует наличие ключей и параметров обфускации AmneziaWG 3.1 (не перезаписывает без --rotate)
# shellcheck disable=SC2120
secrets_ensure_amneziawg() {
    local awg_port="${1:-}"
    local rotate="${2:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.amneziawg.server_private_key')" \
        && -n "$(secrets_get '.amneziawg.client_private_key')" \
        && -n "$(secrets_get '.amneziawg.header_protection_key')" \
        && -n "$(secrets_get '.amneziawg.port')" ]]; then
        return 0
    fi

    if [[ -z "$awg_port" ]]; then
        awg_port="$(_secrets_rand_int 20000 55000)"
    fi

    local srv_priv srv_pub cli_priv cli_pub psk hp_key cfg_name
    srv_priv="$(awg genkey)"
    srv_pub="$(printf '%s' "$srv_priv" | awg pubkey)"
    cli_priv="$(awg genkey)"
    cli_pub="$(printf '%s' "$cli_priv" | awg pubkey)"
    psk="$(awg genpsk)"
    hp_key="$(awg genkey)"
    cfg_name="$(secrets_gen_alnum 25)"

    local jc jmin jmax s_val h1_s h1_e h2_s h2_e h3_s h3_e h4_s h4_e
    jc="$(_secrets_rand_int 4 8)"
    jmin="$(_secrets_rand_int 40 70)"
    jmax="$(_secrets_rand_int 220 460)"
    # Единый S1-S4 >= 12 (обязательно для HeaderProtectionKey + рекомендация для RandomTrailers)
    s_val="$(_secrets_rand_int 16 32)"

    # 4 гарантированно непересекающихся диапазона H1-H4
    h1_s="$(_secrets_rand_int 100000000 400000000)";  h1_e=$(( h1_s + $(_secrets_rand_int 5000 45000) ))
    h2_s="$(_secrets_rand_int 550000000 900000000)";  h2_e=$(( h2_s + $(_secrets_rand_int 5000 45000) ))
    h3_s="$(_secrets_rand_int 1050000000 1400000000)"; h3_e=$(( h3_s + $(_secrets_rand_int 5000 45000) ))
    h4_s="$(_secrets_rand_int 1550000000 1900000000)"; h4_e=$(( h4_s + $(_secrets_rand_int 5000 45000) ))

    local i1_pkt="<b 0xc700000001><r 32>"

    secrets_update_jq '.amneziawg = {
        port: ($port | tonumber),
        server_private_key: $sp,
        server_public_key: $spub,
        client_private_key: $cp,
        client_public_key: $cpub,
        preshared_key: $psk,
        header_protection_key: $hpk,
        jc: ($jc | tonumber),
        jmin: ($jmin | tonumber),
        jmax: ($jmax | tonumber),
        s1: ($s | tonumber),
        s2: ($s | tonumber),
        s3: ($s | tonumber),
        s4: ($s | tonumber),
        h1: $h1, h2: $h2, h3: $h3, h4: $h4,
        content_padding_addition: "16-64",
        i1: $i1,
        config_name: $cn
    }' \
        --arg port "$awg_port" --arg sp "$srv_priv" --arg spub "$srv_pub" \
        --arg cp "$cli_priv" --arg cpub "$cli_pub" --arg psk "$psk" --arg hpk "$hp_key" \
        --arg jc "$jc" --arg jmin "$jmin" --arg jmax "$jmax" --arg s "$s_val" \
        --arg h1 "${h1_s}-${h1_e}" --arg h2 "${h2_s}-${h2_e}" \
        --arg h3 "${h3_s}-${h3_e}" --arg h4 "${h4_s}-${h4_e}" \
        --arg i1 "$i1_pkt" --arg cn "$cfg_name"
}

# Гарантирует наличие секретов TeleMT / tproxy-server (не перезаписывает без --rotate)
# shellcheck disable=SC2120
secrets_ensure_telemt() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.telemt.secret')" \
        && -n "$(secrets_get '.telemt.base_path')" \
        && -n "$(secrets_get '.telemt.config_name')" ]]; then
        return 0
    fi
    local t_secret t_path t_name
    t_secret="$(openssl rand -hex 16)"
    t_path="$(secrets_gen_alnum 16 | tr '[:upper:]' '[:lower:]')"
    t_name="$(secrets_gen_alnum 25)"
    secrets_update_jq '.telemt = {secret: $s, base_path: $bp, config_name: $n}' \
        --arg s "$t_secret" --arg bp "$t_path" --arg n "$t_name"
}

# Гарантирует наличие учётных данных и криптосекретов портала авторизации/конфигов
# shellcheck disable=SC2120
secrets_ensure_portal() {
    local p_user="${1:-}"
    local p_pass="${2:-}"
    local rotate="${3:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.portal.user')" \
        && -n "$(secrets_get '.portal.password')" \
        && -n "$(secrets_get '.portal.cookie_secret')" \
        && -n "$(secrets_get '.portal.sub_token')" ]]; then
        return 0
    fi
    [[ -z "$p_user" ]] && p_user="admin"
    [[ -z "$p_pass" ]] && p_pass="$(secrets_gen_alnum 20)"
    local c_sec s_tok
    c_sec="$(openssl rand -hex 32)"
    s_tok="$(secrets_gen_alnum 32)"
    secrets_update_jq '.portal = {
        user: $u,
        password: $p,
        cookie_secret: $cs,
        sub_token: $st
    }' --arg u "$p_user" --arg p "$p_pass" --arg cs "$c_sec" --arg st "$s_tok"
}

# Гарантирует наличие учётных данных Mieru (при --rotate сохраняет порты, транспорт и политику egress)
# shellcheck disable=SC2120
secrets_ensure_mieru() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.mieru.user')" \
        && -n "$(secrets_get '.mieru.password')" ]]; then
        return 0
    fi
    local m_user m_pass
    m_user="u$(secrets_gen_alnum 11 | tr '[:upper:]' '[:lower:]')"
    m_pass="$(secrets_gen_alnum 24)"
    secrets_update_jq '
        .mieru = ((.mieru // {}) + {
            user: $u,
            password: $p,
            mtu: ((.mieru.mtu // 1400))
        })
    ' --arg u "$m_user" --arg p "$m_pass"
}

# Гарантирует наличие изолированного 32-hex секрета TeleMT MTProto (при --rotate сохраняет порт)
# shellcheck disable=SC2120
secrets_ensure_telemt_mtproto() {
    local rotate="${1:-}"
    secrets_init_vault
    local cur_sec=""
    cur_sec="$(secrets_get '.telemt_mtproto.secret')"
    if [[ "$rotate" != "--rotate" && "$cur_sec" =~ ^[0-9a-fA-F]{32}$ ]]; then
        return 0
    fi
    local mt_sec=""
    mt_sec="$(secrets_gen_hex 16 | tr '[:upper:]' '[:lower:]')"
    secrets_update_jq '
        .telemt_mtproto = ((.telemt_mtproto // {}) + {
            secret: $s
        })
    ' --arg s "$mt_sec"
}

# Гарантирует наличие учётных данных TrustTunnel (при --rotate сохраняет порт и tls_profile)
# shellcheck disable=SC2120
secrets_ensure_trusttunnel() {
    local rotate="${1:-}"
    secrets_init_vault
    if [[ "$rotate" != "--rotate" \
        && -n "$(secrets_get '.trusttunnel.user')" \
        && -n "$(secrets_get '.trusttunnel.password')" ]]; then
        return 0
    fi
    local tt_user tt_pass cur_crak new_crak=""
    tt_user="tt$(secrets_gen_alnum 10 | tr '[:upper:]' '[:lower:]')"
    tt_pass="$(secrets_gen_alnum 24)"
    cur_crak="$(secrets_get '.trusttunnel.client_random_auth_key')"
    if [[ -n "$cur_crak" ]]; then
        new_crak="$(secrets_gen_hex 16 | tr '[:upper:]' '[:lower:]')"
    fi
    secrets_update_jq '
        .trusttunnel = ((.trusttunnel // {}) + {
            user: $u,
            password: $p,
            port: ((.trusttunnel.port // 10443)),
            tls_profile: ((.trusttunnel.tls_profile // "")),
            client_random_auth_key: $crak
        })
    ' --arg u "$tt_user" --arg p "$tt_pass" --arg crak "$new_crak"
}
