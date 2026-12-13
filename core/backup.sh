#!/usr/bin/env bash
# Omega_Proxy — централизованная система шифрованного резервного копирования (tar.gz + age + SHA-256)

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
        "etc/systemd/system/mita.service"
        "etc/telemt-mtproto"
        "etc/systemd/system/telemt-mtproto.service"
        "var/lib/telemt-mtproto/tlsfront"
        "etc/trusttunnel"
        "etc/systemd/system/trusttunnel.service"
        "var/lib/trusttunnel"
    )
    local rel
    for rel in "${candidates[@]}"; do
        if [[ -e "/${rel}" ]]; then
            printf '%s\n' "$rel"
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
        if ! age -d -i "$OMEGA_BACKUP_KEY_FILE" "${dir}/backup.tar.gz.age" | tar -xzpf - -C /; then
            log_error "backup" "Ошибка полного восстановления из '${backup_id}'."
            return 1
        fi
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
    if (( total <= keep )); then
        return 0
    fi

    local to_delete=$(( total - keep ))
    local i
    for (( i = 0; i < to_delete; i++ )); do
        rm -rf "${auto_dirs[$i]}"
        log_debug "backup" "Ротация: удалена устаревшая автоматическая копия $(basename "${auto_dirs[$i]}")."
    done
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
