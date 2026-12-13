#!/usr/bin/env bash
# Omega_Proxy — централизованная система шифрованного резервного копирования (tar.gz + age + SHA-256 + CAS bin-store)

: "${OMEGA_BIN_STORE_DIR:=/var/lib/omega-proxy/bin-store}"

backup_init_key() {
    mkdir -p "$OMEGA_KEYS_DIR" "$OMEGA_BACKUP_DIR"
    chown root:root "$OMEGA_KEYS_DIR" "$OMEGA_BACKUP_DIR"
    chmod 0700 "$OMEGA_KEYS_DIR" "$OMEGA_BACKUP_DIR"

    if [[ ! -s "$OMEGA_BACKUP_KEY_FILE" ]]; then
        (
            umask 077
            age-keygen -o "$OMEGA_BACKUP_KEY_FILE" >/dev/null 2>&1
        )
        chown root:root "$OMEGA_BACKUP_KEY_FILE"
        chmod 0400 "$OMEGA_BACKUP_KEY_FILE"
        log_info "backup" "Сгенерирован локальный ключ шифрования резервных копий (${OMEGA_BACKUP_KEY_FILE}, 0400)."
    fi

    if [[ ! -s "$OMEGA_BACKUP_PUB_FILE" ]]; then
        (
            umask 077
            age-keygen -y "$OMEGA_BACKUP_KEY_FILE" > "$OMEGA_BACKUP_PUB_FILE"
        )
        chown root:root "$OMEGA_BACKUP_PUB_FILE"
        chmod 0600 "$OMEGA_BACKUP_PUB_FILE"
    fi
}

# Список относительных путей от /, входящих в бэкап (ключ шифрования backup.age.key НЕ включается внутрь архива)
_backup_collect_paths() {
    local candidates=(
        "etc/omega-proxy/config.json"
        "etc/omega-proxy/secrets"
        "etc/omega-proxy/portal"
        "etc/omega-portal"
        "etc/omega-proxy/acme"
        "etc/omega-proxy/certs"
        "var/lib/omega-proxy/state.json"
        "etc/nftables.conf"
        "etc/nftables.d"
        "etc/caddy"
        "etc/xray"
        "var/lib/xray/cert"
        "etc/amnezia"
        "etc/telemt"
        "etc/tproxy-server"
        "etc/mita"
        "var/lib/mita"
        "etc/telemt-mtproto"
        "var/lib/telemt-mtproto/tlsfront"
        "etc/trusttunnel"
        "var/lib/trusttunnel"
        "usr/local/libexec/omega-portal"
        "usr/local/libexec/omega-acme-renew.sh"
        "usr/local/libexec/omega-xray-geodata-update.sh"
        "usr/local/libexec/omega-proxy-postboot.sh"
        "etc/systemd/system/xray.service"
        "etc/systemd/system/caddy.service"
        "etc/systemd/system/telemt.service"
        "etc/systemd/system/tproxy-server.service"
        "etc/systemd/system/omega-portal.service"
        "etc/systemd/system/mita.service"
        "etc/systemd/system/telemt-mtproto.service"
        "etc/systemd/system/trusttunnel.service"
        "etc/systemd/system/omega-xray-geodata-update.service"
        "etc/systemd/system/omega-xray-geodata-update.timer"
        "etc/systemd/system/omega-acme-renew.service"
        "etc/systemd/system/omega-acme-renew.timer"
        "etc/systemd/system/omega-proxy-postboot.service"
        "etc/systemd/system/omega-disable-ipv6.service"
    )
    local rel
    for rel in "${candidates[@]}"; do
        if [[ -e "/${rel}" ]]; then
            printf '%s\n' "$rel"
        fi
    done
}

# Получение короткой версии управляемого бинарника (безопасно, без запуска демона)
_backup_get_binary_version() {
    local bin_path="$1"
    local base=""
    base="$(basename "$bin_path")"
    case "$base" in
        xray)                 timeout 2 "$bin_path" version 2>/dev/null | awk 'NR==1 {print $2}' || true ;;
        caddy)                timeout 2 "$bin_path" version 2>/dev/null | awk 'NR==1 {print $1}' || true ;;
        mita)                 timeout 2 "$bin_path" version 2>/dev/null | head -n 1 || true ;;
        trusttunnel_endpoint) timeout 2 "$bin_path" --version 2>/dev/null | head -n 1 || true ;;
        lego)                 timeout 2 "$bin_path" --version 2>/dev/null | head -n 1 || true ;;
        telemt-mtproto)       timeout 2 "$bin_path" --version 2>/dev/null | head -n 1 || true ;;
        *)                    printf '' ;;
    esac
}

# Дедуплицированное сохранение бинарников стека в CAS-хранилище по SHA-256 (stdout = JSON-массив)
_backup_snapshot_binaries() {
    mkdir -p "$OMEGA_BIN_STORE_DIR"
    chown root:root "$OMEGA_BIN_STORE_DIR" 2>/dev/null || true
    chmod 0700 "$OMEGA_BIN_STORE_DIR"

    local candidates=(
        "${OMEGA_XRAY_BIN:-/usr/local/bin/xray}"
        "${OMEGA_CADDY_BIN:-/usr/local/bin/caddy}"
        "${OMEGA_TELEMT_BIN:-/usr/local/bin/telemt}"
        "${OMEGA_TPROXY_BIN:-/usr/local/bin/tproxy-server}"
        "${OMEGA_MIERU_BIN:-/usr/local/bin/mita}"
        "${OMEGA_LEGO_BIN:-/usr/local/bin/lego}"
        "${OMEGA_TELEMT_MTPROTO_BIN:-/opt/telemt-mtproto/bin/telemt-mtproto}"
        "${OMEGA_TRUSTTUNNEL_BIN:-/opt/trusttunnel/bin/trusttunnel_endpoint}"
    )

    local items_json="[]"
    local bin_path sha mode owner ver dst_blob tmp_blob actual_sha
    for bin_path in "${candidates[@]}"; do
        [[ -f "$bin_path" && -r "$bin_path" ]] || continue
        sha="$(sha256sum "$bin_path" | awk '{print tolower($1)}')" || return 1
        mode="$(stat -c '%a' "$bin_path" 2>/dev/null || echo "755")"
        owner="$(stat -c '%u:%g' "$bin_path" 2>/dev/null || echo "0:0")"
        ver="$(_backup_get_binary_version "$bin_path" | tr -d '\r\n' | cut -c1-80)"
        dst_blob="${OMEGA_BIN_STORE_DIR}/${sha}"

        if [[ ! -f "$dst_blob" ]]; then
            tmp_blob="$(mktemp "${OMEGA_BIN_STORE_DIR}/.blob.XXXXXX")" || return 1
            if ! cp -Lf "$bin_path" "$tmp_blob"; then
                rm -f "$tmp_blob"
                return 1
            fi
            chmod 0600 "$tmp_blob"
            chown root:root "$tmp_blob" 2>/dev/null || true
            actual_sha="$(sha256sum "$tmp_blob" | awk '{print tolower($1)}')" || { rm -f "$tmp_blob"; return 1; }
            if [[ "$actual_sha" != "$sha" ]]; then
                rm -f "$tmp_blob"
                log_error "backup" "Несовпадение SHA-256 при записи бинарника ${bin_path} в CAS-хранилище." >&2
                return 1
            fi
            mv -f "$tmp_blob" "$dst_blob"
        fi

        items_json="$(jq -c \
            --arg path "$bin_path" \
            --arg sha "$sha" \
            --arg mode "$mode" \
            --arg owner "$owner" \
            --arg ver "$ver" \
            '. + [{path: $path, sha256: $sha, mode: $mode, owner: $owner, version: $ver}]' \
            <<< "$items_json")" || return 1
    done

    printf '%s\n' "$items_json"
}

# Проверка целостности всех бинарников снимка в CAS-хранилище
_backup_verify_binaries() {
    local manifest_file="$1"
    local backup_id="$2"
    [[ -f "$manifest_file" ]] || return 0

    local b_path b_sha src_blob actual_sha
    while IFS=$'\t' read -r b_path b_sha; do
        [[ -z "$b_sha" ]] && continue
        src_blob="${OMEGA_BIN_STORE_DIR}/${b_sha}"
        if [[ ! -f "$src_blob" ]]; then
            log_error "backup" "В CAS-хранилище отсутствует бинарник '${b_path}' (${b_sha}) для снимка '${backup_id}'!"
            return 1
        fi
        actual_sha="$(sha256sum "$src_blob" | awk '{print tolower($1)}')"
        if [[ "$actual_sha" != "$b_sha" ]]; then
            log_error "backup" "Повреждение SHA-256 бинарника '${b_path}' в CAS-хранилище для снимка '${backup_id}'!"
            return 1
        fi
    done < <(jq -r '(.binaries // [])[] | [.path, .sha256] | @tsv' "$manifest_file" 2>/dev/null || true)
    return 0
}

# Атомарное восстановление бинарников из CAS-хранилища (защита от ETXTBSY / Text file busy)
_backup_restore_binaries() {
    local manifest_file="$1"
    [[ -f "$manifest_file" ]] || return 0

    local b_path b_sha b_mode b_owner src_blob dst_dir tmp_bin actual_sha
    local restored=0
    while IFS=$'\t' read -r b_path b_sha b_mode b_owner; do
        [[ -z "$b_path" || -z "$b_sha" ]] && continue
        src_blob="${OMEGA_BIN_STORE_DIR}/${b_sha}"
        if [[ ! -f "$src_blob" ]]; then
            log_error "backup" "В CAS-хранилище отсутствует бинарник '${b_path}' (${b_sha})."
            return 1
        fi
        actual_sha="$(sha256sum "$src_blob" | awk '{print tolower($1)}')"
        if [[ "$actual_sha" != "$b_sha" ]]; then
            log_error "backup" "Несовпадение SHA-256 бинарника '${b_path}' в CAS-хранилище."
            return 1
        fi
        dst_dir="$(dirname "$b_path")"
        ( umask 022 && mkdir -p "$dst_dir" )
        if [[ "$b_path" == /opt/* ]]; then
            local opt_root
            opt_root="/opt/$(printf '%s' "${b_path#/opt/}" | cut -d/ -f1)"
            [[ -d "$opt_root" ]] && chmod 0755 "$opt_root" 2>/dev/null || true
            chmod 0755 "$dst_dir" 2>/dev/null || true
        fi
        tmp_bin="$(mktemp "${dst_dir}/.omega-bin-restore.XXXXXX")" || return 1
        if ! cp -f "$src_blob" "$tmp_bin"; then
            rm -f "$tmp_bin"
            return 1
        fi
        chmod "${b_mode:-0755}" "$tmp_bin" 2>/dev/null || chmod 0755 "$tmp_bin"
        if [[ -n "$b_owner" ]]; then
            chown "$b_owner" "$tmp_bin" 2>/dev/null || chown root:root "$tmp_bin" 2>/dev/null || true
        fi
        if ! mv -f "$tmp_bin" "$b_path"; then
            rm -f "$tmp_bin"
            log_error "backup" "Не удалось атомарно восстановить бинарник '${b_path}'."
            return 1
        fi
        restored=$((restored + 1))
    done < <(jq -r '(.binaries // [])[] | [.path, .sha256, (.mode // "755"), (.owner // "0:0")] | @tsv' "$manifest_file" 2>/dev/null || true)

    if (( restored > 0 )); then
        log_info "backup" "Восстановлены бинарники из CAS-хранилища по SHA-256 (шт.: ${restored})."
    fi
    return 0
}

# Сборка мусора в CAS-хранилище: удаляются только объекты без ссылок в оставшихся manifest.json
_backup_gc_bin_store() {
    [[ -d "$OMEGA_BIN_STORE_DIR" ]] || return 0
    local -A keep_hashes=()
    local mf h blob base

    while IFS= read -r mf; do
        [[ -f "$mf" ]] || continue
        while IFS= read -r h; do
            [[ -n "$h" ]] && keep_hashes["$h"]=1
        done < <(jq -r '(.binaries // [])[]?.sha256 // empty' "$mf" 2>/dev/null || true)
    done < <(find "$OMEGA_BACKUP_DIR" -mindepth 2 -maxdepth 2 -type f -name 'manifest.json' 2>/dev/null || true)

    while IFS= read -r blob; do
        [[ -f "$blob" ]] || continue
        base="$(basename "$blob")"
        [[ "$base" == .* ]] && continue
        if [[ -z "${keep_hashes[$base]:-}" ]]; then
            rm -f "$blob"
            log_debug "backup" "CAS GC: удалён неиспользуемый объект бинарника ${base}."
        fi
    done < <(find "$OMEGA_BIN_STORE_DIR" -mindepth 1 -maxdepth 1 -type f 2>/dev/null || true)
}

# Воссоздание удалённых системных пользователей сервисов перед распаковкой снимка
_backup_ensure_restore_users() {
    local archive_file="$1"
    local listing=""
    listing="$(age -d -i "$OMEGA_BACKUP_KEY_FILE" "$archive_file" | tar -tzf - 2>/dev/null || true)"
    [[ -z "$listing" ]] && return 0

    local tt_u="${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}"
    local mita_u="${OMEGA_MIERU_USER:-mita}"
    local mtp_u="${OMEGA_TELEMT_MTPROTO_USER:-telemt-mtproto}"

    if grep -Eq '(^|\./)(etc/trusttunnel/|etc/systemd/system/trusttunnel\.service$)' <<< "$listing"; then
        if ! id -u "$tt_u" >/dev/null 2>&1; then
            useradd --system --no-create-home --shell /usr/sbin/nologin "$tt_u" 2>/dev/null || true
            log_info "backup" "Воссоздан системный пользователь '${tt_u}' перед распаковкой снимка."
        fi
    fi
    if grep -Eq '(^|\./)(etc/mita/|var/lib/mita/|etc/systemd/system/mita\.service$)' <<< "$listing"; then
        if ! id -u "$mita_u" >/dev/null 2>&1; then
            useradd --system --no-create-home --shell /usr/sbin/nologin "$mita_u" 2>/dev/null || true
            log_info "backup" "Воссоздан системный пользователь '${mita_u}' перед распаковкой снимка."
        fi
    fi
    if grep -Eq '(^|\./)(etc/telemt-mtproto/|etc/systemd/system/telemt-mtproto\.service$)' <<< "$listing"; then
        if ! id -u "$mtp_u" >/dev/null 2>&1; then
            useradd --system --no-create-home --shell /usr/sbin/nologin "$mtp_u" 2>/dev/null || true
            log_info "backup" "Воссоздан системный пользователь '${mtp_u}' перед распаковкой снимка."
        fi
    fi
}

# Очистка управляемых drop-in каталогов перед полной распаковкой (удаляет «хвосты» от прерванных операций)
_backup_clean_managed_dropins() {
    local archive_file="$1"
    local listing=""
    listing="$(age -d -i "$OMEGA_BACKUP_KEY_FILE" "$archive_file" | tar -tzf - 2>/dev/null || true)"
    [[ -z "$listing" ]] && return 0

    local rel_dir
    for rel_dir in "etc/caddy/conf.d" "etc/nftables.d/tables" "etc/nftables.d/forward"; do
        if [[ -d "/${rel_dir}" ]] && grep -Eq "(^|\./)${rel_dir}/" <<< "$listing"; then
            find "/${rel_dir}" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
        fi
    done
}

# Выравнивание владельцев файлов по именам пользователей (защита от смещения числовых UID/GID)
_backup_normalize_restored_ownership() {
    local mita_u="${OMEGA_MIERU_USER:-mita}"
    local mita_dir="${OMEGA_MIERU_ETC_DIR:-/etc/mita}"
    if [[ -d "$mita_dir" ]] && id -u "$mita_u" >/dev/null 2>&1; then
        chown "root:${mita_u}" "$mita_dir" 2>/dev/null || true
        find "$mita_dir" -maxdepth 1 -type f -exec chown "${mita_u}:${mita_u}" {} + 2>/dev/null || true
    fi

    local tt_u="${OMEGA_TRUSTTUNNEL_USER:-trusttunnel}"
    local tt_etc="${OMEGA_TRUSTTUNNEL_ETC_DIR:-/etc/trusttunnel}"
    local tt_cert="${OMEGA_TRUSTTUNNEL_CERT_DIR:-/var/lib/trusttunnel/cert}"
    local tt_var
    tt_var="$(dirname "$tt_cert")"
    if id -u "$tt_u" >/dev/null 2>&1; then
        [[ -d "$tt_etc" ]] && chown -R "root:${tt_u}" "$tt_etc" 2>/dev/null || true
        if [[ -d "$tt_var" ]]; then
            chown "root:${tt_u}" "$tt_var" 2>/dev/null || true
            chmod 0750 "$tt_var" 2>/dev/null || true
        fi
        [[ -d "$tt_cert" ]] && chown -R "root:${tt_u}" "$tt_cert" 2>/dev/null || true
    fi

    local mtp_u="${OMEGA_TELEMT_MTPROTO_USER:-telemt-mtproto}"
    local mtp_etc="${OMEGA_TELEMT_MTPROTO_ETC_DIR:-/etc/telemt-mtproto}"
    local mtp_tls="${OMEGA_TELEMT_MTPROTO_TLSFRONT_DIR:-/var/lib/telemt-mtproto/tlsfront}"
    local mtp_var
    mtp_var="$(dirname "$mtp_tls")"
    if id -u "$mtp_u" >/dev/null 2>&1; then
        [[ -d "$mtp_etc" ]] && chown -R "root:${mtp_u}" "$mtp_etc" 2>/dev/null || true
        if [[ -d "$mtp_var" ]]; then
            chown "root:${mtp_u}" "$mtp_var" 2>/dev/null || true
            chmod 0750 "$mtp_var" 2>/dev/null || true
        fi
        [[ -d "$mtp_tls" ]] && chown -R "${mtp_u}:${mtp_u}" "$mtp_tls" 2>/dev/null || true
    fi
}

# Перезапуск и включение автозапуска всех служб, активных в восстановленной конфигурации
backup_restart_restored_services() {
    chown -R caddy:caddy /var/log/caddy 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true

    local svcs=(nftables.service fail2ban.service xray.service omega-portal.service caddy.service)
    if [[ -f "${OMEGA_CONFIG_FILE:-/etc/omega-proxy/config.json}" ]]; then
        local cfg="${OMEGA_CONFIG_FILE:-/etc/omega-proxy/config.json}"
        jq -e '.protocols.amneziawg == true' "$cfg" >/dev/null 2>&1 && svcs+=("awg-quick@awg0.service")
        jq -e '.protocols.telemt == true' "$cfg" >/dev/null 2>&1 && svcs+=(telemt.service tproxy-server.service)
        jq -e '.protocols.mieru == true' "$cfg" >/dev/null 2>&1 \
            && [[ -x "${OMEGA_MIERU_BIN:-/usr/local/bin/mita}" ]] && svcs+=(mita.service)
        jq -e '.protocols.telemt_mtproto == true' "$cfg" >/dev/null 2>&1 \
            && [[ -x "${OMEGA_TELEMT_MTPROTO_BIN:-/opt/telemt-mtproto/bin/telemt-mtproto}" ]] && svcs+=(telemt-mtproto.service)
        jq -e '.protocols.trusttunnel == true' "$cfg" >/dev/null 2>&1 \
            && [[ -x "${OMEGA_TRUSTTUNNEL_BIN:-/opt/trusttunnel/bin/trusttunnel_endpoint}" ]] && svcs+=(trusttunnel.service)
    fi

    # Отключаем осиротевшие опциональные юниты без бинарников, чтобы не уходили в цикл 203/EXEC
    local opt_pair opt_svc opt_bin
    for opt_pair in \
        "mita.service:${OMEGA_MIERU_BIN:-/usr/local/bin/mita}" \
        "telemt-mtproto.service:${OMEGA_TELEMT_MTPROTO_BIN:-/opt/telemt-mtproto/bin/telemt-mtproto}" \
        "trusttunnel.service:${OMEGA_TRUSTTUNNEL_BIN:-/opt/trusttunnel/bin/trusttunnel_endpoint}"; do
        opt_svc="${opt_pair%%:*}"
        opt_bin="${opt_pair#*:}"
        if [[ ! -x "$opt_bin" ]] && systemctl cat "$opt_svc" >/dev/null 2>&1; then
            systemctl stop "$opt_svc" 2>/dev/null || true
            systemctl disable "$opt_svc" 2>/dev/null || true
        fi
    done

    local svc
    for svc in "${svcs[@]}"; do
        if systemctl cat "$svc" >/dev/null 2>&1; then
            systemctl enable "$svc" >/dev/null 2>&1 || true
            systemctl restart "$svc" 2>/dev/null || log_warning "backup" "Не удалось перезапустить ${svc} после восстановления."
        fi
    done
}

# Создание верифицированного шифрованного бэкапа
# Использование: backup_create <op_type> [out_var_name]
backup_create() {
    local op_type="${1:-manual}"
    local __out_var="${2:-}"

    backup_init_key

    local paths=()
    mapfile -t paths < <(_backup_collect_paths)
    if (( ${#paths[@]} == 0 )); then
        log_warning "backup" "Нет объектов для резервного копирования."
        return 1
    fi

    local ts rand_hex backup_id stage_dir dest_dir pub_key archive_file manifest_file
    ts="$(date -u '+%Y%m%dT%H%M%SZ')"
    rand_hex="$(secrets_gen_hex 2)"
    backup_id="${ts}_${op_type}_${rand_hex}"

    mkdir -p "$OMEGA_RUN_DIR" && chmod 0750 "$OMEGA_RUN_DIR"
    stage_dir="$(mktemp -d "${OMEGA_RUN_DIR}/bak.${backup_id}.XXXXXX")" || return 1
    [[ -n "$stage_dir" && -d "$stage_dir" ]] || { log_error "backup" "Не удалось создать временный каталог бэкапа."; return 1; }
    chmod 0700 "$stage_dir"
    dest_dir="${OMEGA_BACKUP_DIR}/${backup_id}"
    archive_file="${stage_dir}/backup.tar.gz.age"
    manifest_file="${stage_dir}/manifest.json"
    pub_key="$(tr -d '\r\n' < "$OMEGA_BACKUP_PUB_FILE")"

    if ! (
        umask 077
        tar -czf - -C / "${paths[@]}" | age -r "$pub_key" -o "$archive_file"
    ); then
        rm -rf "$stage_dir"
        log_error "backup" "Не удалось создать зашифрованный архив резервной копии '${backup_id}'."
        return 1
    fi
    chmod 0600 "$archive_file"

    # Немедленная проверка возможности расшифровки и целостности tar (п. 13.1 ТЗ)
    local files_count
    if ! files_count="$(age -d -i "$OMEGA_BACKUP_KEY_FILE" "$archive_file" | tar -tzf - | wc -l)"; then
        rm -rf "$stage_dir"
        log_error "backup" "Тестовая проверка расшифровки (dry-test) провалена для '${backup_id}'."
        return 1
    fi

    local now_iso is_protected="false"
    now_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    [[ "$op_type" == "manual" ]] && is_protected="true"

    local paths_json
    paths_json="$(printf '%s\n' "${paths[@]}" | jq -R . | jq -s .)"

    jq -n \
        --arg id "$backup_id" \
        --arg ts "$now_iso" \
        --arg op "$op_type" \
        --arg ver "$OMEGA_VERSION" \
        --argjson protected "$is_protected" \
        --argjson count "${files_count:-0}" \
        --argjson roots "$paths_json" \
        '{
            id: $id,
            created_at: $ts,
            operation: $op,
            omega_version: $ver,
            protected: $protected,
            encrypted: "age-chacha20-poly1305",
            entries_count: $count,
            included_paths: $roots
        }' > "$manifest_file"
    chmod 0600 "$manifest_file"

    local bins_json="[]"
    if ! bins_json="$(_backup_snapshot_binaries)"; then
        rm -rf "$stage_dir"
        log_error "backup" "Не удалось сохранить копии бинарников в CAS-хранилище." >&2
        return 1
    fi
    local manifest_tmp="${stage_dir}/manifest.json.tmp"
    if ! jq --argjson bins "$bins_json" '. + {bin_store_version: 1, binaries: $bins}' "$manifest_file" > "$manifest_tmp"; then
        rm -rf "$stage_dir"
        log_error "backup" "Не удалось записать метаданные бинарников в manifest.json." >&2
        return 1
    fi
    mv -f "$manifest_tmp" "$manifest_file"
    chmod 0600 "$manifest_file"

    (
        cd "$stage_dir" || exit 1
        sha256sum backup.tar.gz.age manifest.json > SHA256SUMS
    )
    chmod 0600 "${stage_dir}/SHA256SUMS"

    # Защита от случайной перезаписи существующего каталога
    if [[ -e "$dest_dir" ]]; then
        rm -rf "$stage_dir"
        log_error "backup" "Каталог резервной копии '${dest_dir}' уже существует."
        return 1
    fi

    mv "$stage_dir" "$dest_dir"
    chown -R root:root "$dest_dir"
    chmod 0700 "$dest_dir"
    chmod 0600 "${dest_dir}/backup.tar.gz.age" "${dest_dir}/manifest.json" "${dest_dir}/SHA256SUMS"

    log_success "backup" "Создана и проверена резервная копия '${backup_id}' (файлов: ${files_count})." >&2
    backup_rotate "$OMEGA_BACKUP_KEEP_AUTO" >&2

    if [[ -n "$__out_var" ]]; then
        printf -v "$__out_var" '%s' "$backup_id"
    else
        printf '%s\n' "$backup_id"
    fi
}

backup_verify() {
    local backup_id="$1"
    local dir="${OMEGA_BACKUP_DIR}/${backup_id}"

    if [[ ! -d "$dir" || ! -f "${dir}/SHA256SUMS" || ! -f "${dir}/backup.tar.gz.age" ]]; then
        log_error "backup" "Резервная копия '${backup_id}' не найдена или повреждена."
        return 1
    fi

    if ! ( cd "$dir" && sha256sum -c --strict --quiet SHA256SUMS ); then
        log_error "backup" "Ошибка контрольной суммы SHA-256 для резервной копии '${backup_id}'!"
        return 1
    fi

    if ! age -d -i "$OMEGA_BACKUP_KEY_FILE" "${dir}/backup.tar.gz.age" | tar -tzf - >/dev/null 2>&1; then
        log_error "backup" "Ошибка расшифровки или повреждение архива '${backup_id}'!"
        return 1
    fi

    _backup_verify_binaries "${dir}/manifest.json" "$backup_id" || return 1

    log_success "backup" "Целостность и расшифровка резервной копии '${backup_id}' подтверждены."
    return 0
}

# Восстановление всей копии или отдельного пути (например, etc/xray)
backup_restore() {
    local backup_id="$1"
    local subset_path="${2:-}"
    local dir="${OMEGA_BACKUP_DIR}/${backup_id}"

    backup_verify "$backup_id" || return 1

    log_info "backup" "Восстановление из резервной копии '${backup_id}'${subset_path:+ (компонент: ${subset_path})}..."
    if [[ -n "$subset_path" ]]; then
        local clean_sub="${subset_path#/}"
        if ! age -d -i "$OMEGA_BACKUP_KEY_FILE" "${dir}/backup.tar.gz.age" | tar -xzpf - -C / "$clean_sub"; then
            log_error "backup" "Ошибка восстановления компонента '${clean_sub}' из '${backup_id}'."
            return 1
        fi
    else
        _backup_ensure_restore_users "${dir}/backup.tar.gz.age"
        _backup_clean_managed_dropins "${dir}/backup.tar.gz.age"
        if ! age -d -i "$OMEGA_BACKUP_KEY_FILE" "${dir}/backup.tar.gz.age" | tar -xzpf - -C /; then
            log_error "backup" "Ошибка полного восстановления из '${backup_id}'."
            return 1
        fi
        _backup_normalize_restored_ownership
        if ! _backup_restore_binaries "${dir}/manifest.json"; then
            log_error "backup" "Ошибка восстановления бинарников из CAS-хранилища для '${backup_id}'."
            return 1
        fi
        systemctl daemon-reload 2>/dev/null || true
    fi

    log_success "backup" "Восстановление из резервной копии '${backup_id}' завершено."
    return 0
}

# Безопасная ротация автоматических копий (ручные protected=true не удаляются)
backup_rotate() {
    local keep="${1:-10}"
    local auto_dirs=() dir prot

    while IFS= read -r dir; do
        [[ -f "${dir}/manifest.json" ]] || continue
        prot="$(jq -r '.protected // false' "${dir}/manifest.json" 2>/dev/null || echo "true")"
        if [[ "$prot" != "true" ]]; then
            auto_dirs+=("$dir")
        fi
    done < <(find "$OMEGA_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d | sort)

    local total="${#auto_dirs[@]}"
    if (( total > keep )); then
        local to_delete=$(( total - keep ))
        local i
        for (( i = 0; i < to_delete; i++ )); do
            rm -rf "${auto_dirs[$i]}"
            log_debug "backup" "Ротация: удалена устаревшая автоматическая копия $(basename "${auto_dirs[$i]}")."
        done
    fi

    _backup_gc_bin_store
}

backup_list() {
    local dirs=() dir id ts op cnt prot
    mapfile -t dirs < <(find "$OMEGA_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r)

    if (( ${#dirs[@]} == 0 )); then
        log_info "backup" "Резервные копии отсутствуют."
        return 0
    fi

    printf '%-36s %-22s %-18s %-7s %s\n' "ID" "СОЗДАНА (UTC)" "ОПЕРАЦИЯ" "ФАЙЛОВ" "ЗАЩИТА"
    ui_line
    for dir in "${dirs[@]}"; do
        [[ -f "${dir}/manifest.json" ]] || continue
        id="$(jq -r '.id // "-"' "${dir}/manifest.json")"
        ts="$(jq -r '.created_at // "-"' "${dir}/manifest.json")"
        op="$(jq -r '.operation // "-"' "${dir}/manifest.json")"
        cnt="$(jq -r '.entries_count // 0' "${dir}/manifest.json")"
        prot="$(jq -r 'if .protected then "ручная" else "авто" end' "${dir}/manifest.json")"
        printf '%-36s %-22s %-18s %-7s %s\n' "$id" "$ts" "$op" "$cnt" "$prot"
    done
}
