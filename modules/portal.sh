#!/usr/bin/env bash
# Omega_Proxy — Этап 7.2: Портал авторизации (основной домен) и панель конфигов/подписок (поддомен портала)
# - HAPP JSON-подписка с маршрутизацией (RU/LAN direct, torrent/ads block, остальное proxy)
# - Клиентский VLESS XHTTP: mode=stream-up, выбранный uTLS fingerprint (по умолчанию firefox)
# - On-demand генерация QR по кнопке (/api/qr/<kind>) + ссылки скачивания HAPP/Karing
# - AmneziaWG 3.1: vpn:// (Qt qCompress + Base64URL) без QR, I1=<b 0xc700000001><r 32> (без тегов c и t)
# - Вкладка Amnezia Routing: прямые ссылки на готовые правила lib4u/amnezia-tunneling-ru

_portal_install_deps() {
    local pkgs=()
    command -v python3 >/dev/null 2>&1 || pkgs+=("python3")
    command -v qrencode >/dev/null 2>&1 || pkgs+=("qrencode")
    if (( ${#pkgs[@]} > 0 )); then
        log_info "portal" "Установка зависимостей портала (${pkgs[*]})..."
        DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::ForceIPv4=true update -qq
        if ! DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::ForceIPv4=true -y install --no-install-recommends "${pkgs[@]}"; then
            log_error "portal" "Не удалось установить пакеты: ${pkgs[*]}"
            return 1
        fi
    fi
}

_portal_ensure_user_and_dirs() {
    if ! id -u "$OMEGA_PORTAL_USER" >/dev/null 2>&1; then
        useradd --system --home-dir /var/lib/omega-portal --no-create-home \
            --shell /usr/sbin/nologin --user-group "$OMEGA_PORTAL_USER"
        log_info "portal" "Создан системный пользователь '${OMEGA_PORTAL_USER}' (без shell)."
    fi

    mkdir -p "$OMEGA_PORTAL_ETC_DIR" "$OMEGA_PORTAL_LIB_DIR" "$OMEGA_PORTAL_LOG_DIR"
    chown "${OMEGA_PORTAL_USER}:${OMEGA_PORTAL_USER}" "$OMEGA_PORTAL_ETC_DIR" "$OMEGA_PORTAL_LOG_DIR"
    chmod 0700 "$OMEGA_PORTAL_ETC_DIR"
    chmod 0750 "$OMEGA_PORTAL_LOG_DIR"

    chown root:root "$OMEGA_PORTAL_LIB_DIR"
    chmod 0755 "$OMEGA_PORTAL_LIB_DIR"

    touch "$OMEGA_PORTAL_LOG"
    chown "${OMEGA_PORTAL_USER}:${OMEGA_PORTAL_USER}" "$OMEGA_PORTAL_LOG"
    chmod 0640 "$OMEGA_PORTAL_LOG"
}

_portal_choose_credentials() {
    local existing_u existing_p
    existing_u="$(secrets_get '.portal.user')"
    existing_p="$(secrets_get '.portal.password')"
    if [[ -n "$existing_u" && -n "$existing_p" && -n "$(secrets_get '.portal.cookie_secret')" && -n "$(secrets_get '.portal.sub_token')" ]]; then
        log_info "portal" "Найдены существующие учётные данные портала авторизации (логин: ${existing_u}) — переиспользование."
        return 0
    fi

    local p_user p_pass gen_pass
    gen_pass="$(secrets_gen_alnum 20)"

    printf '\n%bНастройка учётных данных портала авторизации%b\n' "$UI_BOLD" "$UI_RESET"
    printf '  Логин по умолчанию: %badmin%b\n' "$UI_CYAN" "$UI_RESET"
    printf '%bВведите логин [Enter = admin]: %b' "$UI_BOLD" "$UI_RESET"
    IFS= read -r p_user || return 1
    p_user="${p_user:-admin}"
    if [[ ! "$p_user" =~ ^[A-Za-z0-9._-]{3,32}$ ]]; then
        log_warning "portal" "Недопустимые символы в логине — используется 'admin'."
        p_user="admin"
    fi

    printf '%bВведите пароль (от 10 символов; Enter = сгенерировать автоматически): %b' "$UI_BOLD" "$UI_RESET"
    IFS= read -rs p_pass || return 1
    printf '\n'
    if [[ -z "$p_pass" ]]; then
        p_pass="$gen_pass"
        printf '  %bСгенерирован пароль портала (сохраните его, в логах не сохраняется):%b %s\n' "$UI_YELLOW" "$UI_RESET" "$p_pass"
    elif (( ${#p_pass} < 10 )); then
        log_warning "portal" "Пароль короче 10 символов — сгенерирован криптостойкий пароль."
        p_pass="$gen_pass"
        printf '  %bСгенерирован пароль портала (сохраните его, в логах не сохраняется):%b %s\n' "$UI_YELLOW" "$UI_RESET" "$p_pass"
    fi

    secrets_ensure_portal "$p_user" "$p_pass" || return 1
}

_portal_detect_public_ipv4() {
    local ip=""
    ip="$(jq -r '.server.ipv4 // .network.ipv4 // empty' "$OMEGA_CONFIG_FILE" 2>/dev/null || true)"
    if [[ -z "$ip" ]]; then
        ip="$(curl -4fsS --max-time 6 https://api.ipify.org 2>/dev/null || true)"
    fi
    if [[ -z "$ip" ]]; then
        local wan_if
        wan_if="$(ip -4 route show default 2>/dev/null | awk '/default/ {print $5; exit}')"
        if [[ -n "$wan_if" ]]; then
            ip="$(ip -4 -o addr show dev "$wan_if" scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}')"
        fi
    fi
    printf '%s' "$ip"
}

# Гарантирует отсутствие тегов c и t в сохранённом I1 AmneziaWG
_portal_sanitize_awg_i1() {
    local cur_i1
    cur_i1="$(secrets_get '.amneziawg.i1')"
    if [[ "$cur_i1" == *"<t>"* || "$cur_i1" == *"<c>"* || -z "$cur_i1" ]]; then
        secrets_update_jq '.amneziawg.i1 = "<b 0xc700000001><r 32>"'
        log_info "portal" "Обновлён клиентский параметр AmneziaWG I1 -> <b 0xc700000001><r 32>."
    fi
}

# Запись исполняемого сервера /usr/local/libexec/omega-portal/server.py
_portal_write_server_py() {
    local dst_file="$1"
    cat > "$dst_file" <<'PYEOF'
#!/usr/bin/env python3
"""Omega_Proxy Authorization & Configuration Portal (Unix-socket HTTP/1.1 daemon behind Caddy)."""

import base64
import hashlib
import hmac
import html
import http.cookies
import http.server
import json
import os
import signal
import socketserver
import subprocess
import threading
import time
import urllib.parse
from pathlib import Path

CONFIG_PATH = os.environ.get("OMEGA_PORTAL_CONF", "/etc/omega-portal/portal.json")
SOCK_PATH = os.environ.get("OMEGA_PORTAL_SOCK", "/run/omega-portal/portal.sock")
WWW_ROOT = Path(os.environ.get("OMEGA_WWW_DIR", "/var/www/omega-proxy"))
AUTH_LOG = Path(os.environ.get("OMEGA_PORTAL_LOG", "/var/log/omega-portal/auth.log"))

SESSION_TTL = 43200  # 12 hours
MAX_FAILS = 5
FAIL_WINDOW = 600
LOCKOUT_LADDER = (30, 120, 600)
MIN_FAIL_DELAY = 0.42

with open(CONFIG_PATH, "r", encoding="utf-8") as _f:
    CFG = json.load(_f)

COOKIE_KEY = bytes.fromhex(CFG["auth"]["cookie_secret"])
PASS_SALT = bytes.fromhex(CFG["auth"]["pass_salt"])
PASS_HASH = bytes.fromhex(CFG["auth"]["pass_hash"])
AUTH_USER = CFG["auth"]["user"]
SUB_TOKEN = CFG["auth"]["sub_token"]

BASE_DOMAIN = CFG["domains"]["base"].lower()
PORTAL_DOMAIN = CFG["domains"]["portal"].lower()

_lock = threading.Lock()
_attempts = {}
_log_lock = threading.Lock()
_qr_lock = threading.Lock()
_qr_cache = {}


def log_auth_event(event: str, ip: str, user: str = "", extra: str = "") -> None:
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    safe_user = "".join(ch for ch in (user or "-")[:32] if ch.isalnum() or ch in "._-")
    safe_ip = "".join(ch for ch in (ip or "unknown")[:64] if ch.isalnum() or ch in ".:-")
    line = f"{ts} {event} ip={safe_ip} user={safe_user}"
    if extra:
        line += f" {extra}"
    line += "\n"
    with _log_lock:
        try:
            with open(AUTH_LOG, "a", encoding="utf-8") as lf:
                lf.write(line)
        except OSError:
            pass


def load_theme() -> dict:
    tpath = WWW_ROOT / "theme.json"
    try:
        with open(tpath, "r", encoding="utf-8") as tf:
            return json.load(tf)
    except OSError:
        return {
            "brand": "Operations Portal",
            "portal_title": "Operations Portal",
            "portal_subtitle": "Sign in with your operator credentials to continue.",
            "year": time.strftime("%Y", time.gmtime()),
        }


def get_qr_svg(kind: str) -> bytes | None:
    targets = CFG.get("qr_targets", {})
    payload = targets.get(kind)
    if not payload:
        return None
    with _qr_lock:
        cached = _qr_cache.get(kind)
        if cached is not None:
            return cached
    res = subprocess.run(
        ["qrencode", "-t", "SVG", "--inline", "-m", "2", "-l", "M", "-o", "-"],
        input=payload.encode("utf-8"),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
    )
    svg_bytes = res.stdout
    with _qr_lock:
        _qr_cache[kind] = svg_bytes
    return svg_bytes


def check_lockout(ip: str) -> int:
    now = time.time()
    with _lock:
        rec = _attempts.get(ip)
        if not rec:
            return 0
        rem = int(rec["lock_until"] - now)
        return rem if rem > 0 else 0


def record_failure(ip: str, user: str) -> tuple[int, int]:
    now = time.time()
    with _lock:
        rec = _attempts.setdefault(ip, {"fails": [], "lock_until": 0.0, "strikes": 0})
        rec["fails"] = [t for t in rec["fails"] if now - t <= FAIL_WINDOW]
        rec["fails"].append(now)
        cnt = len(rec["fails"])
        lock_sec = 0
        if cnt >= MAX_FAILS:
            idx = min(rec["strikes"], len(LOCKOUT_LADDER) - 1)
            lock_sec = LOCKOUT_LADDER[idx]
            rec["lock_until"] = now + lock_sec
            rec["strikes"] += 1
            rec["fails"] = []
    log_auth_event("AUTH_FAIL", ip, user, f"attempts={cnt} lockout={lock_sec}")
    return cnt, lock_sec


def clear_failures(ip: str) -> None:
    with _lock:
        _attempts.pop(ip, None)


def verify_password(username: str, password: str) -> bool:
    t0 = time.monotonic()
    derived = hashlib.scrypt(
        password.encode("utf-8"),
        salt=PASS_SALT,
        n=16384,
        r=8,
        p=1,
        dklen=32,
    )
    ok_user = hmac.compare_digest(username.encode("utf-8"), AUTH_USER.encode("utf-8"))
    ok_pass = hmac.compare_digest(derived, PASS_HASH)
    ok = ok_user and ok_pass
    if not ok:
        elapsed = time.monotonic() - t0
        if elapsed < MIN_FAIL_DELAY:
            time.sleep(MIN_FAIL_DELAY - elapsed)
    return ok


def issue_session_cookie(username: str) -> str:
    exp = int(time.time()) + SESSION_TTL
    nonce = base64.urlsafe_b64encode(os.urandom(12)).rstrip(b"=").decode("ascii")
    payload = f"{username}|{exp}|{nonce}".encode("utf-8")
    p_b64 = base64.urlsafe_b64encode(payload).rstrip(b"=").decode("ascii")
    sig = hmac.new(COOKIE_KEY, p_b64.encode("ascii"), hashlib.sha256).digest()
    s_b64 = base64.urlsafe_b64encode(sig).rstrip(b"=").decode("ascii")
    token = f"{p_b64}.{s_b64}"
    return (
        f"omega_sid={token}; Domain=.{BASE_DOMAIN}; Path=/; "
        f"HttpOnly; Secure; SameSite=Lax; Max-Age={SESSION_TTL}"
    )


def clear_session_cookie() -> str:
    return (
        f"omega_sid=; Domain=.{BASE_DOMAIN}; Path=/; "
        f"HttpOnly; Secure; SameSite=Lax; Max-Age=0"
    )


def verify_session(cookie_header: str) -> bool:
    if not cookie_header:
        return False
    jar = http.cookies.SimpleCookie()
    try:
        jar.load(cookie_header)
    except http.cookies.CookieError:
        return False
    morsel = jar.get("omega_sid")
    if not morsel or "." not in morsel.value:
        return False
    p_b64, s_b64 = morsel.value.split(".", 1)
    expected_sig = base64.urlsafe_b64encode(
        hmac.new(COOKIE_KEY, p_b64.encode("ascii"), hashlib.sha256).digest()
    ).rstrip(b"=").decode("ascii")
    if not hmac.compare_digest(s_b64, expected_sig):
        return False
    try:
        pad = "=" * (-len(p_b64) % 4)
        raw = base64.urlsafe_b64decode((p_b64 + pad).encode("ascii")).decode("utf-8")
        user, exp_str, _nonce = raw.split("|", 2)
        if not hmac.compare_digest(user, AUTH_USER):
            return False
        return int(exp_str) > int(time.time())
    except Exception:
        return False


def render_login_page(theme: dict, error_msg: str = "", lock_sec: int = 0) -> bytes:
    brand = html.escape(theme.get("brand", "Operations Portal"))
    title = html.escape(theme.get("portal_title", "Operations Portal"))
    subtitle = html.escape(theme.get("portal_subtitle", "Sign in with your operator credentials to continue."))
    year = html.escape(str(theme.get("year", "2026")))
    dom = html.escape(BASE_DOMAIN)

    alert_html = ""
    disabled_attr = ""
    if lock_sec > 0:
        disabled_attr = " disabled"
        alert_html = (
            f'<div class="alert-error" role="alert">'
            f'<span>Too many failed login attempts. Access temporarily locked for '
            f'<strong id="lockCountdown" data-seconds="{lock_sec}">{lock_sec}</strong>s.</span>'
            f'</div>'
        )
    elif error_msg:
        alert_html = f'<div class="alert-error" role="alert"><span>{html.escape(error_msg)}</span></div>'

    page = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{title} — {brand}</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/style.css">
  <script src="/theme.js"></script>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="topbar-left">
        <a class="brand" href="/"><img src="/favicon.svg" alt=""><span>{brand}</span></a>
        <nav class="nav-tabs">
          <a class="nav-tab active" href="/">Portal</a>
          <a class="nav-tab" href="/policy.html">Terms of Use</a>
        </nav>
      </div>
      <div class="topbar-right">
        <button type="button" class="icon-btn" id="themeToggleBtn">Light</button>
      </div>
    </div>
  </header>
  <main class="center-shell">
    <section class="card auth-card">
      <span class="pill"><span class="pill-dot"></span>{dom}</span>
      <h1>{title}</h1>
      <p class="subtitle">{subtitle}</p>
      {alert_html}
      <form method="post" action="/auth/login" autocomplete="off">
        <div class="form-group">
          <label class="form-label" for="usernameInput">Operator ID</label>
          <input class="input" id="usernameInput" name="username" type="text" required autocomplete="username" placeholder="Enter your operator ID"{disabled_attr}>
        </div>
        <div class="form-group">
          <label class="form-label" for="passwordInput">Access Key</label>
          <div class="input-wrap">
            <input class="input has-toggle" id="passwordInput" name="password" type="password" required autocomplete="current-password" placeholder="Enter your access key"{disabled_attr}>
            <button type="button" class="pwd-toggle" id="pwdToggleBtn">Show</button>
          </div>
        </div>
        <button type="submit" class="btn btn-primary btn-block" id="loginSubmitBtn"{disabled_attr}>Sign In</button>
      </form>
    </section>
  </main>
  <footer>
    <div class="footer-inner">
      <span>&copy; {year} {brand}. All rights reserved.</span>
      <span><a href="/policy.html">Terms of Use</a></span>
    </div>
  </footer>
</body>
</html>
"""
    return page.encode("utf-8")


def render_dashboard_page(theme: dict) -> bytes:
    brand = html.escape(theme.get("brand", "Operations Portal"))
    year = html.escape(str(theme.get("year", "2026")))
    c = CFG["clients"]

    xhttp_fp = html.escape(c.get("xhttp_fp", "firefox"))
    happ_sub_url = html.escape(c["happ_sub_url"])
    happ_url = html.escape(c["happ_url"])
    karing_sub_url = html.escape(c["karing_sub_url"])
    karing_url = html.escape(c["karing_url"])
    en = CFG.get("enabled_protocols") or {"xray": True, "naive": True, "amneziawg": True, "telemt": True, "mieru": False, "telemt_mtproto": False, "trusttunnel": False}
    en_naive = bool(en.get("naive", True))
    en_awg = bool(en.get("amneziawg", True))
    en_telemt = bool(en.get("telemt", True))
    en_mieru = bool(en.get("mieru", False))
    en_mtproto = bool(en.get("telemt_mtproto", False))
    en_tt = bool(en.get("trusttunnel", False))

    vless_uri = html.escape(c["vless_uri"])
    vless_grpc_uri = html.escape(c.get("vless_grpc_uri", ""))
    hy2_uri = html.escape(c["hy2_uri"])
    naive_uri = html.escape(c.get("naive_uri", ""))
    naive_json = html.escape(c.get("naive_json", ""))
    awg_vpn_uri = html.escape(c.get("awg_vpn_uri", ""))
    awg_conf = html.escape(c.get("awg_conf", ""))
    telemt_tg = html.escape(c.get("telemt_tg_url", ""))
    telemt_tme = html.escape(c.get("telemt_tme_url", ""))
    telemt_srv_path = html.escape(c.get("telemt_server_path", ""))
    telemt_enc_sec = html.escape(c.get("telemt_encoded_secret", ""))
    mieru_uri = html.escape(c.get("mieru_uri", ""))
    mieru_tcp_uri = html.escape(c.get("mieru_tcp_uri", ""))
    mieru_udp_uri = html.escape(c.get("mieru_udp_uri", ""))
    mieru_json = html.escape(c.get("mieru_json", ""))
    mieru_tr = html.escape(c.get("mieru_transport", ""))
    mieru_ports = html.escape(c.get("mieru_ports", ""))
    mieru_egress = html.escape(c.get("mieru_egress", "direct"))
    mtproto_tg = html.escape(c.get("telemt_mtproto_tg_url", ""))
    mtproto_tme = html.escape(c.get("telemt_mtproto_tme_url", ""))
    mtproto_port = html.escape(str(c.get("telemt_mtproto_port", "")))
    mtproto_sni = html.escape(c.get("telemt_mtproto_sni", ""))
    tt_deeplink = html.escape(c.get("trusttunnel_deeplink", ""))
    tt_toml = html.escape(c.get("trusttunnel_toml", ""))
    tt_host = html.escape(c.get("trusttunnel_hostname", ""))
    tt_addr = html.escape(c.get("trusttunnel_address", ""))
    tt_user = html.escape(c.get("trusttunnel_user", ""))
    tt_pass = html.escape(c.get("trusttunnel_password", ""))
    tt_crak = html.escape(c.get("trusttunnel_crak", ""))

    show_naive = bool(en_naive and naive_uri)
    show_mieru = bool(en_mieru and (mieru_tcp_uri or mieru_udp_uri or mieru_uri or mieru_json))
    show_nm = show_naive or show_mieru
    show_telemt = bool(en_telemt and telemt_tg)
    show_mtproto = bool(en_mtproto and mtproto_tg)
    show_tg = show_telemt or show_mtproto
    show_tt = bool(en_tt and (tt_deeplink or tt_toml))

    tab_btn_nm = '      <button type="button" class="tab-btn" data-tab-target="tab-naive-mieru">NaiveProxy / Mieru</button>\n' if show_nm else ""
    tab_btn_tg = '      <button type="button" class="tab-btn" data-tab-target="tab-telegram">Telegram</button>\n' if show_tg else ""
    tab_btn_tt = '      <button type="button" class="tab-btn" data-tab-target="tab-trusttunnel">TrustTunnel</button>\n' if show_tt else ""
    tab_btn_awg = (
        '      <button type="button" class="tab-btn" data-tab-target="tab-awg">AmneziaWG 3.1</button>\n'
        '      <button type="button" class="tab-btn" data-tab-target="tab-awg-routing">Amnezia Routing</button>\n'
    ) if en_awg else ""

    tt_crak_row = f"\n          <tr><th>TLS Auth Key</th><td><code>{tt_crak}</code></td></tr>" if tt_crak else ""
    sec_tt = f"""
    <section class="card tab-panel" id="tab-trusttunnel">
      <h2>TrustTunnel</h2>
      <div class="sub-card">
        <strong>Deep Link (<code>tt://</code>)</strong>
        <div class="code-box" id="code-tt-link">{tt_deeplink}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-tt-link">Copy tt:// Link</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/trusttunnel" data-qr-title="TrustTunnel">QR</button>
        </div>
        <table class="kv-table">
          <tr><th>Host / SNI</th><td>{tt_host}</td></tr>
          <tr><th>Address / Port</th><td>{tt_addr}</td></tr>
          <tr><th>Transport</th><td>HTTP/3 (QUIC) / HTTP/2 (TLS)</td></tr>
          <tr><th>Username</th><td>{tt_user}</td></tr>
          <tr><th>Password</th><td>{tt_pass}</td></tr>{tt_crak_row}
        </table>
      </div>
      <div class="sub-card" style="margin-bottom:0;">
        <strong>Client Configuration (<code>trusttunnel_client.toml</code>)</strong>
        <div class="actions-row" style="margin-top:10px;">
          <a class="btn btn-primary btn-sm" href="/download/trusttunnel_client.toml">Download .toml File</a>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-tt-toml">Copy TOML</button>
        </div>
        <div class="code-box" id="code-tt-toml" style="margin-bottom:0;">{tt_toml}</div>
      </div>
    </section>
""" if show_tt else ""

    sec_awg = f"""
    <section class="card tab-panel" id="tab-awg">
      <h2>AmneziaWG 3.1</h2>
      <div class="sub-card">
        <strong>AmneziaVPN Key (<code>vpn://</code>)</strong>
        <div class="code-box" id="code-awg-vpn">{awg_vpn_uri}</div>
        <div class="actions-row" style="margin-bottom:0;">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-awg-vpn">Copy vpn:// Key</button>
          <a class="btn btn-secondary btn-sm" href="https://amnezia.org/downloads" target="_blank" rel="noopener noreferrer">Download AmneziaVPN</a>
        </div>
      </div>

      <div class="sub-card" style="margin-bottom:0;">
        <strong>Configuration File (<code>.conf</code>)</strong>
        <div class="actions-row" style="margin-top:10px;">
          <a class="btn btn-primary btn-sm" href="/download/amneziawg.conf">Download .conf File</a>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-awg">Copy .conf</button>
        </div>
        <div class="code-box" id="code-awg" style="margin-bottom:0;">{awg_conf}</div>
      </div>
    </section>

    <section class="card tab-panel" id="tab-awg-routing">
      <h2>Amnezia Routing</h2>
      <div class="sub-card">
        <strong>1. amnezia.json</strong>
        <div class="code-box" id="code-amz-domains">https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest/amnezia.json</div>
        <div class="actions-row" style="margin-bottom:0;">
          <a class="btn btn-primary btn-sm" href="https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest/amnezia.json" target="_blank" rel="noopener noreferrer">Download amnezia.json</a>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-amz-domains">Copy Link</button>
        </div>
      </div>

      <div class="sub-card">
        <strong>2. amnezia-ip-lite.json</strong>
        <div class="code-box" id="code-amz-ip-lite">https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest/amnezia-ip-lite.json</div>
        <div class="actions-row" style="margin-bottom:0;">
          <a class="btn btn-primary btn-sm" href="https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest/amnezia-ip-lite.json" target="_blank" rel="noopener noreferrer">Download amnezia-ip-lite.json</a>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-amz-ip-lite">Copy Link</button>
        </div>
      </div>

      <div class="sub-card" style="margin-bottom:0;">
        <strong>3. amnezia-ip.json</strong>
        <div class="code-box" id="code-amz-ip">https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest/amnezia-ip.json</div>
        <div class="actions-row" style="margin-bottom:0;">
          <a class="btn btn-primary btn-sm" href="https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest/amnezia-ip.json" target="_blank" rel="noopener noreferrer">Download amnezia-ip.json</a>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-amz-ip">Copy Link</button>
        </div>
      </div>
    </section>
""" if en_awg else ""

    nm_blocks = []
    if show_naive:
        nm_blocks.append(f"""      <div class="sub-card">
        <strong>NaiveProxy</strong>
        <div class="code-box" id="code-naive">{naive_uri}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-naive">Copy URI</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/naive" data-qr-title="NaiveProxy">QR</button>
        </div>
        <strong><code>config.json</code></strong>
        <div class="code-box" id="code-naive-json">{naive_json}</div>
        <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-naive-json">Copy JSON</button>
      </div>""")

    if show_mieru:
        mieru_links = []
        if mieru_tcp_uri:
            mieru_links.append(f"""        <div style="margin-top:8px;"><strong>Mieru TCP</strong> (<code>Omega-Mieru-TCP</code>)</div>
        <div class="code-box" id="code-mieru-tcp">{mieru_tcp_uri}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-mieru-tcp">Copy TCP Link</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/mieru-tcp" data-qr-title="Omega-Mieru-TCP">QR</button>
        </div>""")
        if mieru_udp_uri:
            mieru_links.append(f"""        <div style="margin-top:8px;"><strong>Mieru UDP</strong> (<code>Omega-Mieru-UDP</code>)</div>
        <div class="code-box" id="code-mieru-udp">{mieru_udp_uri}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-mieru-udp">Copy UDP Link</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/mieru-udp" data-qr-title="Omega-Mieru-UDP">QR</button>
        </div>""")
        if not mieru_links and mieru_uri:
            mieru_links.append(f"""        <div style="margin-top:8px;"><code>mierus://</code></div>
        <div class="code-box" id="code-mieru-uri">{mieru_uri}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-mieru-uri">Copy mierus:// Link</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/mieru" data-qr-title="Mieru">QR</button>
        </div>""")
        mieru_links_html = "\n".join(mieru_links)
        nm_blocks.append(f"""      <div class="sub-card" style="margin-bottom:0;">
        <strong>Mieru</strong>
{mieru_links_html}
        <strong><code>client_config.json</code></strong>
        <div class="code-box" id="code-mieru-json">{mieru_json}</div>
        <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-mieru-json">Copy JSON</button>
        <table class="kv-table">
          <tr><th>Transport</th><td>{mieru_tr}</td></tr>
          <tr><th>Ports</th><td>{mieru_ports}</td></tr>
          <tr><th>Egress</th><td>{mieru_egress}</td></tr>
        </table>
      </div>""")

    nm_blocks_html = "\n".join(nm_blocks)
    sec_nm = f"""
    <section class="card tab-panel" id="tab-naive-mieru">
      <h2>NaiveProxy / Mieru</h2>
{nm_blocks_html}
    </section>
""" if show_nm else ""

    tg_blocks = []
    if show_telemt:
        tg_blocks.append(f"""      <div class="sub-card">
        <strong>TeleMT Web</strong>
        <div style="margin-top:8px;"><code>tg://webproxy</code></div>
        <div class="code-box" id="code-tg">{telemt_tg}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-tg">Copy tg:// Link</button>
          <a class="btn btn-secondary btn-sm" href="{telemt_tg}">Open in Telegram</a>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/telemt" data-qr-title="TeleMT Web">QR</button>
        </div>
        <div><code>https://t.me/webproxy</code></div>
        <div class="code-box" id="code-tme">{telemt_tme}</div>
        <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-tme">Copy t.me Link</button>
        <table class="kv-table">
          <tr><th>Server / Path</th><td>{telemt_srv_path}</td></tr>
          <tr><th>Encoded Secret</th><td>{telemt_enc_sec}</td></tr>
        </table>
      </div>""")

    if show_mtproto:
        tg_blocks.append(f"""      <div class="sub-card" style="margin-bottom:0;">
        <strong>TeleMT MTProto</strong>
        <div style="margin-top:8px;"><code>tg://proxy</code></div>
        <div class="code-box" id="code-mtproto-tg">{mtproto_tg}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-mtproto-tg">Copy tg:// Link</button>
          <a class="btn btn-secondary btn-sm" href="{mtproto_tg}">Open in Telegram</a>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/telemt-mtproto" data-qr-title="TeleMT MTProto">QR</button>
        </div>
        <div><code>https://t.me/proxy</code></div>
        <div class="code-box" id="code-mtproto-tme">{mtproto_tme}</div>
        <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-mtproto-tme">Copy t.me Link</button>
        <table class="kv-table">
          <tr><th>Port</th><td>{mtproto_port}/TCP</td></tr>
          <tr><th>SNI</th><td>{mtproto_sni}</td></tr>
          <tr><th>Mode</th><td><code>ee</code></td></tr>
        </table>
      </div>""")

    tg_blocks_html = "\n".join(tg_blocks)
    sec_tg = f"""
    <section class="card tab-panel" id="tab-telegram">
      <h2>Telegram</h2>
{tg_blocks_html}
    </section>
""" if show_tg else ""

    grpc_card_html = f"""      <div class="sub-card">
        <strong>VLESS gRPC</strong>
        <div class="code-box" id="code-vless-grpc">{vless_grpc_uri}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-vless-grpc">Copy URI</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/vless-grpc" data-qr-title="VLESS gRPC">QR</button>
        </div>
        <table class="kv-table">
          <tr><th>Host / SNI</th><td>{html.escape(c["xhttp_domain"])}</td></tr>
          <tr><th>Port</th><td>443 / TCP</td></tr>
          <tr><th>Mode / FP</th><td>gun &middot; fp={xhttp_fp}</td></tr>
        </table>
      </div>
""" if vless_grpc_uri else ""

    page = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Workspace Configurations — {brand}</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/style.css">
  <script src="/theme.js"></script>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="topbar-left">
        <a class="brand" href="/"><img src="/favicon.svg" alt=""><span>{brand}</span></a>
        <nav class="nav-tabs">
          <a class="nav-tab active" href="/">Configurations</a>
          <a class="nav-tab" href="/policy.html">Terms of Use</a>
        </nav>
      </div>
      <div class="topbar-right">
        <button type="button" class="icon-btn" id="themeToggleBtn">Light</button>
        <form method="post" action="/auth/logout" style="margin:0;">
          <button type="submit" class="icon-btn">Sign Out</button>
        </form>
      </div>
    </div>
  </header>
  <main>
    <div class="dash-header">
      <div>
        <span class="pill"><span class="pill-dot"></span>{html.escape(PORTAL_DOMAIN)}</span>
        <h1>Client Configurations &amp; Subscriptions</h1>
      </div>
    </div>

    <div class="tabs-bar" role="tablist">
      <button type="button" class="tab-btn active" data-tab-target="tab-subs">Subscriptions (HAPP / Karing)</button>
      <button type="button" class="tab-btn" data-tab-target="tab-xray">XRAY</button>
{tab_btn_nm}{tab_btn_tg}{tab_btn_tt}{tab_btn_awg}    </div>

    <section class="card tab-panel active" id="tab-subs">
      <h2>Subscriptions (HAPP / Karing)</h2>

      <div class="sub-card">
        <strong>HAPP</strong>
        <div class="code-box" id="code-happ">{happ_url}</div>
        <div class="actions-row">
          <a class="btn btn-primary btn-sm" href="{happ_url}">Import in HAPP</a>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-happ">Copy HAPP Link</button>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-happ-json-url">Copy JSON URL</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/happ" data-qr-title="HAPP">QR</button>
          <a class="btn btn-secondary btn-sm" href="https://www.happ.su/main" target="_blank" rel="noopener noreferrer">Download App</a>
        </div>
        <div style="margin:6px 0 4px;font-size:0.82rem;">JSON URL</div>
        <div class="code-box" id="code-happ-json-url" style="margin-bottom:0;">{happ_sub_url}</div>
      </div>

      <div class="sub-card" style="margin-bottom:0;">
        <strong>Karing</strong>
        <div class="code-box" id="code-karing">{karing_url}</div>
        <div class="actions-row">
          <a class="btn btn-primary btn-sm" href="{karing_url}">Import in Karing</a>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-karing">Copy Karing Link</button>
          <button type="button" class="btn btn-secondary btn-sm" data-copy-target="code-karing-url">Copy Sub URL</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/karing" data-qr-title="Karing">QR</button>
          <a class="btn btn-secondary btn-sm" href="https://karing.app/download" target="_blank" rel="noopener noreferrer">Download App</a>
        </div>
        <div style="margin:6px 0 4px;font-size:0.82rem;">Subscription URL (Clash YAML)</div>
        <div class="code-box" id="code-karing-url" style="margin-bottom:0;">{karing_sub_url}</div>
      </div>
    </section>

    <section class="card tab-panel" id="tab-xray">
      <h2>XRAY</h2>
      <div class="sub-card">
        <strong>VLESS XHTTP</strong>
        <div class="code-box" id="code-vless">{vless_uri}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-vless">Copy URI</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/vless" data-qr-title="VLESS XHTTP">QR</button>
        </div>
        <table class="kv-table">
          <tr><th>Host / SNI</th><td>{html.escape(c["xhttp_domain"])}</td></tr>
          <tr><th>Port</th><td>443 / TCP</td></tr>
          <tr><th>Mode / FP</th><td>stream-up &middot; fp={xhttp_fp}</td></tr>
        </table>
      </div>
{grpc_card_html}      <div class="sub-card" style="margin-bottom:0;">
        <strong>Hysteria 2</strong>
        <div class="code-box" id="code-hy2">{hy2_uri}</div>
        <div class="actions-row">
          <button type="button" class="btn btn-primary btn-sm" data-copy-target="code-hy2">Copy URI</button>
          <button type="button" class="btn btn-secondary btn-sm" data-qr-url="/api/qr/hy2" data-qr-title="Hysteria 2">QR</button>
        </div>
        <table class="kv-table">
          <tr><th>Host / SNI</th><td>{html.escape(c["hy2_domain"])}</td></tr>
          <tr><th>Port</th><td>443 / UDP</td></tr>
        </table>
      </div>
    </section>
{sec_nm}{sec_tg}{sec_tt}{sec_awg}  </main>

  <div class="modal-backdrop" id="qrModal" role="dialog" aria-modal="true" aria-labelledby="qrModalTitle">
    <div class="modal-box">
      <div class="modal-head">
        <h3 id="qrModalTitle">QR Code</h3>
        <button type="button" class="icon-btn" id="qrModalClose">Close</button>
      </div>
      <div class="modal-qr" id="qrModalBody">Generating QR...</div>
    </div>
  </div>

  <footer>
    <div class="footer-inner">
      <span>&copy; {year} {brand}. All rights reserved.</span>
      <span><a href="/policy.html">Terms of Use</a></span>
    </div>
  </footer>
</body>
</html>
"""
    return page.encode("utf-8")


STATIC_MIME = {
    "/style.css": ("style.css", "text/css; charset=utf-8"),
    "/theme.js": ("theme.js", "application/javascript; charset=utf-8"),
    "/favicon.svg": ("favicon.svg", "image/svg+xml"),
    "/policy.html": ("policy.html", "text/html; charset=utf-8"),
    "/robots.txt": ("robots.txt", "text/plain; charset=utf-8"),
}


class PortalHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def address_string(self) -> str:
        return self.headers.get("X-Real-IP", "127.0.0.1")

    def log_message(self, fmt: str, *args) -> None:
        return

    def _client_ip(self) -> str:
        return (self.headers.get("X-Real-IP") or "127.0.0.1").strip()

    def _host(self) -> str:
        raw = (self.headers.get("Host") or "").strip().lower()
        return raw.split(":", 1)[0]

    def _send(self, code: int, body: bytes, ctype: str, extra_headers=None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
        self.send_header("Pragma", "no-cache")
        if extra_headers:
            for k, v in extra_headers:
                self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_redirect(self, location: str, extra_headers=None) -> None:
        hdrs = [("Location", location)]
        if extra_headers:
            hdrs.extend(extra_headers)
        self._send(303, b"", "text/plain; charset=utf-8", hdrs)

    def _serve_static(self, domain: str, path: str) -> bool:
        entry = STATIC_MIME.get(path)
        if not entry:
            return False
        fname, ctype = entry
        fpath = WWW_ROOT / domain / fname
        if not fpath.is_file():
            return False
        data = fpath.read_bytes()
        self._send(200, data, ctype)
        return True

    def _serve_unauth(self) -> None:
        fpath = WWW_ROOT / PORTAL_DOMAIN / "index.html"
        data = fpath.read_bytes() if fpath.is_file() else b"<h1>Unauthorized Access</h1>"
        self._send(200, data, "text/html; charset=utf-8")

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_GET(self) -> None:
        host = self._host()
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path

        if host == BASE_DOMAIN:
            if self._serve_static(BASE_DOMAIN, path):
                return
            if path in ("/", "/index.html"):
                if verify_session(self.headers.get("Cookie", "")):
                    self._send_redirect(f"https://{PORTAL_DOMAIN}/")
                    return
                lock_sec = check_lockout(self._client_ip())
                code = 429 if lock_sec > 0 else 200
                hdrs = [("Retry-After", str(lock_sec))] if lock_sec > 0 else None
                self._send(code, render_login_page(load_theme(), lock_sec=lock_sec), "text/html; charset=utf-8", hdrs)
                return
            self._send_redirect("/")
            return

        if host == PORTAL_DOMAIN:
            if self._serve_static(PORTAL_DOMAIN, path):
                return

            # 1. HAPP JSON Subscription (/sub/happ/<token>)
            if path.startswith("/sub/happ/"):
                cand = path[len("/sub/happ/"):].strip("/")
                if cand and hmac.compare_digest(cand, SUB_TOKEN):
                    payload = CFG["clients"]["happ_sub_json"].encode("utf-8")
                    brand = load_theme().get("brand", "Workspace")[:25]
                    title_b64 = base64.b64encode(brand.encode("utf-8")).decode("ascii")
                    self._send(
                        200,
                        payload,
                        "application/json; charset=utf-8",
                        [
                            ("Profile-Title", f"base64:{title_b64}"),
                            ("Profile-Update-Interval", "12"),
                            ("Content-Disposition", 'inline; filename="happ-subscription.json"'),
                        ],
                    )
                    return
                self._serve_unauth()
                return

            # 2. Karing Subscription — Clash/Mihomo YAML (/sub/<token>, ?format=base64 для legacy Base64)
            if path.startswith("/sub/"):
                cand = path[len("/sub/"):].strip("/")
                if cand and hmac.compare_digest(cand, SUB_TOKEN):
                    qs = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
                    fmt = (qs.get("format") or [""])[0].lower()
                    brand = load_theme().get("brand", "Workspace")[:25]
                    title_b64 = base64.b64encode(brand.encode("utf-8")).decode("ascii")
                    yaml_body = CFG["clients"].get("karing_sub_yaml") or ""
                    if fmt in ("base64", "b64") or not yaml_body:
                        payload = CFG["clients"]["karing_sub_b64"].encode("ascii")
                        ctype = "text/plain; charset=utf-8"
                        fname = CFG["clients"]["sub_filename"]
                    else:
                        payload = yaml_body.encode("utf-8")
                        ctype = "text/yaml; charset=utf-8"
                        fname = CFG["clients"].get("karing_yaml_filename", "omega-karing.yaml")
                    self._send(
                        200,
                        payload,
                        ctype,
                        [
                            ("Profile-Title", f"base64:{title_b64}"),
                            ("Profile-Update-Interval", "12"),
                            ("Content-Disposition", f'inline; filename="{fname}"'),
                        ],
                    )
                    return
                self._serve_unauth()
                return

            if not verify_session(self.headers.get("Cookie", "")):
                self._serve_unauth()
                return

            # 3. On-demand QR SVG generation (/api/qr/<kind>)
            if path.startswith("/api/qr/"):
                kind = path[len("/api/qr/"):].strip("/")
                svg = get_qr_svg(kind)
                if svg is not None:
                    self._send(200, svg, "image/svg+xml")
                    return
                self._send(404, b"Not found", "text/plain; charset=utf-8")
                return

            # 4. File downloads (.conf & Amnezia routing JSON)
            if path == "/download/amneziawg.conf":
                if not CFG.get("enabled_protocols", {}).get("amneziawg", True) or not CFG["clients"].get("awg_conf"):
                    self._send(404, b"Not found", "text/plain; charset=utf-8")
                    return
                body = CFG["clients"]["awg_conf"].encode("utf-8")
                fname = CFG["clients"]["awg_filename"]
                self._send(
                    200,
                    body,
                    "application/octet-stream",
                    [("Content-Disposition", f'attachment; filename="{fname}"')],
                )
                return

            if path == "/download/trusttunnel_client.toml":
                if not CFG.get("enabled_protocols", {}).get("trusttunnel", False) or not CFG["clients"].get("trusttunnel_toml"):
                    self._send(404, b"Not found", "text/plain; charset=utf-8")
                    return
                body = CFG["clients"]["trusttunnel_toml"].encode("utf-8")
                self._send(
                    200,
                    body,
                    "application/octet-stream",
                    [("Content-Disposition", 'attachment; filename="trusttunnel_client.toml"')],
                )
                return

            self._send(200, render_dashboard_page(load_theme()), "text/html; charset=utf-8")
            return

        self._serve_unauth()

    def do_POST(self) -> None:
        host = self._host()
        path = urllib.parse.urlsplit(self.path).path

        if path == "/auth/logout":
            self._send_redirect(f"https://{BASE_DOMAIN}/", [("Set-Cookie", clear_session_cookie())])
            return

        if host != BASE_DOMAIN or path != "/auth/login":
            self._serve_unauth()
            return

        ip = self._client_ip()
        lock_sec = check_lockout(ip)
        if lock_sec > 0:
            self._send(
                429,
                render_login_page(load_theme(), lock_sec=lock_sec),
                "text/html; charset=utf-8",
                [("Retry-After", str(lock_sec))],
            )
            return

        try:
            clen = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            clen = 0
        if clen <= 0 or clen > 4096:
            self._send(
                200,
                render_login_page(load_theme(), error_msg="Invalid credentials. Access attempt has been logged."),
                "text/html; charset=utf-8",
            )
            return

        raw_body = self.rfile.read(clen).decode("utf-8", errors="replace")
        form = urllib.parse.parse_qs(raw_body, keep_blank_values=True)
        username = (form.get("username") or [""])[0].strip()
        password = (form.get("password") or [""])[0]

        if verify_password(username, password):
            clear_failures(ip)
            log_auth_event("AUTH_OK", ip, username)
            self._send_redirect(f"https://{PORTAL_DOMAIN}/", [("Set-Cookie", issue_session_cookie(username))])
            return

        _cnt, new_lock = record_failure(ip, username)
        if new_lock > 0:
            self._send(
                429,
                render_login_page(load_theme(), lock_sec=new_lock),
                "text/html; charset=utf-8",
                [("Retry-After", str(new_lock))],
            )
        else:
            self._send(
                200,
                render_login_page(load_theme(), error_msg="Invalid credentials. Access attempt has been logged."),
                "text/html; charset=utf-8",
            )


class ThreadingUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> None:
    if os.path.exists(SOCK_PATH):
        os.unlink(SOCK_PATH)
    srv = ThreadingUnixHTTPServer(SOCK_PATH, PortalHandler)
    os.chmod(SOCK_PATH, 0o660)

    def _shutdown(_sig, _frame):
        threading.Thread(target=srv.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)
    try:
        srv.serve_forever()
    finally:
        srv.server_close()
        if os.path.exists(SOCK_PATH):
            try:
                os.unlink(SOCK_PATH)
            except OSError:
                pass


if __name__ == "__main__":
    main()
PYEOF
    chmod 0755 "$dst_file"
    chown root:root "$dst_file"
}

# Генерация /etc/omega-portal/portal.json (HAPP JSON + выбранный fp + маршрутизация, Karing, AWG vpn://, Amnezia Routing)
_portal_render_config() {
    local stage_dir="$1"
    local pub_ip="$2"
    local out_json="${stage_dir}/portal.json"

    python3 - "$OMEGA_CONFIG_FILE" "$OMEGA_SECRETS_FILE" "${OMEGA_XRAY_CONF:-/etc/xray/config.json}" "$pub_ip" "$out_json" <<'PYEOF'
import base64
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import urllib.parse
import zlib

cfg_path, sec_path, xray_path, pub_ip, out_path = sys.argv[1:6]

with open(cfg_path, "r", encoding="utf-8") as f:
    ocfg = json.load(f)
with open(sec_path, "r", encoding="utf-8") as f:
    sec = json.load(f)
xcfg = {}
if os.path.isfile(xray_path):
    with open(xray_path, "r", encoding="utf-8") as f:
        xcfg = json.load(f)

if "protocols" in ocfg and isinstance(ocfg["protocols"], dict):
    en_naive = bool(ocfg["protocols"].get("naive", False))
    en_awg = bool(ocfg["protocols"].get("amneziawg", False))
    en_telemt = bool(ocfg["protocols"].get("telemt", False))
    en_mieru = bool(ocfg["protocols"].get("mieru", False))
    en_mtproto = bool(ocfg["protocols"].get("telemt_mtproto", False))
    en_tt = bool(ocfg["protocols"].get("trusttunnel", False))
else:
    en_naive = True
    en_awg = True
    en_telemt = True
    en_mieru = False
    en_mtproto = False
    en_tt = False

domains = ocfg["domains"]
roles = domains["roles"]
base_d = domains["base"]
xhttp_d = roles["xhttp"]
naive_d = roles.get("naive", "") if en_naive else ""
telemt_d = roles.get("telemt", "") if en_telemt else ""
tt_d = roles.get("trusttunnel", "") if en_tt else ""
hy2_d = roles["hysteria"]
portal_d = roles["portal"]

xhttp_sec = sec.get("xhttp") or sec.get("xray") or {}
grpc_sec = sec.get("grpc") or {}
xhttp_uuid = xhttp_sec.get("uuid") or ""
xhttp_path = (xhttp_sec.get("path") or "").lstrip("/")
grpc_svc = (grpc_sec.get("service_name") or "").lstrip("/")
xhttp_fp = (
    (sec.get("xray_client") or {}).get("fingerprint")
    or xhttp_sec.get("fingerprint")
    or "firefox"
)
vless_enc = (
    xhttp_sec.get("vless_enc")
    or xhttp_sec.get("encryption")
    or (sec.get("xray") or {}).get("vless_enc")
    or "none"
)

hy2_sec = sec.get("hysteria2") or sec.get("hysteria") or sec.get("hy2") or {}
hy2_auth = hy2_sec.get("auth") or hy2_sec.get("password") or ""
hy2_salamander = hy2_sec.get("salamander") or hy2_sec.get("obfs_password") or ""

for inb in xcfg.get("inbounds", []):
    tag = str(inb.get("tag", "")).lower()
    proto = str(inb.get("protocol", "")).lower()
    ss = inb.get("streamSettings") or {}
    net = str(ss.get("network", "")).lower()
    if proto == "vless":
        clients = (inb.get("settings") or {}).get("clients") or []
        if not xhttp_uuid and clients:
            xhttp_uuid = clients[0].get("id", "")
        if net == "xhttp" or "xhttp" in tag:
            xp = (ss.get("xhttpSettings") or {}).get("path", "")
            if not xhttp_path and xp:
                xhttp_path = xp.lstrip("/")
        elif net == "grpc" or "grpc" in tag:
            gs = (ss.get("grpcSettings") or {}).get("serviceName", "")
            if not grpc_svc and gs:
                grpc_svc = gs.lstrip("/")
    if proto == "hysteria" or "hysteria" in tag:
        clients = (inb.get("settings") or {}).get("clients") or []
        if not hy2_auth and clients:
            hy2_auth = clients[0].get("auth", "")
        fm = (ss.get("finalmask") or {}).get("udp") or []
        for item in fm:
            if item.get("type") == "salamander" and not hy2_salamander:
                hy2_salamander = (item.get("settings") or {}).get("password", "")

naive_sec = sec.get("naive") or {}
naive_u = naive_sec.get("user", "")
naive_p = naive_sec.get("pass", "")

awg_sec = sec.get("amneziawg") or {}
telemt_sec = sec.get("telemt") or {}
mtproto_sec = sec.get("telemt_mtproto") or {}
mieru_sec = sec.get("mieru") or {}
portal_sec = sec.get("portal") or {}

required_items = [
    ("portal.user", portal_sec.get("user")),
    ("portal.password", portal_sec.get("password")),
    ("portal.cookie_secret", portal_sec.get("cookie_secret")),
    ("portal.sub_token", portal_sec.get("sub_token")),
    ("xhttp.uuid", xhttp_uuid),
    ("xhttp.path", xhttp_path),
    ("hysteria2.auth", hy2_auth),
]
if en_naive:
    required_items.extend([("naive.domain", naive_d), ("naive.user", naive_u), ("naive.pass", naive_p)])
if en_awg:
    required_items.append(("amneziawg.port", awg_sec.get("port")))
if en_telemt:
    required_items.extend([("telemt.domain", telemt_d), ("telemt.secret", telemt_sec.get("secret"))])
if en_mtproto:
    required_items.extend([
        ("telemt_mtproto.sni_domain", roles.get("telemt", "")),
        ("telemt_mtproto.secret", mtproto_sec.get("secret")),
        ("telemt_mtproto.port", mtproto_sec.get("port")),
    ])
if en_mieru:
    m_port_chk = (
        mieru_sec.get("tcp_port_range")
        or mieru_sec.get("udp_port_range")
        or mieru_sec.get("tcp_port")
        or mieru_sec.get("udp_port")
    )
    required_items.extend([
        ("mieru.user", mieru_sec.get("user")),
        ("mieru.password", mieru_sec.get("password")),
        ("mieru.port", m_port_chk),
    ])
for name, val in required_items:
    if not val:
        raise SystemExit(f"Missing required secret: {name}")

# 1. Клиентские URI (XHTTP: mode=stream-up, выбранный fingerprint)
q_path = urllib.parse.quote(f"/{xhttp_path}", safe="")
q_enc = urllib.parse.quote(vless_enc, safe="")
q_fp = urllib.parse.quote(xhttp_fp, safe="")
vless_uri = (
    f"vless://{xhttp_uuid}@{xhttp_d}:443"
    f"?encryption={q_enc}&security=tls&sni={xhttp_d}&fp={q_fp}&type=xhttp&path={q_path}&mode=stream-up"
    f"#Omega-VLESS-XHTTP"
)
if grpc_svc:
    q_gsvc = urllib.parse.quote(grpc_svc, safe="")
    vless_grpc_uri = (
        f"vless://{xhttp_uuid}@{xhttp_d}:443"
        f"?encryption={q_enc}&security=tls&sni={xhttp_d}&fp={q_fp}&alpn=h2&type=grpc&serviceName={q_gsvc}&mode=gun"
        f"#Omega-VLESS-gRPC"
    )
else:
    vless_grpc_uri = ""

q_sal = urllib.parse.quote(hy2_salamander, safe="")
q_hy_auth = urllib.parse.quote(hy2_auth, safe="")
hy2_uri = (
    f"hysteria2://{q_hy_auth}@{hy2_d}:443/"
    f"?obfs=salamander&obfs-password={q_sal}&sni={hy2_d}"
    f"#Omega-Hysteria2"
)

if en_naive:
    q_nu = urllib.parse.quote(naive_u, safe="")
    q_np = urllib.parse.quote(naive_p, safe="")
    naive_uri = f"naive+https://{q_nu}:{q_np}@{naive_d}:443#Omega-NaiveProxy"
    naive_json = json.dumps(
        {
            "listen": "socks://127.0.0.1:1080",
            "proxy": f"https://{naive_u}:{naive_p}@{naive_d}:443",
        },
        indent=2,
    )
else:
    naive_uri = ""
    naive_json = ""

# 2. HAPP JSON-подписка с маршрутизацией (RU & LAN direct, torrent/ads block, остальное proxy)
common_routing = {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
        {
            "type": "field",
            "protocol": ["bittorrent"],
            "outboundTag": "block",
        },
        {
            "type": "field",
            "domain": ["geosite:category-ads-all"],
            "outboundTag": "block",
        },
        {
            "type": "field",
            "domain": ["geosite:private"],
            "outboundTag": "direct",
        },
        {
            "type": "field",
            "ip": ["geoip:private"],
            "outboundTag": "direct",
        },
        {
            "type": "field",
            "domain": [
                "geosite:category-ru",
                "regexp:\\.ru$",
                "regexp:\\.su$",
                "regexp:\\.xn--p1ai$",
            ],
            "outboundTag": "direct",
        },
        {
            "type": "field",
            "ip": ["geoip:ru"],
            "outboundTag": "direct",
        },
        {
            "type": "field",
            "network": "tcp,udp",
            "outboundTag": "proxy",
        },
    ],
}

common_inbounds = [
    {
        "tag": "socks-in",
        "port": 10808,
        "listen": "127.0.0.1",
        "protocol": "socks",
        "settings": {"auth": "noauth", "udp": True},
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True,
        },
    },
    {
        "tag": "http-in",
        "port": 10809,
        "listen": "127.0.0.1",
        "protocol": "http",
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True,
        },
    },
]

common_dns = {
    "hosts": {},
    "servers": [
        {
            "address": "https://1.1.1.1/dns-query",
            "domains": [],
        },
        {
            "address": "77.88.8.8",
            "domains": [
                "geosite:category-ru",
                "regexp:\\.ru$",
                "regexp:\\.su$",
                "regexp:\\.xn--p1ai$",
            ],
            "expectIPs": ["geoip:ru"],
        },
    ],
    "queryStrategy": "UseIPv4",
}

def make_happ_profile(remarks: str, proxy_outbound: dict) -> dict:
    return {
        "remarks": remarks,
        "log": {"loglevel": "warning"},
        "dns": common_dns,
        "inbounds": common_inbounds,
        "outbounds": [
            proxy_outbound,
            {
                "tag": "direct",
                "protocol": "freedom",
                "settings": {"domainStrategy": "UseIPv4"},
            },
            {
                "tag": "block",
                "protocol": "blackhole",
                "settings": {"response": {"type": "http"}},
            },
        ],
        "routing": common_routing,
    }

vless_xhttp_outbound = {
    "tag": "proxy",
    "protocol": "vless",
    "settings": {
        "vnext": [
            {
                "address": xhttp_d,
                "port": 443,
                "users": [
                    {
                        "id": xhttp_uuid,
                        "encryption": vless_enc,
                    }
                ],
            }
        ]
    },
    "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "tlsSettings": {
            "serverName": xhttp_d,
            "fingerprint": xhttp_fp,
            "alpn": ["h2"],
        },
        "xhttpSettings": {
            "host": xhttp_d,
            "path": f"/{xhttp_path}",
            "mode": "stream-up",
        },
    },
}

hy2_outbound = {
    "tag": "proxy",
    "protocol": "hysteria",
    "settings": {
        "version": 2,
        "address": hy2_d,
        "port": 443,
    },
    "streamSettings": {
        "network": "hysteria",
        "hysteriaSettings": {
            "version": 2,
            "auth": hy2_auth,
            "congestion": "bbr",
        },
        "security": "tls",
        "tlsSettings": {
            "serverName": hy2_d,
            "alpn": ["h3"],
        },
        "finalmask": {
            "udp": [
                {
                    "type": "salamander",
                    "settings": {"password": hy2_salamander},
                }
            ]
        },
    },
}

happ_profiles = [
    make_happ_profile("Omega VLESS XHTTP", vless_xhttp_outbound),
]
if grpc_svc:
    vless_grpc_outbound = {
        "tag": "proxy",
        "protocol": "vless",
        "settings": {
            "vnext": [
                {
                    "address": xhttp_d,
                    "port": 443,
                    "users": [
                        {
                            "id": xhttp_uuid,
                            "encryption": vless_enc,
                        }
                    ],
                }
            ]
        },
        "streamSettings": {
            "network": "grpc",
            "security": "tls",
            "tlsSettings": {
                "serverName": xhttp_d,
                "fingerprint": xhttp_fp,
                "alpn": ["h2"],
            },
            "grpcSettings": {
                "serviceName": grpc_svc,
                "multiMode": False,
            },
        },
    }
    happ_profiles.append(make_happ_profile("Omega VLESS gRPC", vless_grpc_outbound))
happ_profiles.append(make_happ_profile("Omega Hysteria 2", hy2_outbound))
happ_sub_json = json.dumps(happ_profiles, ensure_ascii=False, indent=2)

# 3. Ссылки подписок HAPP (JSON) и Karing (Base64 URI)
sub_token = portal_sec["sub_token"]
happ_sub_url = f"https://{portal_d}/sub/happ/{sub_token}"
happ_url = f"happ://add/{happ_sub_url}"

if en_mieru:
    m_user = str(mieru_sec.get("user") or "")
    m_pass = str(mieru_sec.get("password") or "")
    m_tr = str(mieru_sec.get("transport") or "TCP+UDP")
    m_tcp_raw = mieru_sec.get("tcp_port_range")
    if m_tcp_raw in (None, "", "null"):
        m_tcp_raw = mieru_sec.get("tcp_port")
    m_udp_raw = mieru_sec.get("udp_port_range")
    if m_udp_raw in (None, "", "null"):
        m_udp_raw = mieru_sec.get("udp_port")
    m_tcp = "" if m_tcp_raw in (None, "", "null") else str(m_tcp_raw).strip()
    m_udp = "" if m_udp_raw in (None, "", "null") else str(m_udp_raw).strip()
    m_mtu = int(mieru_sec.get("mtu") or 1400)
    m_egress = str(mieru_sec.get("egress_mode") or "direct")

    q_mu = urllib.parse.quote(m_user, safe="")
    q_mp = urllib.parse.quote(m_pass, safe="")
    m_bindings = []
    m_ports_list = []
    mieru_tcp_uri = ""
    mieru_udp_uri = ""
    mieru_karing_uris = []

    if m_tcp and m_tr in ("TCP+UDP", "TCP"):
        if "-" in m_tcp:
            m_bindings.append({"portRange": m_tcp, "protocol": "TCP"})
        else:
            m_bindings.append({"port": int(m_tcp), "protocol": "TCP"})
        m_ports_list.append(f"{m_tcp}/TCP")
        qs_tcp = urllib.parse.urlencode([
            ("mtu", str(m_mtu)),
            ("multiplexing", "MULTIPLEXING_LOW"),
            ("port", m_tcp),
            ("profile", "Omega-Mieru-TCP"),
            ("protocol", "TCP"),
        ])
        mieru_tcp_uri = f"mierus://{q_mu}:{q_mp}@{pub_ip}?{qs_tcp}#Omega-Mieru-TCP"
        mieru_karing_uris.append(mieru_tcp_uri)

    if m_udp and m_tr in ("TCP+UDP", "UDP"):
        if "-" in m_udp:
            m_bindings.append({"portRange": m_udp, "protocol": "UDP"})
        else:
            m_bindings.append({"port": int(m_udp), "protocol": "UDP"})
        m_ports_list.append(f"{m_udp}/UDP")
        qs_udp = urllib.parse.urlencode([
            ("mtu", str(m_mtu)),
            ("multiplexing", "MULTIPLEXING_LOW"),
            ("port", m_udp),
            ("profile", "Omega-Mieru-UDP"),
            ("protocol", "UDP"),
        ])
        mieru_udp_uri = f"mierus://{q_mu}:{q_mp}@{pub_ip}?{qs_udp}#Omega-Mieru-UDP"
        mieru_karing_uris.append(mieru_udp_uri)

    mieru_uri = mieru_tcp_uri or mieru_udp_uri
    mieru_ports_str = ", ".join(m_ports_list)
    mieru_json = json.dumps(
        {
            "profiles": [
                {
                    "profileName": "Omega-Mieru",
                    "user": {"name": m_user, "password": m_pass},
                    "servers": [{"ipAddress": pub_ip, "portBindings": m_bindings}],
                    "mtu": m_mtu,
                    "multiplexing": {"level": "MULTIPLEXING_LOW"},
                    "handshakeMode": "HANDSHAKE_STANDARD",
                }
            ],
            "activeProfile": "Omega-Mieru",
            "rpcPort": 8964,
            "socks5Port": 1080,
            "loggingLevel": "INFO",
        },
        indent=2,
    )
else:
    m_tr = ""
    m_egress = ""
    mieru_uri = ""
    mieru_tcp_uri = ""
    mieru_udp_uri = ""
    mieru_karing_uris = []
    mieru_json = ""
    mieru_ports_str = ""

tt_sec = sec.get("trusttunnel") or {}
tt_deeplink = ""
tt_toml = ""
tt_host = ""
tt_addr = ""
tt_user = ""
tt_pass = ""
tt_crak = ""

if en_tt:
    tt_user = str(tt_sec.get("user") or "")
    tt_pass = str(tt_sec.get("password") or "")
    tt_port = str(tt_sec.get("port") or "")
    tt_host = str(tt_sec.get("hostname") or tt_d or hy2_d or "")
    tt_crak = str(tt_sec.get("client_random_auth_key") or "")
    tt_tls_prof = str(tt_sec.get("tls_profile") or "")
    tt_addr = f"{pub_ip}:{tt_port}" if (pub_ip and tt_port) else ""

    tt_bin = "/opt/trusttunnel/bin/trusttunnel_endpoint"
    tt_vpn_cfg = "/etc/trusttunnel/vpn.toml"
    tt_hosts_cfg = "/etc/trusttunnel/hosts.toml"
    if tt_user and tt_addr and os.path.isfile(tt_bin) and os.path.isfile(tt_vpn_cfg) and os.path.isfile(tt_hosts_cfg):
        base_cmd = [
            tt_bin,
            tt_vpn_cfg,
            tt_hosts_cfg,
            "-c", tt_user,
            "-a", tt_addr,
            "--name", "Omega-TrustTunnel",
            "--dns-upstream", "tls://1.1.1.1",
            "--dns-upstream", "tls://8.8.8.8",
        ]
        if tt_crak:
            base_cmd.extend(["--client-random-auth-key", tt_crak])
        if tt_tls_prof:
            base_cmd.extend(["--tls-profile", tt_tls_prof])

        try:
            r_dl = subprocess.run(base_cmd + ["--format", "deeplink"], capture_output=True, text=True, timeout=10, check=False)
            if r_dl.returncode == 0 and r_dl.stdout:
                m_tt = re.search(r"tt://\?[A-Za-z0-9_=-]+", r_dl.stdout)
                if m_tt:
                    tt_deeplink = m_tt.group(0)
        except Exception:
            tt_deeplink = ""

        try:
            r_tm = subprocess.run(base_cmd + ["--format", "toml"], capture_output=True, text=True, timeout=10, check=False)
            if r_tm.returncode == 0 and r_tm.stdout:
                tt_toml = r_tm.stdout.strip() + "\n"
        except Exception:
            tt_toml = ""

karing_uris = (
    [vless_uri]
    + ([vless_grpc_uri] if vless_grpc_uri else [])
    + [hy2_uri]
    + ([naive_uri] if en_naive and naive_uri else [])
    + (mieru_karing_uris if en_mieru else [])
    + ([tt_deeplink] if en_tt and tt_deeplink else [])
)
karing_raw = "\n".join(karing_uris) + "\n"
karing_sub_b64 = base64.b64encode(karing_raw.encode("utf-8")).decode("ascii")
karing_sub_url = f"https://{portal_d}/sub/{sub_token}"
karing_url = f"karing://install-config?url={urllib.parse.quote(karing_sub_url, safe='')}"


def _yaml_q(val: str) -> str:
    return json.dumps(str(val), ensure_ascii=False)


karing_yaml_lines = ["proxies:"]


def _karing_yaml_add_vless(uri: str, default_name: str) -> None:
    if not uri:
        return
    u = urllib.parse.urlsplit(uri)
    qs = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
    name = urllib.parse.unquote(u.fragment) or default_name
    net = qs.get("type", "tcp")
    sni = qs.get("sni") or u.hostname or ""
    fp = qs.get("fp") or "firefox"
    enc = qs.get("encryption") or "none"
    karing_yaml_lines.extend([
        f"  - name: {_yaml_q(name)}",
        "    type: vless",
        f"    server: {_yaml_q(u.hostname or '')}",
        f"    port: {u.port or 443}",
        f"    uuid: {_yaml_q(u.username or '')}",
        "    tls: true",
        "    udp: true",
        f"    servername: {_yaml_q(sni)}",
        f"    client-fingerprint: {_yaml_q(fp)}",
    ])
    if enc and enc != "none":
        karing_yaml_lines.append(f"    encryption: {_yaml_q(enc)}")
    if net == "xhttp":
        path_v = urllib.parse.unquote(qs.get("path") or "/")
        mode_v = qs.get("mode") or "stream-up"
        karing_yaml_lines.extend([
            "    network: xhttp",
            "    xhttp-opts:",
            f"      path: {_yaml_q(path_v)}",
            f"      mode: {_yaml_q(mode_v)}",
        ])
    elif net == "grpc":
        svc_v = urllib.parse.unquote(qs.get("serviceName") or "")
        karing_yaml_lines.extend([
            "    network: grpc",
            "    grpc-opts:",
            f"      grpc-service-name: {_yaml_q(svc_v)}",
        ])


_karing_yaml_add_vless(vless_uri, "Omega-VLESS-XHTTP")
_karing_yaml_add_vless(vless_grpc_uri, "Omega-VLESS-gRPC")

if hy2_uri:
    u_hy = urllib.parse.urlsplit(hy2_uri)
    qs_hy = dict(urllib.parse.parse_qsl(u_hy.query, keep_blank_values=True))
    hy_name = urllib.parse.unquote(u_hy.fragment) or "Omega-Hysteria2"
    karing_yaml_lines.extend([
        f"  - name: {_yaml_q(hy_name)}",
        "    type: hysteria2",
        f"    server: {_yaml_q(u_hy.hostname or hy2_d)}",
        f"    port: {u_hy.port or 443}",
        f"    password: {_yaml_q(urllib.parse.unquote(u_hy.username or ''))}",
        f"    sni: {_yaml_q(qs_hy.get('sni') or u_hy.hostname or hy2_d)}",
    ])
    if qs_hy.get("obfs"):
        karing_yaml_lines.append(f"    obfs: {_yaml_q(qs_hy['obfs'])}")
    if qs_hy.get("obfs-password"):
        karing_yaml_lines.append(f"    obfs-password: {_yaml_q(urllib.parse.unquote(qs_hy['obfs-password']))}")

if en_naive and naive_uri:
    u_nv = urllib.parse.urlsplit(naive_uri)
    nv_name = urllib.parse.unquote(u_nv.fragment) or "Omega-NaiveProxy"
    nv_host = u_nv.hostname or naive_d
    karing_yaml_lines.extend([
        f"  - name: {_yaml_q(nv_name)}",
        "    type: naive",
        f"    server: {_yaml_q(nv_host)}",
        f"    port: {u_nv.port or 443}",
        f"    username: {_yaml_q(urllib.parse.unquote(u_nv.username or ''))}",
        f"    password: {_yaml_q(urllib.parse.unquote(u_nv.password or ''))}",
        f"    sni: {_yaml_q(nv_host)}",
    ])

if en_mieru:
    for m_label, m_proto, m_port_val in (
        ("Omega-Mieru-TCP", "TCP", m_tcp if m_tr in ("TCP+UDP", "TCP") else ""),
        ("Omega-Mieru-UDP", "UDP", m_udp if m_tr in ("TCP+UDP", "UDP") else ""),
    ):
        if not m_port_val:
            continue
        karing_yaml_lines.extend([
            f"  - name: {_yaml_q(m_label)}",
            "    type: mieru",
            f"    server: {_yaml_q(pub_ip)}",
            f"    port-range: {_yaml_q(m_port_val)}" if "-" in m_port_val else f"    port: {int(m_port_val)}",
            f"    transport: {m_proto}",
            f"    username: {_yaml_q(m_user)}",
            f"    password: {_yaml_q(m_pass)}",
            "    multiplexing: MULTIPLEXING_LOW",
            "    handshake-mode: HANDSHAKE_STANDARD",
            "    udp: true",
        ])

if en_tt and tt_user and tt_pass and tt_port and pub_ip:
    karing_yaml_lines.extend([
        '  - name: "Omega-TrustTunnel"',
        "    type: trusttunnel",
        f"    server: {_yaml_q(pub_ip)}",
        f"    port: {int(tt_port)}",
        f"    username: {_yaml_q(tt_user)}",
        f"    password: {_yaml_q(tt_pass)}",
        f"    sni: {_yaml_q(tt_host)}",
        "    quic: true",
        "    udp: true",
    ])

karing_sub_yaml = "\n".join(karing_yaml_lines) + "\n"
karing_yaml_filename = f"{telemt_sec.get('config_name', 'subscription')}.yaml"

# 4. AmneziaWG 3.1 (.conf + vpn:// Base64URL Qt qCompress) — I1 без тегов c и t
if en_awg:
    raw_i1 = str(awg_sec.get("i1") or "")
    if not raw_i1 or "<t>" in raw_i1 or "<c>" in raw_i1:
        safe_i1 = "<b 0xc700000001><r 32>"
    else:
        safe_i1 = raw_i1

    awg_port = int(awg_sec["port"])
    awg_endpoint = f"{pub_ip}:{awg_port}"
    awg_lines = [
        "[Interface]",
        "Address = 10.88.0.2/32",
        f"PrivateKey = {awg_sec['client_private_key']}",
        "DNS = 1.1.1.1, 8.8.8.8",
        "MTU = 1280",
        f"Jc = {awg_sec['jc']}",
        f"Jmin = {awg_sec['jmin']}",
        f"Jmax = {awg_sec['jmax']}",
        f"S1 = {awg_sec['s1']}",
        f"S2 = {awg_sec['s2']}",
        f"S3 = {awg_sec['s3']}",
        f"S4 = {awg_sec['s4']}",
        f"H1 = {awg_sec['h1']}",
        f"H2 = {awg_sec['h2']}",
        f"H3 = {awg_sec['h3']}",
        f"H4 = {awg_sec['h4']}",
        f"HeaderProtectionKey = {awg_sec['header_protection_key']}",
        "RandomTrailers = on",
    ]
    if awg_sec.get("content_padding_addition"):
        awg_lines.append(f"ContentPaddingAddition = {awg_sec['content_padding_addition']}")
    awg_lines.append(f"I1 = {safe_i1}")
    awg_lines.extend([
        "",
        "[Peer]",
        f"PublicKey = {awg_sec['server_public_key']}",
        f"PresharedKey = {awg_sec['preshared_key']}",
        f"Endpoint = {awg_endpoint}",
        "AllowedIPs = 0.0.0.0/0",
        "PersistentKeepalive = 25",
        "",
    ])
    awg_conf = "\n".join(awg_lines)
    awg_filename = f"{awg_sec.get('config_name', 'amneziawg')}.conf"

    awg_inner = {
        "H1": str(awg_sec["h1"]),
        "H2": str(awg_sec["h2"]),
        "H3": str(awg_sec["h3"]),
        "H4": str(awg_sec["h4"]),
        "I1": safe_i1,
        "Jc": str(awg_sec["jc"]),
        "Jmin": str(awg_sec["jmin"]),
        "Jmax": str(awg_sec["jmax"]),
        "S1": str(awg_sec["s1"]),
        "S2": str(awg_sec["s2"]),
        "S3": str(awg_sec["s3"]),
        "S4": str(awg_sec["s4"]),
        "HeaderProtectionKey": awg_sec["header_protection_key"],
        "RandomTrailers": "on",
        "ContentPaddingAddition": str(awg_sec.get("content_padding_addition", "16-64")),
        "allowed_ips": ["0.0.0.0/0"],
        "client_ip": "10.88.0.2",
        "client_priv_key": awg_sec["client_private_key"],
        "client_pub_key": awg_sec["client_public_key"],
        "config": awg_conf,
        "hostName": pub_ip,
        "mtu": "1280",
        "persistent_keep_alive": "25",
        "port": awg_port,
        "psk_key": awg_sec["preshared_key"],
        "server_pub_key": awg_sec["server_public_key"],
    }

    awg_outer = {
        "containers": [
            {
                "awg": {
                    "H1": str(awg_sec["h1"]),
                    "H2": str(awg_sec["h2"]),
                    "H3": str(awg_sec["h3"]),
                    "H4": str(awg_sec["h4"]),
                    "I1": safe_i1,
                    "Jc": str(awg_sec["jc"]),
                    "Jmin": str(awg_sec["jmin"]),
                    "Jmax": str(awg_sec["jmax"]),
                    "S1": str(awg_sec["s1"]),
                    "S2": str(awg_sec["s2"]),
                    "S3": str(awg_sec["s3"]),
                    "S4": str(awg_sec["s4"]),
                    "isThirdPartyConfig": True,
                    "last_config": json.dumps(awg_inner, separators=(",", ":")),
                    "port": str(awg_port),
                    "transport_proto": "udp",
                },
                "container": "amnezia-awg",
            }
        ],
        "defaultContainer": "amnezia-awg",
        "description": "Omega AmneziaWG 3.1",
        "dns1": "1.1.1.1",
        "dns2": "8.8.8.8",
        "hostName": pub_ip,
    }

    awg_raw_bytes = json.dumps(awg_outer, separators=(",", ":")).encode("utf-8")
    awg_qcomp = struct.pack(">I", len(awg_raw_bytes)) + zlib.compress(awg_raw_bytes, 9)
    awg_vpn_uri = "vpn://" + base64.urlsafe_b64encode(awg_qcomp).rstrip(b"=").decode("ascii")
else:
    awg_conf = ""
    awg_filename = "amneziawg.conf"
    awg_vpn_uri = ""

# 5. Правила маршрутизации AmneziaVPN подключаются напрямую из lib4u/amnezia-tunneling-ru

# 6. TeleMT Telegram WEB Proxy
if en_telemt:
    t_secret_hex = telemt_sec["secret"]
    t_bp = telemt_sec["base_path"]
    t_enc_secret = base64.urlsafe_b64encode(b"\x70" + bytes.fromhex(t_secret_hex)).rstrip(b"=").decode("ascii")
    t_srv_path = f"{telemt_d}/{t_bp}"
    t_srv_q = urllib.parse.quote(t_srv_path, safe="")
    telemt_tg_url = f"tg://webproxy?server={t_srv_q}&secret={t_enc_secret}"
    telemt_tme_url = f"https://t.me/webproxy?server={t_srv_q}&secret={t_enc_secret}"
else:
    t_enc_secret = ""
    t_srv_path = ""
    telemt_tg_url = ""
    telemt_tme_url = ""

# 6.1. TeleMT Standalone MTProto Proxy (Fake-TLS ee + Self-SNI-Steal)
if en_mtproto:
    mt_sni = roles.get("telemt", "")
    mt_sec_hex = str(mtproto_sec.get("secret") or "").lower()
    mt_port = str(int(mtproto_sec.get("port")))
    mt_ee_secret = f"ee{mt_sec_hex}{mt_sni.encode('ascii').hex()}"
    mtproto_tg_url = f"tg://proxy?server={pub_ip}&port={mt_port}&secret={mt_ee_secret}"
    mtproto_tme_url = f"https://t.me/proxy?server={pub_ip}&port={mt_port}&secret={mt_ee_secret}"
else:
    mt_sni = ""
    mt_port = ""
    mtproto_tg_url = ""
    mtproto_tme_url = ""

# 7. scrypt-хеш пароля (открытый пароль в portal.json не хранится)
salt = os.urandom(16)
phash = hashlib.scrypt(
    portal_sec["password"].encode("utf-8"),
    salt=salt,
    n=16384,
    r=8,
    p=1,
    dklen=32,
)

qr_targets = {
    "happ": happ_url,
    "karing": karing_url,
    "vless": vless_uri,
    "hy2": hy2_uri,
}
if vless_grpc_uri:
    qr_targets["vless-grpc"] = vless_grpc_uri
if en_naive and naive_uri:
    qr_targets["naive"] = naive_uri
if en_telemt and telemt_tg_url:
    qr_targets["telemt"] = telemt_tg_url
if en_mtproto and mtproto_tg_url:
    qr_targets["telemt-mtproto"] = mtproto_tg_url
if en_mieru and mieru_uri:
    qr_targets["mieru"] = mieru_uri
if en_mieru and mieru_tcp_uri:
    qr_targets["mieru-tcp"] = mieru_tcp_uri
if en_mieru and mieru_udp_uri:
    qr_targets["mieru-udp"] = mieru_udp_uri
if en_tt and tt_deeplink:
    qr_targets["trusttunnel"] = tt_deeplink

payload = {
    "enabled_protocols": {
        "xray": True,
        "naive": en_naive,
        "amneziawg": en_awg,
        "telemt": en_telemt,
        "mieru": en_mieru,
        "telemt_mtproto": en_mtproto,
        "trusttunnel": en_tt,
    },
    "domains": {"base": base_d, "portal": portal_d},
    "auth": {
        "user": portal_sec["user"],
        "pass_salt": salt.hex(),
        "pass_hash": phash.hex(),
        "cookie_secret": portal_sec["cookie_secret"],
        "sub_token": sub_token,
    },
    "clients": {
        "xhttp_domain": xhttp_d,
        "xhttp_fp": xhttp_fp,
        "hy2_domain": hy2_d,
        "naive_domain": naive_d,
        "telemt_domain": telemt_d,
        "happ_sub_url": happ_sub_url,
        "happ_url": happ_url,
        "happ_sub_json": happ_sub_json,
        "karing_sub_url": karing_sub_url,
        "karing_url": karing_url,
        "karing_sub_b64": karing_sub_b64,
        "karing_sub_yaml": karing_sub_yaml,
        "karing_yaml_filename": karing_yaml_filename,
        "sub_filename": f"{telemt_sec.get('config_name', 'subscription')}.txt",
        "vless_uri": vless_uri,
        "vless_grpc_uri": vless_grpc_uri,
        "grpc_service_name": grpc_svc,
        "hy2_uri": hy2_uri,
        "naive_uri": naive_uri,
        "naive_json": naive_json,
        "awg_vpn_uri": awg_vpn_uri,
        "awg_conf": awg_conf,
        "awg_filename": awg_filename,
        "telemt_tg_url": telemt_tg_url,
        "telemt_tme_url": telemt_tme_url,
        "telemt_server_path": t_srv_path,
        "telemt_encoded_secret": t_enc_secret,
        "telemt_mtproto_tg_url": mtproto_tg_url,
        "telemt_mtproto_tme_url": mtproto_tme_url,
        "telemt_mtproto_port": mt_port,
        "telemt_mtproto_sni": mt_sni,
        "mieru_uri": mieru_uri,
        "mieru_tcp_uri": mieru_tcp_uri,
        "mieru_udp_uri": mieru_udp_uri,
        "mieru_json": mieru_json,
        "mieru_transport": m_tr,
        "mieru_ports": mieru_ports_str,
        "mieru_egress": m_egress,
        "trusttunnel_domain": tt_host,
        "trusttunnel_deeplink": tt_deeplink,
        "trusttunnel_toml": tt_toml,
        "trusttunnel_hostname": tt_host,
        "trusttunnel_address": tt_addr,
        "trusttunnel_user": tt_user,
        "trusttunnel_password": tt_pass,
        "trusttunnel_crak": tt_crak,
    },
    "qr_targets": qr_targets,
}

old_umask = os.umask(0o077)
try:
    with open(out_path, "w", encoding="utf-8") as out:
        json.dump(payload, out, indent=2)
finally:
    os.umask(old_umask)
PYEOF
}

_portal_install_systemd_unit() {
    cat > /etc/systemd/system/omega-portal.service <<EOF
[Unit]
Description=Omega_Proxy Authorization & Configuration Portal (Unix Socket)
After=network-online.target caddy.service
Wants=network-online.target

[Service]
Type=simple
User=${OMEGA_PORTAL_USER}
Group=caddy
RuntimeDirectory=omega-portal
RuntimeDirectoryMode=0750
Environment=OMEGA_PORTAL_CONF=${OMEGA_PORTAL_CONF}
Environment=OMEGA_PORTAL_SOCK=${OMEGA_PORTAL_SOCK}
Environment=OMEGA_WWW_DIR=${OMEGA_WWW_DIR}
Environment=OMEGA_PORTAL_LOG=${OMEGA_PORTAL_LOG}
ExecStart=/usr/bin/python3 ${OMEGA_PORTAL_BIN}
Restart=on-failure
RestartSec=2
LimitNOFILE=16384
LimitCORE=0
UMask=0027

NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_UNIX
ReadWritePaths=${OMEGA_PORTAL_LOG_DIR}
ReadOnlyPaths=${OMEGA_PORTAL_ETC_DIR} ${OMEGA_WWW_DIR} ${OMEGA_PORTAL_LIB_DIR}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 /etc/systemd/system/omega-portal.service
    systemctl daemon-reload
}

_portal_activate_caddy_routes() {
    local base_d portal_d
    base_d="$(jq -r '.domains.base' "$OMEGA_CONFIG_FILE")"
    portal_d="$(jq -r '.domains.roles.portal' "$OMEGA_CONFIG_FILE")"

    python3 - "$OMEGA_CADDY_CONF_DIR" "$base_d" "$portal_d" <<'PYEOF'
import os
import re
import sys

conf_dir, base_d, portal_d = sys.argv[1:4]
targets = {base_d.lower(), portal_d.lower()}

for fname in sorted(os.listdir(conf_dir)):
    if not fname.endswith(".caddy"):
        continue
    fpath = os.path.join(conf_dir, fname)
    with open(fpath, "r", encoding="utf-8") as f:
        lines = f.readlines()

    out = []
    skip_depth = 0
    changed = False
    for line in lines:
        if skip_depth > 0:
            skip_depth += line.count("{") - line.count("}")
            if skip_depth <= 0:
                skip_depth = 0
            changed = True
            continue
        m = re.match(r"^\s*([A-Za-z0-9._-]+)\s*\{", line)
        if m and m.group(1).lower() in targets:
            skip_depth = line.count("{") - line.count("}")
            changed = True
            continue
        out.append(line)

    if changed:
        cleaned = "".join(out).strip()
        if not cleaned:
            os.remove(fpath)
        else:
            with open(fpath, "w", encoding="utf-8") as f:
                f.write(cleaned + "\n")
PYEOF

    cat > "${OMEGA_CADDY_CONF_DIR}/05-portal-root.caddy" <<EOF
${base_d} {
    import omega_tls
    import omega_sec_headers
    reverse_proxy unix/${OMEGA_PORTAL_SOCK} {
        header_up X-Real-IP {remote_host}
        header_down -Via
    }
}
EOF

    cat > "${OMEGA_CADDY_CONF_DIR}/50-portal-configs.caddy" <<EOF
${portal_d} {
    import omega_tls
    import omega_sec_headers
    reverse_proxy unix/${OMEGA_PORTAL_SOCK} {
        header_up X-Real-IP {remote_host}
        header_down -Via
    }
}
EOF

    chown root:caddy "${OMEGA_CADDY_CONF_DIR}/05-portal-root.caddy" "${OMEGA_CADDY_CONF_DIR}/50-portal-configs.caddy"
    chmod 0640 "${OMEGA_CADDY_CONF_DIR}/05-portal-root.caddy" "${OMEGA_CADDY_CONF_DIR}/50-portal-configs.caddy"

    if ! "$OMEGA_CADDY_BIN" validate --config "${OMEGA_CADDY_ETC_DIR}/Caddyfile" --adapter caddyfile >/dev/null 2>&1; then
        log_error "portal" "Проверка caddy validate провалена после подключения маршрутов портала!"
        "$OMEGA_CADDY_BIN" validate --config "${OMEGA_CADDY_ETC_DIR}/Caddyfile" --adapter caddyfile 2>&1 | sed 's/^/  /' >&2 || true
        return 1
    fi

    systemctl reload caddy.service
}

_portal_configure_fail2ban() {
    if ! command -v fail2ban-client >/dev/null 2>&1; then
        return 0
    fi

    cat > /etc/fail2ban/filter.d/omega-portal.conf <<'EOF'
[Definition]
failregex = ^\S+\s+AUTH_FAIL\s+ip=<HOST>\s+
ignoreregex =
EOF

    cat > /etc/fail2ban/jail.d/omega-portal.local <<EOF
[omega-portal]
enabled = true
filter = omega-portal
port = http,https
logpath = ${OMEGA_PORTAL_LOG}
maxretry = 12
findtime = 600
bantime = 3600
EOF

    chmod 0644 /etc/fail2ban/filter.d/omega-portal.conf /etc/fail2ban/jail.d/omega-portal.local

    if ! fail2ban-client -t >/dev/null 2>&1; then
        log_warning "portal" "Проверка fail2ban-client -t не прошла — джейл omega-portal откачен."
        rm -f /etc/fail2ban/jail.d/omega-portal.local /etc/fail2ban/filter.d/omega-portal.conf
        return 1
    fi

    systemctl restart fail2ban.service
    log_success "portal" "Джейл Fail2ban 'omega-portal' активирован (maxretry=12, bantime=3600s)."
}

portal_install_and_configure() {
    _portal_install_deps || return 1
    _portal_ensure_user_and_dirs
    _portal_choose_credentials || return 1
    if protocols_is_enabled amneziawg; then
        _portal_sanitize_awg_i1
    fi

    local pub_ip
    pub_ip="$(_portal_detect_public_ipv4)"
    if [[ -z "$pub_ip" ]]; then
        log_error "portal" "Не удалось определить внешний IPv4 сервера для конфигурации AmneziaWG."
        return 1
    fi

    tx_begin "install-portal" "omega-portal" "caddy" || return 1
    local st_dir
    st_dir="$(tx_stage_dir)"

    if ! _portal_render_config "$st_dir" "$pub_ip"; then
        tx_rollback "Ошибка сборки конфигурации портала (portal.json)"
        return 1
    fi

    _portal_write_server_py "$OMEGA_PORTAL_BIN"
    if ! python3 -m py_compile "$OMEGA_PORTAL_BIN"; then
        tx_rollback "Синтаксическая ошибка в ${OMEGA_PORTAL_BIN}"
        return 1
    fi

    install -m 0400 -o "$OMEGA_PORTAL_USER" -g "$OMEGA_PORTAL_USER" "${st_dir}/portal.json" "$OMEGA_PORTAL_CONF"
    _portal_install_systemd_unit
    systemctl enable omega-portal.service >/dev/null 2>&1

    if ! systemctl restart omega-portal.service; then
        journalctl -u omega-portal.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        tx_rollback "Сбой запуска omega-portal.service"
        return 1
    fi

    local wait_i ready=0
    for (( wait_i = 1; wait_i <= 10; wait_i++ )); do
        if systemctl is-active --quiet omega-portal.service && [[ -S "$OMEGA_PORTAL_SOCK" ]]; then
            ready=1
            break
        fi
        sleep 1
    done
    if [[ "$ready" -ne 1 ]]; then
        journalctl -u omega-portal.service -n 25 --no-pager 2>/dev/null | sed 's/^/  /' >&2 || true
        tx_rollback "Unix-сокет ${OMEGA_PORTAL_SOCK} не появился в течение 10 секунд"
        return 1
    fi

    if ! _portal_activate_caddy_routes; then
        tx_rollback "Ошибка подключения маршрутов Caddy для портала"
        return 1
    fi

    local base_d portal_d sub_tok xhttp_fp resp_body sub_decoded
    base_d="$(jq -r '.domains.base' "$OMEGA_CONFIG_FILE")"
    portal_d="$(jq -r '.domains.roles.portal' "$OMEGA_CONFIG_FILE")"
    sub_tok="$(secrets_get '.portal.sub_token')"
    xhttp_fp="$(secrets_get '.xray_client.fingerprint')"
    [[ -z "$xhttp_fp" ]] && xhttp_fp="firefox"

    resp_body="$(curl -4 -fsS --http2 --max-time 8 "https://${base_d}/" || true)"
    if ! grep -Fq 'action="/auth/login"' <<< "$resp_body"; then
        tx_rollback "Проверка портала авторизации https://${base_d}/ не пройдена"
        return 1
    fi

    resp_body="$(curl -4 -fsS --http2 --max-time 8 "https://${portal_d}/" || true)"
    if ! grep -Fq 'Unauthorized Access' <<< "$resp_body"; then
        tx_rollback "Поддомен портала https://${portal_d}/ без сессии не вернул страницу Unauthorized Access"
        return 1
    fi

    # Проверка HAPP JSON-подписки (mode=stream-up + выбранный fp + маршрутизация)
    resp_body="$(curl -4 -fsS --http2 --max-time 8 "https://${portal_d}/sub/happ/${sub_tok}" || true)"
    if ! jq -e --arg fp "$xhttp_fp" '
        ((.[0].outbounds[0].settings.vnext[0].users[0].flow // "") == "")
        and .[0].outbounds[0].streamSettings.xhttpSettings.mode == "stream-up"
        and .[0].outbounds[0].streamSettings.tlsSettings.fingerprint == $fp
        and (.[0].routing.rules | length >= 6)
    ' <<< "$resp_body" >/dev/null 2>&1; then
        tx_rollback "Проверка HAPP JSON-подписки https://${portal_d}/sub/happ/... не пройдена"
        return 1
    fi

    # Проверка Karing Clash/Mihomo YAML-подписки
    resp_body="$(curl -4 -fsS --http2 --max-time 8 "https://${portal_d}/sub/${sub_tok}" || true)"
    if ! grep -Fq 'proxies:' <<< "$resp_body" \
        || ! grep -Fq 'type: vless' <<< "$resp_body" \
        || ! grep -Fq 'mode: "stream-up"' <<< "$resp_body" \
        || ! grep -Fq "client-fingerprint: \"${xhttp_fp}\"" <<< "$resp_body" \
        || ! grep -Fq 'type: hysteria2' <<< "$resp_body"; then
        tx_rollback "Проверка Karing YAML-подписки https://${portal_d}/sub/... не пройдена"
        return 1
    fi
    if declare -F protocols_is_enabled >/dev/null 2>&1 && protocols_is_enabled trusttunnel; then
        if ! grep -Fq 'type: trusttunnel' <<< "$resp_body"; then
            tx_rollback "В Karing YAML-подписке https://${portal_d}/sub/... отсутствует профиль TrustTunnel"
            return 1
        fi
    fi

    # Проверка legacy Base64-подписки (?format=base64)
    resp_body="$(curl -4 -fsS --http2 --max-time 8 "https://${portal_d}/sub/${sub_tok}?format=base64" || true)"
    sub_decoded="$(printf '%s' "$resp_body" | base64 -d 2>/dev/null || true)"
    if ! grep -Fq 'mode=stream-up' <<< "$sub_decoded" \
        || grep -Fq 'flow=' <<< "$sub_decoded" \
        || ! grep -Fq "fp=${xhttp_fp}" <<< "$sub_decoded"; then
        tx_rollback "Проверка legacy Base64-подписки https://${portal_d}/sub/...?format=base64 не пройдена"
        return 1
    fi

    _portal_configure_fail2ban || true
    tx_commit

    local p_user
    p_user="$(secrets_get '.portal.user')"
    state_update_jq '.proxy.components.portal = "installed" | .components.portal = {status: "active", version: "7.3", user: $u, socket: $s, fingerprint: $fp, fail2ban: "omega-portal"}' \
        --arg u "$p_user" --arg s "$OMEGA_PORTAL_SOCK" --arg fp "$xhttp_fp"
    log_success "portal" "Портал (https://${base_d}/) и панель конфигов (HAPP JSON + fp=${xhttp_fp} + AmneziaWG vpn:// + Amnezia Routing) обновлены и проверены."
}
