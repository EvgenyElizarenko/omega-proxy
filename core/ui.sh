#!/usr/bin/env bash
# Omega_Proxy — ANSI TUI, валидация ввода, подтверждение опасных операций

readonly UI_RESET="\033[0m"
readonly UI_BOLD="\033[1m"
readonly UI_DIM="\033[2m"
readonly UI_RED="\033[0;31m"
# shellcheck disable=SC2034
readonly UI_GREEN="\033[0;32m"
readonly UI_YELLOW="\033[0;33m"
# shellcheck disable=SC2034
readonly UI_BLUE="\033[0;34m"
readonly UI_CYAN="\033[0;36m"

ui_line() {
    printf '%b%s%b\n' "$UI_DIM" "────────────────────────────────────────────────────────────────────────" "$UI_RESET"
}

ui_header() {
    local title="$1"
    printf '\n'
    ui_line
    printf '%b  %s%b\n' "${UI_BOLD}${UI_CYAN}" "$title" "$UI_RESET"
    ui_line
}

ui_print_plan() {
    local title="$1"
    shift
    printf '\n%b[ПЛАН ДЕЙСТВИЙ] %s%b\n' "${UI_BOLD}${UI_YELLOW}" "$title" "$UI_RESET"
    local idx=1
    local item
    for item in "$@"; do
        printf '  %b%d.%b %s\n' "$UI_CYAN" "$idx" "$UI_RESET" "$item"
        idx=$((idx + 1))
    done
    printf '\n'
}

ui_confirm() {
    local prompt="$1"
    local default="${2:-N}"
    local answer hint

    if [[ "$default" =~ ^[Yy]$ ]]; then
        hint="[Y/n]"
    else
        hint="[y/N]"
    fi

    while true; do
        printf '%b%s %s: %b' "$UI_BOLD" "$prompt" "$hint" "$UI_RESET"
        IFS= read -r answer || return 1
        answer="${answer:-$default}"
        case "$answer" in
            [Yy]|[Yy][Ee][Ss]|[Дд]|[Дд][Аа]) return 0 ;;
            [Nn]|[Nn][Oo]|[Нн]|[Нн][Ее][Тт]) return 1 ;;
            *) printf '%bВведите y (да) или n (нет).%b\n' "$UI_YELLOW" "$UI_RESET" ;;
        esac
    done
}

# Строгое подтверждение опасной операции вводом точного слова
ui_confirm_word() {
    local prompt="$1"
    local expected="$2"
    local answer
    printf '%b%s (введите %s для подтверждения): %b' "${UI_BOLD}${UI_YELLOW}" "$prompt" "$expected" "$UI_RESET"
    IFS= read -r answer || return 1
    [[ "$answer" == "$expected" ]]
}

ui_pause() {
    printf '\n%bНажмите Enter для продолжения...%b' "$UI_DIM" "$UI_RESET"
    IFS= read -r _ || true
}

ui_read_secret_confirmed() {
    local label="$1"
    local min_len="${2:-12}"
    local __outvar="$3"
    local p1 p2

    while true; do
        printf '%b%s (минимум %d символов, ввод скрыт): %b' "$UI_BOLD" "$label" "$min_len" "$UI_RESET" >&2
        IFS= read -rs p1 || return 1
        printf '\n' >&2

        if (( ${#p1} < min_len )); then
            printf '%bПароль слишком короткий (требуется не менее %d символов).%b\n' "$UI_RED" "$min_len" "$UI_RESET" >&2
            continue
        fi

        printf '%bПовторите %s: %b' "$UI_BOLD" "$label" "$UI_RESET" >&2
        IFS= read -rs p2 || return 1
        printf '\n' >&2

        if [[ "$p1" != "$p2" ]]; then
            printf '%bВведённые значения не совпадают. Повторите ввод.%b\n' "$UI_RED" "$UI_RESET" >&2
            p1=""
            p2=""
            continue
        fi

        printf -v "$__outvar" '%s' "$p1"
        p1=""
        p2=""
        return 0
    done
}

ui_is_reserved_port() {
    local port="$1"
    local r
    for r in "${OMEGA_RESERVED_PORTS[@]}"; do
        if [[ "$port" == "$r" ]]; then
            return 0
        fi
    done
    return 1
}
