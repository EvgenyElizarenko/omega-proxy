#!/usr/bin/env bash
# Omega_Proxy — интерактивная система управления прокси-инфраструктурой
# Целевые ОС: Debian 13, Ubuntu 24.04 LTS

set -Eeuo pipefail
umask 077
ulimit -c 0
unset HISTFILE

OMEGA_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly OMEGA_ROOT

# Параметры динамического загрузчика модулей с GitHub (v1.0.0-rc9)
readonly OMEGA_BOOTSTRAP_VERSION="1.0.0-rc9"
readonly OMEGA_REMOTE_REPO="${OMEGA_REMOTE_REPO:-EvgenyElizarenko/omega-proxy}"
readonly OMEGA_REMOTE_REF="${OMEGA_REMOTE_REF:-v1.0.0-rc9}"
readonly OMEGA_REMOTE_BASE_URL="${OMEGA_REMOTE_BASE_URL:-https://raw.githubusercontent.com/${OMEGA_REMOTE_REPO}/${OMEGA_REMOTE_REF}}"
readonly OMEGA_FETCH_RETRIES="${OMEGA_FETCH_RETRIES:-3}"
readonly OMEGA_FETCH_CONNECT_TIMEOUT="${OMEGA_FETCH_CONNECT_TIMEOUT:-10}"
readonly OMEGA_FETCH_MAX_TIME="${OMEGA_FETCH_MAX_TIME:-30}"
readonly OMEGA_FETCH_MIN_FREE_KB="${OMEGA_FETCH_MIN_FREE_KB:-5120}"

# BEGIN_OMEGA_MANIFEST
declare -rA _OMEGA_MANIFEST_SHA256=(
    ["core/acme.sh"]="8407deadd5f3bf9711b0df34a5498e01ce8876da3f32299c56dea9710ce2d75c"
    ["core/backup.sh"]="1a17df9a5671c9c2901ef0f97b97fb1d5faa5b4d22efe51e1950fcd965caf36e"
    ["core/checks.sh"]="4856395eb52f7cd85f698cbc04924ddfda3e2478a9d9a66cfabbb816330811cb"
    ["core/constants.sh"]="9c5c8ac9c1c2cf07424772747553c14d2cbb30aa2ffca074658f564b82d90c1b"
    ["core/domains.sh"]="4a1b2900573d8368420e5ccdd1528725245d90c341f735867bcfda1507e7063a"
    ["core/lock.sh"]="d0454335b4946012536ca3c7af262930f2e103373b7443e049aeae488d86e33e"
    ["core/logging.sh"]="e02bc53d9c51d71ce723f6e06626c57f703a39d1c7215ae21e82f951395b8f2f"
    ["core/resources.sh"]="d7fc68f896667a1506ff2c65cbb2770bed2dc08138a384e9f1484f339b2024ed"
    ["core/secrets.sh"]="48987fe31b08ec1197a96ac16ae7d88d3b3589e57bc44b195b42e32be047c6b9"
    ["core/state.sh"]="b4daee03e28828444c7a4975eab15e64c3c26a6bbf8a557532eccd1cabc6a9ad"
    ["core/transaction.sh"]="a3c463cf958bb83b207a28b0ff3d01b9dade1d80956a652b4f20ab2628c8b656"
    ["core/ui.sh"]="f0116bce00c3cbe3b9b517ff78020f102492d5db94bed45cb3c803d3084bca61"
    ["modules/amneziawg.sh"]="f38f1a51fea0dca9df4fd73322521a32f7cc0c441aa4aaafa22500e729a109ea"
    ["modules/caddy.sh"]="a4ea0b7f3521c00d995b59febbf848d14a9284cd30624e88fa7e191df4bf596d"
    ["modules/decoys.sh"]="cb4f7d7db69215b12e2f215445a7345601f0b96752b53db3af5b4625101f6b98"
    ["modules/init_server.sh"]="9027128254663ac9a57199529e8991e25f61b3722349df067c88f405e53ccd45"
    ["modules/maintenance.sh"]="2a7ee54ec801f6e45a6d4c2371fd16b148460b643820288c8086193a27e0336c"
    ["modules/mieru.sh"]="9d4e0060a72a1b5be3a0ebaa6ee5f9611aa56dd344dc1b1c0e6ee5db91591da2"
    ["modules/migrate.sh"]="e1cc0121b360cdd55cb4f784d8a8ddc90573b10b080ae71a40e2332dac3d2d04"
    ["modules/portal.sh"]="26c157e1068a8e7ca576e34252eae296e5a22b44f500269e1db1e2951c195754"
    ["modules/reinstall.sh"]="da6740557473a5a6eea996d86a27d2620d505793a9a5ae5f6de1ff378cb64ead"
    ["modules/telemt.sh"]="02abc90e1b8def6b5b17906d170fc6a1f915a23a2d4e0e925c5831c347e95c9b"
    ["modules/telemt_mtproto.sh"]="1b6e2abc5f1eb09a6a0ec862252592ace784462aebfee53fd5f987d2d47fdbeb"
    ["modules/trusttunnel.sh"]="466800711592a66c9ae599d29508f08114e9ee5ea55dea9fd5bb66a4c83703ec"
    ["modules/xray.sh"]="b5ee444972fcee19220afeb3bf33ea13daf8ae4aa6a04d712400a7c01252ad42"
)
# END_OMEGA_MANIFEST

# Граф прямых межфайловых зависимостей (для автоматической транзитивной подгрузки)
declare -rA _OMEGA_MODULE_DEPS=(
    ["core/acme.sh"]="core/secrets.sh"
    ["core/backup.sh"]="core/secrets.sh"
    ["core/domains.sh"]="core/secrets.sh"
    ["core/transaction.sh"]="core/backup.sh"
    ["modules/init_server.sh"]="core/secrets.sh"
    ["modules/caddy.sh"]="core/acme.sh core/domains.sh core/secrets.sh core/transaction.sh"
    ["modules/xray.sh"]="core/acme.sh core/secrets.sh core/transaction.sh"
    ["modules/amneziawg.sh"]="core/secrets.sh core/transaction.sh"
    ["modules/telemt.sh"]="core/secrets.sh core/transaction.sh modules/caddy.sh modules/telemt_mtproto.sh"
    ["modules/telemt_mtproto.sh"]="core/backup.sh core/domains.sh core/secrets.sh core/transaction.sh modules/portal.sh"
    ["modules/mieru.sh"]="core/backup.sh core/secrets.sh core/transaction.sh modules/portal.sh"
    ["modules/trusttunnel.sh"]="core/backup.sh core/domains.sh core/secrets.sh core/transaction.sh modules/portal.sh"
    ["modules/decoys.sh"]="core/domains.sh core/transaction.sh"
    ["modules/portal.sh"]="core/domains.sh core/secrets.sh core/transaction.sh"
    ["modules/maintenance.sh"]="core/backup.sh core/domains.sh core/secrets.sh"
    ["modules/reinstall.sh"]="core/acme.sh core/backup.sh core/domains.sh core/resources.sh core/secrets.sh"
    ["modules/migrate.sh"]="core/acme.sh core/backup.sh core/domains.sh"
)

declare -A _OMEGA_LOADED_FILES=()
declare -A _OMEGA_DEP_VISITED=()
declare -a _OMEGA_EXPANDED_FILES=()
_OMEGA_FETCH_TMPDIR=""

_omega_loader_log() {
    local level="$1"
    local msg="$2"
    case "$level" in
        INFO)
            if declare -F log_info >/dev/null 2>&1; then
                log_info "loader" "$msg"
            else
                printf '[INFO] [loader] %s\n' "$msg" >&2
            fi
            ;;
        WARNING)
            if declare -F log_warning >/dev/null 2>&1; then
                log_warning "loader" "$msg"
            else
                printf '[WARNING] [loader] %s\n' "$msg" >&2
            fi
            ;;
        ERROR)
            if declare -F log_error >/dev/null 2>&1; then
                log_error "loader" "$msg"
            else
                printf '[ERROR] [loader] %s\n' "$msg" >&2
            fi
            ;;
    esac
}

_omega_sha256_of() {
    local fpath="$1"
    sha256sum "$fpath" 2>/dev/null | awk '{print tolower($1)}'
}

_omega_file_matches_manifest() {
    local rel="$1"
    local fpath="$2"
    local expected actual

    expected="${_OMEGA_MANIFEST_SHA256[$rel]:-}"
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 1
    [[ -f "$fpath" && -r "$fpath" && -s "$fpath" ]] || return 1

    actual="$(_omega_sha256_of "$fpath")"
    [[ "$actual" == "$expected" ]]
}

_omega_check_free_space() {
    local target_dir="$1"
    local avail_kb=""
    avail_kb="$(df -Pk "$target_dir" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
    if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < OMEGA_FETCH_MIN_FREE_KB )); then
        _omega_loader_log "ERROR" "Недостаточно свободного места в ${target_dir}: доступно ${avail_kb} КБ, требуется минимум ${OMEGA_FETCH_MIN_FREE_KB} КБ."
        return 1
    fi
    return 0
}

_omega_apply_target_perms() {
    local target_path="$1"
    local ref_dir="$2"
    local mode="$3"
    local owner_grp=""

    chmod "$mode" "$target_path" 2>/dev/null || true
    owner_grp="$(stat -c '%u:%g' "$ref_dir" 2>/dev/null || true)"
    if [[ "$owner_grp" =~ ^[0-9]+:[0-9]+$ ]] && [[ "$(id -u 2>/dev/null || echo 1)" -eq 0 ]]; then
        chown "$owner_grp" "$target_path" 2>/dev/null || true
    fi
}

_omega_download_once() {
    local url="$1"
    local out_file="$2"
    local err_file="$3"
    local http_code="" rc=0

    rm -f "$out_file" "$err_file"

    if [[ "$url" == file://* ]]; then
        if [[ "${OMEGA_ALLOW_LOCAL_SOURCE:-0}" != "1" ]]; then
            printf 'LOCAL_SOURCE_DISABLED' > "$err_file"
            printf '000'
            return 2
        fi
        local local_path="${url#file://}"
        if [[ -f "$local_path" && -r "$local_path" ]]; then
            cp -f "$local_path" "$out_file" 2>"$err_file" || { printf '000'; return 1; }
            printf '200'
            return 0
        fi
        printf '404'
        return 2
    fi

    if [[ "$url" != https://* ]]; then
        printf 'NON_HTTPS_URL_BLOCKED' > "$err_file"
        printf '000'
        return 2
    fi

    if command -v curl >/dev/null 2>&1; then
        http_code="$(curl -sSL \
            --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --connect-timeout "$OMEGA_FETCH_CONNECT_TIMEOUT" \
            --max-time "$OMEGA_FETCH_MAX_TIME" \
            -o "$out_file" \
            -w '%{http_code}' \
            "$url" 2>"$err_file")" || rc=$?
        printf '%s' "${http_code:-000}"
        if [[ "$rc" -ne 0 ]]; then
            return 1
        fi
        if [[ "$http_code" == "200" ]]; then
            return 0
        fi
        case "$http_code" in
            400|401|403|404|410) return 2 ;;
            *) return 1 ;;
        esac
    fi

    if command -v wget >/dev/null 2>&1; then
        if wget --https-only --secure-protocol=TLSv1_2 \
            --timeout="$OMEGA_FETCH_MAX_TIME" --tries=1 \
            -S -q -O "$out_file" "$url" 2>"$err_file"; then
            printf '200'
            return 0
        fi
        http_code="$(awk '/^[[:space:]]*HTTP\/[0-9.]+/{c=$2} END{print c}' "$err_file" 2>/dev/null || true)"
        printf '%s' "${http_code:-000}"
        case "$http_code" in
            400|401|403|404|410) return 2 ;;
            *) return 1 ;;
        esac
    fi

    printf 'Не найдены утилиты curl или wget для загрузки с GitHub.' > "$err_file"
    printf '000'
    return 2
}

_omega_validate_staged_file() {
    local rel="$1"
    local tmp_file="$2"
    local expected actual

    if [[ ! -f "$tmp_file" || ! -s "$tmp_file" ]]; then
        _omega_loader_log "ERROR" "Загруженный файл ${rel} пуст или отсутствует."
        return 1
    fi
    if head -n 1 "$tmp_file" | grep -qiE '^[[:space:]]*<(!doctype|html)'; then
        _omega_loader_log "ERROR" "Вместо скрипта ${rel} получена HTML-страница."
        return 1
    fi
    if LC_ALL=C grep -q $'\r' "$tmp_file"; then
        _omega_loader_log "ERROR" "Файл ${rel} содержит недопустимые переводы строк CRLF."
        return 1
    fi
    if ! bash -n "$tmp_file" >/dev/null 2>&1; then
        _omega_loader_log "ERROR" "Синтаксическая проверка (bash -n) для загруженного файла ${rel} не пройдена."
        return 1
    fi

    expected="${_OMEGA_MANIFEST_SHA256[$rel]:-}"
    actual="$(_omega_sha256_of "$tmp_file")"
    if [[ -z "$expected" || "$actual" != "$expected" ]]; then
        _omega_loader_log "ERROR" "Ошибка SHA-256 для ${rel}: ожидалось ${expected:-<нет>}, получено ${actual:-<нет>}."
        return 1
    fi
    return 0
}

_omega_sync_local_sha256sums() {
    local sums_file="${OMEGA_ROOT}/SHA256SUMS"
    [[ -f "$sums_file" ]] || return 0
    if grep -Eq ' [ *](patch|docs|scripts)/| [ *]RELEASE\.txt$' "$sums_file"; then
        return 0
    fi
    local tmp_sums rel
    tmp_sums="$(mktemp "${OMEGA_ROOT}/.SHA256SUMS.XXXXXX")" || return 1
    if (
        cd "$OMEGA_ROOT" || exit 1
        : > "$tmp_sums"
        while IFS= read -r rel; do
            [[ -z "$rel" ]] && continue
            printf '%s  %s\n' "$(_omega_sha256_of "$rel")" "$rel" >> "$tmp_sums"
        done < <(find . -maxdepth 2 -type f -name '*.sh' | sed 's|^\./||' | LC_ALL=C sort)
    ); then
        _omega_apply_target_perms "$tmp_sums" "$OMEGA_ROOT" 0640
        mv -f "$tmp_sums" "$sums_file"
    else
        rm -f "$tmp_sums"
        return 1
    fi
}

_omega_sync_self_in_local_sha256sums() {
    local sums_file="${OMEGA_ROOT}/SHA256SUMS"
    [[ -f "$sums_file" && -w "$OMEGA_ROOT" ]] || return 0
    if grep -Eq ' [ *](patch|docs|scripts)/| [ *]RELEASE\.txt$' "$sums_file"; then
        return 0
    fi
    local self_hash cur_hash tmp_sums
    self_hash="$(_omega_sha256_of "${OMEGA_ROOT}/omega-proxy.sh")" || return 0
    cur_hash="$(awk '$2 ~ /^(\*|\.?\/)?omega-proxy\.sh$/ {print tolower($1); exit}' "$sums_file" 2>/dev/null || true)"
    [[ "$cur_hash" == "$self_hash" ]] && return 0

    tmp_sums="$(mktemp "${OMEGA_ROOT}/.SHA256SUMS.XXXXXX")" || return 1
    if { awk '$2 !~ /^(\*|\.?\/)?omega-proxy\.sh$/' "$sums_file"; printf '%s  omega-proxy.sh\n' "$self_hash"; } \
        | LC_ALL=C sort -k2,2 > "$tmp_sums"; then
        _omega_apply_target_perms "$tmp_sums" "$OMEGA_ROOT" 0640
        mv -f "$tmp_sums" "$sums_file"
    else
        rm -f "$tmp_sums"
        return 1
    fi
}

_omega_verify_loaded_manifest() {
    local root_dir="$1"
    local rel
    for rel in "${!_OMEGA_LOADED_FILES[@]}"; do
        if ! _omega_file_matches_manifest "$rel" "${root_dir}/${rel}"; then
            return 1
        fi
    done
    return 0
}

omega_ensure_files() {
    local missing=()
    local -A seen_missing=()
    local rel dst

    for rel in "$@"; do
        if [[ -z "${_OMEGA_MANIFEST_SHA256[$rel]:-}" ]]; then
            _omega_loader_log "ERROR" "Запрошен неизвестный файл вне манифеста ${OMEGA_BOOTSTRAP_VERSION}: ${rel}"
            return 1
        fi
        if [[ -n "${seen_missing[$rel]:-}" ]]; then
            continue
        fi
        dst="${OMEGA_ROOT}/${rel}"
        if ! _omega_file_matches_manifest "$rel" "$dst"; then
            seen_missing["$rel"]=1
            missing+=("$rel")
        fi
    done

    [[ "${#missing[@]}" -eq 0 ]] && return 0

    if [[ ! -w "$OMEGA_ROOT" ]]; then
        _omega_loader_log "ERROR" "Нет прав на запись в ${OMEGA_ROOT} для загрузки модулей (${missing[*]})."
        return 1
    fi
    _omega_check_free_space "$OMEGA_ROOT" || return 1

    local stage_dir
    stage_dir="$(mktemp -d "${OMEGA_ROOT}/.omega-fetch.XXXXXX")" || {
        _omega_loader_log "ERROR" "Не удалось создать временный каталог загрузки в ${OMEGA_ROOT}."
        return 1
    }
    _OMEGA_FETCH_TMPDIR="$stage_dir"

    local err_file="${stage_dir}/.fetch.err"
    local base_url="${OMEGA_REMOTE_BASE_URL%/}"
    local url staged_path attempt delay http_code dl_rc err_msg

    _omega_loader_log "INFO" "Загрузка недостающих/обновлённых модулей v${OMEGA_BOOTSTRAP_VERSION} (${#missing[@]} шт.) из ${base_url}..."

    for rel in "${missing[@]}"; do
        url="${base_url}/${rel}"
        staged_path="${stage_dir}/${rel}"
        mkdir -p "$(dirname "$staged_path")"

        attempt=1
        while true; do
            dl_rc=0
            http_code="$(_omega_download_once "$url" "$staged_path" "$err_file")" || dl_rc=$?
            if [[ "$dl_rc" -eq 0 ]]; then
                if _omega_validate_staged_file "$rel" "$staged_path"; then
                    break
                fi
                rm -rf -- "$stage_dir"
                _OMEGA_FETCH_TMPDIR=""
                return 1
            fi

            err_msg="$(head -n 1 "$err_file" 2>/dev/null || true)"
            if [[ "$dl_rc" -eq 2 || "$attempt" -ge "$OMEGA_FETCH_RETRIES" ]]; then
                _omega_loader_log "ERROR" "Не удалось загрузить ${rel} (URL: ${url}, HTTP: ${http_code}${err_msg:+, ${err_msg}})."
                rm -rf -- "$stage_dir"
                _OMEGA_FETCH_TMPDIR=""
                return 1
            fi

            delay=$(( attempt * 2 ))
            _omega_loader_log "WARNING" "Сбой загрузки ${rel} (попытка ${attempt}/${OMEGA_FETCH_RETRIES}, HTTP: ${http_code}). Повтор через ${delay}с..."
            sleep "$delay"
            attempt=$((attempt + 1))
        done
    done

    local target_dir
    for rel in "${missing[@]}"; do
        dst="${OMEGA_ROOT}/${rel}"
        target_dir="$(dirname "$dst")"
        if [[ ! -d "$target_dir" ]]; then
            mkdir -p "$target_dir"
            _omega_apply_target_perms "$target_dir" "$OMEGA_ROOT" 0750
        fi
        _omega_apply_target_perms "${stage_dir}/${rel}" "$OMEGA_ROOT" 0640
        mv -f "${stage_dir}/${rel}" "$dst"
    done

    rm -rf -- "$stage_dir"
    _OMEGA_FETCH_TMPDIR=""
    _omega_sync_local_sha256sums || true
    _omega_loader_log "INFO" "Загрузка и проверка SHA-256 завершены успешно (${#missing[@]} шт.)."
    return 0
}

_omega_collect_deps_dfs() {
    local item="$1"
    if [[ -n "${_OMEGA_DEP_VISITED[$item]:-}" ]]; then
        return 0
    fi
    _OMEGA_DEP_VISITED["$item"]=1

    local dep_str="${_OMEGA_MODULE_DEPS[$item]:-}"
    if [[ -n "$dep_str" ]]; then
        local -a deps=()
        local dep
        read -r -a deps <<< "$dep_str"
        for dep in "${deps[@]}"; do
            _omega_collect_deps_dfs "$dep"
        done
    fi
    _OMEGA_EXPANDED_FILES+=("$item")
}

omega_require_files() {
    _OMEGA_DEP_VISITED=()
    _OMEGA_EXPANDED_FILES=()
    local rel
    for rel in "$@"; do
        _omega_collect_deps_dfs "$rel"
    done

    omega_ensure_files "${_OMEGA_EXPANDED_FILES[@]}" || return 1
    for rel in "${_OMEGA_EXPANDED_FILES[@]}"; do
        if [[ -n "${_OMEGA_LOADED_FILES[$rel]:-}" ]]; then
            continue
        fi
        # shellcheck source=/dev/null
        source "${OMEGA_ROOT}/${rel}"
        _OMEGA_LOADED_FILES["$rel"]=1
    done
    return 0
}

_global_cleanup() {
    local rc=$?
    if [[ "$rc" -ne 0 && "${TX_ACTIVE:-0}" -eq 1 ]] && declare -F tx_rollback >/dev/null 2>&1; then
        tx_rollback "Аварийное завершение процесса (код ${rc})" 2>/dev/null || true
    fi
    if declare -F _caddy_cleanup_build >/dev/null 2>&1; then _caddy_cleanup_build 2>/dev/null || true; fi
    if declare -F _telemt_cleanup_build >/dev/null 2>&1; then _telemt_cleanup_build 2>/dev/null || true; fi
    if declare -F _telemt_mtproto_cleanup_tmp >/dev/null 2>&1; then _telemt_mtproto_cleanup_tmp 2>/dev/null || true; fi
    if declare -F _init_cleanup_temp >/dev/null 2>&1; then _init_cleanup_temp 2>/dev/null || true; fi
    if [[ -n "${_OMEGA_FETCH_TMPDIR:-}" && -d "${_OMEGA_FETCH_TMPDIR}" ]]; then
        rm -rf -- "${_OMEGA_FETCH_TMPDIR}" 2>/dev/null || true
    fi
    if declare -F lock_release >/dev/null 2>&1; then lock_release 2>/dev/null || true; fi
    if [[ "$rc" -ne 0 ]] && declare -F log_debug >/dev/null 2>&1; then
        log_debug "main" "Завершение работы с кодом ${rc}."
    fi
}
trap '_global_cleanup' EXIT
trap 'printf "\n"; if declare -F log_warning >/dev/null 2>&1; then log_warning "main" "Получен сигнал прерывания. Выполняется безопасная очистка..."; else printf "[WARNING] Получен сигнал прерывания. Выполняется безопасная очистка...\n" >&2; fi; exit 130' INT TERM

# Загрузка и проверка базового ядра, необходимого для запуска и главного меню
if ! omega_ensure_files \
    "core/constants.sh" \
    "core/logging.sh" \
    "core/ui.sh" \
    "core/lock.sh" \
    "core/checks.sh" \
    "core/state.sh"; then
    printf '[ERROR] Не удалось подготовить базовые модули ядра Omega_Proxy v%s.\n' "$OMEGA_BOOTSTRAP_VERSION" >&2
    exit 1
fi

# shellcheck source=core/constants.sh
source "${OMEGA_ROOT}/core/constants.sh"
_OMEGA_LOADED_FILES["core/constants.sh"]=1
# shellcheck source=core/logging.sh
source "${OMEGA_ROOT}/core/logging.sh"
_OMEGA_LOADED_FILES["core/logging.sh"]=1
# shellcheck source=core/ui.sh
source "${OMEGA_ROOT}/core/ui.sh"
_OMEGA_LOADED_FILES["core/ui.sh"]=1
# shellcheck source=core/lock.sh
source "${OMEGA_ROOT}/core/lock.sh"
_OMEGA_LOADED_FILES["core/lock.sh"]=1
# shellcheck source=core/checks.sh
source "${OMEGA_ROOT}/core/checks.sh"
_OMEGA_LOADED_FILES["core/checks.sh"]=1
# shellcheck source=core/state.sh
source "${OMEGA_ROOT}/core/state.sh"
_OMEGA_LOADED_FILES["core/state.sh"]=1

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
    local vless_uri vless_grpc_uri hy2_uri naive_uri awg_vpn_uri telemt_tg_url telemt_tme_url mieru_uri mieru_tcp_uri mieru_udp_uri telemt_mtproto_tg_url telemt_mtproto_tme_url tt_deeplink
    local xhttp_d hy2_d naive_d telemt_d xhttp_fp awg_port mieru_tr mieru_ports mieru_egress telemt_mtproto_port telemt_mtproto_sni tt_host tt_addr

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
        tt_deeplink="$(jq -r '.clients.trusttunnel_deeplink // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        tt_host="$(jq -r '.clients.trusttunnel_hostname // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
        tt_addr="$(jq -r '.clients.trusttunnel_address // empty' "$OMEGA_PORTAL_CONF" 2>/dev/null || true)"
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
    if protocols_is_enabled trusttunnel && [[ -n "$tt_deeplink" ]]; then
        printf '  [TrustTunnel] (SNI: %s, %s, HTTP/3 + HTTP/2):\n' "${tt_host:--}" "${tt_addr:--}"
        printf '    Deep Link:    %s\n' "$tt_deeplink"
        printf '    Файл .toml:   https://%s/download/trusttunnel_client.toml (после входа в портал)\n' "$portal_d"
    fi
    ui_line

    printf '%b4. Ссылки на подписки:%b\n' "$UI_BOLD" "$UI_RESET"
    printf '  [HAPP JSON + маршрутизация]\n'
    printf '    URL подписки: %s\n' "${happ_sub_url:--}"
    printf '    Deep Link:    %s\n' "${happ_url:--}"
    printf '  [Karing Clash YAML]\n'
    printf '    URL подписки: %s\n' "${karing_sub_url:--}"
    printf '    Deep Link:    %s\n' "${karing_url:--}"
    ui_line

    printf '%b5. Текущий статус работы сервисов:%b\n' "$UI_BOLD" "$UI_RESET"
    local svcs=(caddy.service xray.service)
    protocols_is_enabled amneziawg && svcs+=("awg-quick@${OMEGA_AWG_IFACE:-awg0}.service")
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
                if ! omega_require_files "modules/init_server.sh"; then
                    ui_pause
                    continue
                fi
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
                    if ! omega_require_files \
                        "core/secrets.sh" \
                        "core/backup.sh" \
                        "core/transaction.sh" \
                        "core/resources.sh" \
                        "core/domains.sh" \
                        "core/acme.sh"; then
                        ui_pause
                        continue
                    fi
                    protocols_select_interactive
                    local plan_steps=(
                        "Проверка RAM и настройка защищённого /swapfile 2 ГБ (если RAM < 2 ГБ)"
                        "Создание контрольной шифрованной резервной копии (age + SHA-256)"
                        "Настройка доменов (только для выбранных протоколов) и ACME TLS"
                        "Сборка и настройка фронтенда Caddy (80/443 TCP; 443 UDP свободен)"
                        "Установка Xray-core (VLESS XHTTP + vlessenc + Hysteria 2 + BLOCK РФ + автообновление geo-баз)"
                    )
                    if protocols_is_enabled naive; then
                        plan_steps+=("Настройка NaiveProxy (HTTP/2 forwardproxy + probe_resistance)")
                    fi
                    if protocols_is_enabled amneziawg; then
                        plan_steps+=("Установка AmneziaWG 3.1 DKMS (MTU 1280, nftables NAT/MSS, kernel watchdog)")
                    fi
                    if protocols_is_enabled telemt; then
                        plan_steps+=("Установка TeleMT (SOCKS5 Xray) + tproxy-server (Telegram Web Proxy)")
                    fi
                    if protocols_is_enabled mieru; then
                        plan_steps+=("Установка Mieru (TCP/UDP, DIRECT или Xray SOCKS5)")
                    fi
                    if protocols_is_enabled trusttunnel; then
                        plan_steps+=("Установка TrustTunnel (HTTP/3 QUIC + HTTP/2 TLS, изолированный порт)")
                    fi
                    plan_steps+=(
                        "Генерация единого оформления Zensical на активных доменах"
                        "Развёртывание портала авторизации (Fail2ban) и панели конфигов/подписок"
                    )
                    ui_print_plan "Установка ${OMEGA_APP_NAME} v${OMEGA_VERSION}" "${plan_steps[@]}"
                    if ui_confirm "Приступить к установке выбранных компонентов?" "Y"; then
                        local req_mods=(
                            "modules/caddy.sh"
                            "modules/xray.sh"
                            "modules/decoys.sh"
                            "modules/portal.sh"
                        )
                        if protocols_is_enabled amneziawg; then
                            req_mods+=("modules/amneziawg.sh")
                        fi
                        if protocols_is_enabled telemt; then
                            req_mods+=("modules/telemt.sh" "modules/telemt_mtproto.sh")
                        fi
                        if protocols_is_enabled mieru; then
                            req_mods+=("modules/mieru.sh")
                        fi
                        if protocols_is_enabled trusttunnel; then
                            req_mods+=("modules/trusttunnel.sh")
                        fi
                        if ! omega_require_files "${req_mods[@]}"; then
                            protocols_reset_selection
                            ui_pause
                            continue
                        fi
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
                            if protocols_is_enabled trusttunnel && [[ "$existing_acme" == "dns01" ]] \
                                && [[ -z "$(jq -r '.domains.roles.trusttunnel // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)" ]]; then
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
                        if protocols_is_enabled trusttunnel; then
                            trusttunnel_install_and_configure
                        else
                            state_update_jq '.proxy.components.trusttunnel = "disabled"'
                            log_info "main" "TrustTunnel пропущен по выбору пользователя."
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
                elif omega_require_files \
                    "core/secrets.sh" \
                    "core/backup.sh" \
                    "core/transaction.sh" \
                    "core/resources.sh" \
                    "core/domains.sh" \
                    "core/acme.sh" \
                    "modules/maintenance.sh"; then
                    maintenance_menu_run
                else
                    ui_pause
                fi
                ;;
            4)
                if [[ "$proxy_installed" != "true" ]]; then
                    log_warning "main" "Нельзя выполнить переустановку: отсутствует установленная конфигурация Omega_Proxy."
                    ui_pause
                elif omega_require_files \
                    "core/secrets.sh" \
                    "core/backup.sh" \
                    "core/transaction.sh" \
                    "core/resources.sh" \
                    "core/domains.sh" \
                    "core/acme.sh" \
                    "modules/reinstall.sh"; then
                    reinstall_menu_run
                else
                    ui_pause
                fi
                ;;
            5)
                if [[ "$proxy_installed" != "true" ]]; then
                    log_warning "main" "Нельзя сменить IP/домен: Omega_Proxy ещё не установлен."
                    ui_pause
                elif omega_require_files \
                    "core/secrets.sh" \
                    "core/backup.sh" \
                    "core/transaction.sh" \
                    "core/resources.sh" \
                    "core/domains.sh" \
                    "core/acme.sh" \
                    "modules/migrate.sh"; then
                    migrate_menu_run
                else
                    ui_pause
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

    # Синхронизация записи omega-proxy.sh в локальном кэше SHA256SUMS при обновлении загрузчика
    _omega_sync_self_in_local_sha256sums

    # Проверка целостности SHA-256 перед выполнением логики
    verify_script_integrity "$OMEGA_ROOT"

    check_supported_os
    check_arch_and_kernel
    check_resources
    check_network_and_ip
    state_init_file

    if [[ "${1:-}" == "--resume-init" ]]; then
        omega_require_files "modules/init_server.sh" || exit 1
        init_server_resume
    fi

    main_loop
}

main "$@"
