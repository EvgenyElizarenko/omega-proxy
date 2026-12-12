#!/usr/bin/env bash
# Синхронизация встроенного SHA-256 манифеста в omega-proxy.sh и корневого SHA256SUMS.
# Использование:
#   ./scripts/sync-manifest.sh         — обновить манифест в omega-proxy.sh и пересчитать SHA256SUMS
#   ./scripts/sync-manifest.sh --check — проверить соответствие без изменения файлов (для CI)

set -Eeuo pipefail

MODE="update"
if [[ "${1:-}" == "--check" ]]; then
    MODE="check"
elif [[ -n "${1:-}" ]]; then
    printf 'Использование: %s [--check]\n' "$0" >&2
    exit 2
fi

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"

TMP_DIR="$(mktemp -d /tmp/omega-sync-manifest.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

BLOCK_FILE="${TMP_DIR}/manifest.block"
CURRENT_FILE="${TMP_DIR}/current.block"

{
    printf '# BEGIN_OMEGA_MANIFEST\n'
    printf 'declare -rA _OMEGA_MANIFEST_SHA256=(\n'
    while IFS= read -r rel; do
        [[ -z "$rel" ]] && continue
        hash="$(sha256sum "$rel" | awk '{print tolower($1)}')"
        printf '    ["%s"]="%s"\n' "$rel" "$hash"
    done < <(find core modules -maxdepth 1 -type f -name '*.sh' | LC_ALL=C sort)
    printf ')\n'
    printf '# END_OMEGA_MANIFEST\n'
} > "$BLOCK_FILE"

if [[ "$MODE" == "check" ]]; then
    awk '
        /^# BEGIN_OMEGA_MANIFEST$/ { p=1 }
        p { print }
        /^# END_OMEGA_MANIFEST$/ { p=0 }
    ' omega-proxy.sh > "$CURRENT_FILE"

    if ! diff -u "$CURRENT_FILE" "$BLOCK_FILE"; then
        echo "FAIL: встроенный манифест _OMEGA_MANIFEST_SHA256 в omega-proxy.sh устарел. Запустите ./scripts/sync-manifest.sh" >&2
        exit 1
    fi
    echo "EMBEDDED_MANIFEST_CHECK: PASS"
    exit 0
fi

OUT_MAIN="${TMP_DIR}/omega-proxy.sh.new"
awk -v blk="$BLOCK_FILE" '
BEGIN {
    in_blk = 0; replaced = 0;
}
/^# BEGIN_OMEGA_MANIFEST$/ {
    while ((getline l < blk) > 0) print l;
    close(blk);
    in_blk = 1;
    replaced = 1;
    next;
}
/^# END_OMEGA_MANIFEST$/ {
    in_blk = 0;
    next;
}
!in_blk { print }
END {
    if (replaced != 1) {
        print "ERROR: маркеры BEGIN_OMEGA_MANIFEST/END_OMEGA_MANIFEST не найдены" > "/dev/stderr";
        exit 2;
    }
}
' omega-proxy.sh > "$OUT_MAIN"

chmod --reference=omega-proxy.sh "$OUT_MAIN" 2>/dev/null || chmod 0755 "$OUT_MAIN"
mv -f "$OUT_MAIN" omega-proxy.sh
bash -n omega-proxy.sh

TMP_SUMS="${TMP_DIR}/SHA256SUMS.new"
: > "$TMP_SUMS"
while IFS= read -r rel; do
    [[ -z "$rel" ]] && continue
    hash="$(sha256sum "$rel" | awk '{print tolower($1)}')"
    printf '%s  %s\n' "$hash" "$rel" >> "$TMP_SUMS"
done < <(find . -maxdepth 3 -type f ! -name 'SHA256SUMS' ! -path './.*' | sed 's|^\./||' | LC_ALL=C sort)

mv -f "$TMP_SUMS" SHA256SUMS
sha256sum -c SHA256SUMS >/dev/null
printf 'SYNC_MANIFEST: PASS (embedded=%s modules, SHA256SUMS=%s files)\n' \
    "$(grep -c '^[[:space:]]*\["' "$BLOCK_FILE")" "$(wc -l < SHA256SUMS)"
