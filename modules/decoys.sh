#!/usr/bin/env bash
# Omega_Proxy — Этап 6.1: Единая дизайн-система Zensical / Material для всех 6 доменов
# - Синхронная смена отраслевой тематики (бренд, SVG-логотип, акцентный цвет, /policy.html) при сохранении оформления
# - Поддомены отдают только страницу Unauthorized Access (EN) со ссылкой на портал авторизации
# - Кнопка Terms of Use ведёт на /policy.html (robots.txt скрыт из навигации)

_decoys_rand_int() {
    local min="$1" max="$2"
    local span=$(( max - min + 1 ))
    local raw
    raw=$(( 16#$(openssl rand -hex 4) ))
    printf '%d' $(( (raw % span) + min ))
}

_decoys_pick() {
    local idx
    idx="$(_decoys_rand_int 1 "$#")"
    printf '%s' "${!idx}"
}

# Выбор отраслевой тематики (избегая повтора предыдущей при перегенерации)
_decoys_pick_theme() {
    local prev_theme="$1"
    local themes=("telemetry" "logistics" "geospatial" "energy" "archive" "aerospace")
    local chosen="" attempt
    for (( attempt = 1; attempt <= 12; attempt++ )); do
        chosen="$(_decoys_pick "${themes[@]}")"
        if [[ -z "$prev_theme" || "$chosen" != "$prev_theme" ]]; then
            break
        fi
    done
    printf '%s' "$chosen"
}

# Генерация геометрического SVG-логотипа для выбранной темы
_decoys_write_favicon() {
    local out_file="$1" accent="$2" shape="$3"
    case "$shape" in
        1)
            cat > "$out_file" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#0d1526"/>
  <polygon points="32,10 52,21 52,43 32,54 12,43 12,21" fill="none" stroke="${accent}" stroke-width="4.5" stroke-linejoin="round"/>
  <circle cx="32" cy="32" r="7" fill="${accent}"/>
</svg>
EOF
            ;;
        2)
            cat > "$out_file" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#0d1526"/>
  <rect x="14" y="14" width="15" height="15" rx="3" fill="${accent}"/>
  <rect x="35" y="14" width="15" height="15" rx="3" fill="${accent}" opacity="0.45"/>
  <rect x="14" y="35" width="15" height="15" rx="3" fill="${accent}" opacity="0.45"/>
  <rect x="35" y="35" width="15" height="15" rx="3" fill="${accent}"/>
</svg>
EOF
            ;;
        3)
            cat > "$out_file" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#0d1526"/>
  <circle cx="32" cy="32" r="18" fill="none" stroke="${accent}" stroke-width="4.5"/>
  <path d="M18 32 H46 M32 14 V50" stroke="${accent}" stroke-width="3" opacity="0.7"/>
  <circle cx="32" cy="32" r="5" fill="${accent}"/>
</svg>
EOF
            ;;
        4)
            cat > "$out_file" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#0d1526"/>
  <path d="M14 42 L26 24 L36 34 L50 16" fill="none" stroke="${accent}" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/>
  <circle cx="50" cy="16" r="4.5" fill="${accent}"/>
</svg>
EOF
            ;;
        5)
            cat > "$out_file" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#0d1526"/>
  <polygon points="32,12 52,48 12,48" fill="none" stroke="${accent}" stroke-width="4.5" stroke-linejoin="round"/>
  <line x1="22" y1="36" x2="42" y2="36" stroke="${accent}" stroke-width="3.5" stroke-linecap="round"/>
</svg>
EOF
            ;;
        *)
            cat > "$out_file" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#0d1526"/>
  <rect x="16" y="16" width="32" height="32" rx="8" fill="none" stroke="${accent}" stroke-width="4.5" transform="rotate(45 32 32)"/>
  <circle cx="32" cy="32" r="5.5" fill="${accent}"/>
</svg>
EOF
            ;;
    esac
}

# Единая таблица стилей Zensical / Material (тёмная по умолчанию + светлая тема, без внешних CDN)
_decoys_write_style() {
    local out_file="$1" accent="$2" accent_hover="$3" accent_soft="$4" brand="$5" build_id="$6"
    cat > "$out_file" <<EOF
/* ${brand} UI Design System — build ${build_id} */
:root {
  --bg: #0b1120;
  --bg-dot: rgba(148, 163, 184, 0.14);
  --surface: #111827;
  --surface-elev: #151f32;
  --surface-input: #0d1424;
  --text: #f1f5f9;
  --text-muted: #94a3b8;
  --border: rgba(148, 163, 184, 0.16);
  --border-strong: rgba(148, 163, 184, 0.28);
  --accent: ${accent};
  --accent-hover: ${accent_hover};
  --accent-soft: ${accent_soft};
  --danger-bg: rgba(185, 28, 28, 0.18);
  --danger-border: rgba(248, 113, 113, 0.42);
  --danger-text: #fca5a5;
  --ok-bg: rgba(16, 185, 129, 0.16);
  --ok-text: #34d399;
  --shadow: 0 22px 50px -18px rgba(0, 0, 0, 0.65);
  --radius: 14px;
  --font-sans: system-ui, -apple-system, 'Segoe UI', Roboto, 'Helvetica Neue', Arial, sans-serif;
  --font-mono: ui-monospace, 'SFMono-Regular', Menlo, Consolas, 'Liberation Mono', monospace;
}
[data-theme="light"] {
  --bg: #f4f6fa;
  --bg-dot: rgba(15, 23, 42, 0.08);
  --surface: #ffffff;
  --surface-elev: #ffffff;
  --surface-input: #f8fafc;
  --text: #0f172a;
  --text-muted: #475569;
  --border: rgba(15, 23, 42, 0.11);
  --border-strong: rgba(15, 23, 42, 0.22);
  --danger-bg: rgba(220, 38, 38, 0.08);
  --danger-border: rgba(220, 38, 38, 0.34);
  --danger-text: #b91c1c;
  --ok-bg: rgba(5, 150, 105, 0.1);
  --ok-text: #047857;
  --shadow: 0 18px 40px -20px rgba(15, 23, 42, 0.18);
}
* { box-sizing: border-box; }
html, body { height: 100%; }
body {
  margin: 0;
  font-family: var(--font-sans);
  background-color: var(--bg);
  background-image: radial-gradient(var(--bg-dot) 1px, transparent 1px);
  background-size: 24px 24px;
  color: var(--text);
  line-height: 1.6;
  display: flex;
  flex-direction: column;
  min-height: 100vh;
}
a { color: var(--accent); text-decoration: none; }
a:hover { text-decoration: underline; }
.topbar {
  position: sticky;
  top: 0;
  z-index: 30;
  background: var(--surface);
  border-bottom: 1px solid var(--border);
  backdrop-filter: blur(10px);
}
.topbar-inner {
  max-width: 1180px;
  margin: 0 auto;
  padding: 0 22px;
  height: 58px;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 18px;
}
.topbar-left {
  display: flex;
  align-items: center;
  gap: 28px;
  min-width: 0;
}
.brand {
  display: inline-flex;
  align-items: center;
  gap: 10px;
  font-weight: 700;
  font-size: 1.02rem;
  color: var(--text);
  letter-spacing: -0.01em;
  white-space: nowrap;
}
.brand:hover { text-decoration: none; }
.brand img { width: 26px; height: 26px; display: block; }
.nav-tabs {
  display: flex;
  align-items: center;
  gap: 6px;
  height: 58px;
}
.nav-tab {
  display: inline-flex;
  align-items: center;
  height: 58px;
  padding: 0 12px;
  font-size: 0.9rem;
  font-weight: 500;
  color: var(--text-muted);
  border-bottom: 2px solid transparent;
  transition: color 0.15s ease, border-color 0.15s ease;
  white-space: nowrap;
}
.nav-tab:hover { color: var(--text); text-decoration: none; }
.nav-tab.active {
  color: var(--accent);
  border-bottom-color: var(--accent);
  font-weight: 600;
}
.topbar-right {
  display: flex;
  align-items: center;
  gap: 10px;
}
.icon-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  height: 34px;
  padding: 0 11px;
  border-radius: 8px;
  border: 1px solid var(--border);
  background: transparent;
  color: var(--text-muted);
  font-size: 0.84rem;
  font-family: inherit;
  cursor: pointer;
  transition: border-color 0.15s ease, color 0.15s ease, background 0.15s ease;
}
.icon-btn:hover {
  color: var(--text);
  border-color: var(--border-strong);
  background: var(--accent-soft);
}
main {
  flex: 1 0 auto;
  width: 100%;
  max-width: 1180px;
  margin: 0 auto;
  padding: 36px 22px 48px;
}
main.center-shell {
  display: flex;
  align-items: center;
  justify-content: center;
}
.card {
  background: var(--surface-elev);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
  padding: 32px;
}
.auth-card {
  width: 100%;
  max-width: 440px;
  text-align: center;
}
.unauth-card {
  width: 100%;
  max-width: 500px;
  text-align: center;
}
.pill {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  padding: 4px 12px;
  border-radius: 999px;
  font-size: 0.78rem;
  font-weight: 600;
  color: var(--accent);
  background: var(--accent-soft);
  border: 1px solid var(--border);
  font-family: var(--font-mono);
  margin-bottom: 14px;
}
.pill-dot {
  width: 7px;
  height: 7px;
  border-radius: 50%;
  background: var(--accent);
}
.lock-circle {
  width: 54px;
  height: 54px;
  margin: 0 auto 16px;
  border-radius: 50%;
  background: var(--accent-soft);
  border: 1px solid var(--border-strong);
  display: flex;
  align-items: center;
  justify-content: center;
  color: var(--accent);
}
h1 {
  margin: 0 0 10px;
  font-size: 1.55rem;
  font-weight: 700;
  letter-spacing: -0.02em;
  line-height: 1.25;
}
h2 {
  margin: 0 0 12px;
  font-size: 1.15rem;
  font-weight: 600;
}
.subtitle {
  margin: 0 0 22px;
  color: var(--text-muted);
  font-size: 0.92rem;
}
.alert-error {
  display: flex;
  align-items: flex-start;
  gap: 10px;
  text-align: left;
  padding: 11px 14px;
  margin-bottom: 18px;
  border-radius: 10px;
  background: var(--danger-bg);
  border: 1px solid var(--danger-border);
  color: var(--danger-text);
  font-size: 0.86rem;
  line-height: 1.45;
}
.alert-info {
  text-align: left;
  padding: 12px 15px;
  margin: 0 0 20px;
  border-radius: 10px;
  background: var(--accent-soft);
  border-left: 3px solid var(--accent);
  color: var(--text);
  font-size: 0.88rem;
}
.form-group {
  text-align: left;
  margin-bottom: 16px;
}
.form-label {
  display: block;
  margin-bottom: 6px;
  font-size: 0.84rem;
  font-weight: 600;
  color: var(--text);
}
.input-wrap {
  position: relative;
  display: flex;
  align-items: center;
}
.input {
  width: 100%;
  height: 42px;
  padding: 0 13px;
  border-radius: 9px;
  border: 1px solid var(--border-strong);
  background: var(--surface-input);
  color: var(--text);
  font-size: 0.92rem;
  font-family: inherit;
  outline: none;
  transition: border-color 0.15s ease, box-shadow 0.15s ease;
}
.input.has-toggle { padding-right: 42px; }
.input:focus {
  border-color: var(--accent);
  box-shadow: 0 0 0 3px var(--accent-soft);
}
.input:disabled { opacity: 0.55; cursor: not-allowed; }
.pwd-toggle {
  position: absolute;
  right: 8px;
  background: transparent;
  border: none;
  color: var(--text-muted);
  cursor: pointer;
  padding: 4px 6px;
  font-size: 0.82rem;
}
.pwd-toggle:hover { color: var(--text); }
.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  height: 42px;
  padding: 0 18px;
  border-radius: 9px;
  border: 1px solid transparent;
  font-size: 0.92rem;
  font-weight: 600;
  font-family: inherit;
  cursor: pointer;
  transition: background 0.15s ease, opacity 0.15s ease, border-color 0.15s ease;
  text-decoration: none;
}
.btn:hover { text-decoration: none; }
.btn-primary {
  background: var(--accent);
  color: #06101c;
}
.btn-primary:hover { background: var(--accent-hover); }
.btn-primary:disabled { opacity: 0.5; cursor: not-allowed; }
.btn-secondary {
  background: transparent;
  border-color: var(--border-strong);
  color: var(--text);
}
.btn-secondary:hover { background: var(--accent-soft); border-color: var(--accent); }
.btn-block { width: 100%; }
.btn-sm { height: 34px; padding: 0 12px; font-size: 0.82rem; }
.policy-shell { max-width: 820px; margin: 0 auto; }
.policy-shell h2 { margin-top: 24px; }
.policy-shell p, .policy-shell li { color: var(--text-muted); font-size: 0.94rem; }
.dash-header {
  display: flex;
  align-items: flex-end;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 14px;
  margin-bottom: 22px;
}
.tabs-bar {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  margin-bottom: 22px;
  border-bottom: 1px solid var(--border);
  padding-bottom: 12px;
}
.tab-btn {
  height: 36px;
  padding: 0 14px;
  border-radius: 8px;
  border: 1px solid var(--border);
  background: var(--surface);
  color: var(--text-muted);
  font-size: 0.86rem;
  font-weight: 600;
  font-family: inherit;
  cursor: pointer;
}
.tab-btn:hover { color: var(--text); border-color: var(--border-strong); }
.tab-btn.active {
  background: var(--accent-soft);
  border-color: var(--accent);
  color: var(--accent);
}
.tab-panel { display: none; }
.tab-panel.active { display: block; }
.cfg-grid {
  display: grid;
  grid-template-columns: 1fr 240px;
  gap: 22px;
  align-items: start;
}
@media (max-width: 820px) {
  .cfg-grid { grid-template-columns: 1fr; }
  .nav-tabs { gap: 2px; }
  .nav-tab { padding: 0 8px; font-size: 0.84rem; }
}
.code-box {
  background: var(--surface-input);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 13px 14px;
  font-family: var(--font-mono);
  font-size: 0.82rem;
  color: var(--text);
  overflow-x: auto;
  word-break: break-all;
  white-space: pre-wrap;
  margin: 8px 0 14px;
}
.actions-row {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  margin-bottom: 16px;
}
.qr-card {
  background: #ffffff;
  border-radius: 12px;
  padding: 14px;
  text-align: center;
  border: 1px solid var(--border);
}
.qr-card svg { width: 100%; height: auto; max-width: 204px; display: block; margin: 0 auto; }
.qr-caption {
  margin-top: 8px;
  color: #334155;
  font-size: 0.78rem;
  font-weight: 600;
}
.kv-table {
  width: 100%;
  border-collapse: collapse;
  font-size: 0.86rem;
  margin-top: 10px;
}
.kv-table th, .kv-table td {
  text-align: left;
  padding: 9px 10px;
  border-bottom: 1px solid var(--border);
}
.kv-table th { color: var(--text-muted); font-weight: 600; width: 34%; }
.kv-table td { font-family: var(--font-mono); word-break: break-all; }
.sub-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 18px;
  margin-bottom: 16px;
}
.modal-backdrop {
  position: fixed;
  inset: 0;
  z-index: 90;
  background: rgba(2, 6, 23, 0.76);
  backdrop-filter: blur(4px);
  display: none;
  align-items: center;
  justify-content: center;
  padding: 20px;
}
.modal-backdrop.open { display: flex; }
.modal-box {
  width: 100%;
  max-width: 360px;
  background: var(--surface-elev);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
  padding: 22px;
  text-align: center;
}
.modal-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  margin-bottom: 14px;
}
.modal-head h3 { margin: 0; font-size: 1rem; font-weight: 600; text-align: left; }
.modal-qr {
  background: #ffffff;
  border-radius: 12px;
  padding: 16px;
  min-height: 220px;
  display: flex;
  align-items: center;
  justify-content: center;
  color: #334155;
  font-size: 0.86rem;
}
.modal-qr svg { width: 100%; max-width: 240px; height: auto; display: block; }
footer {
  flex-shrink: 0;
  border-top: 1px solid var(--border);
  background: var(--surface);
  padding: 16px 22px;
  color: var(--text-muted);
  font-size: 0.82rem;
}
.footer-inner {
  max-width: 1180px;
  margin: 0 auto;
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 10px;
}
EOF
}

# Локальный переключатель тёмной/светлой темы и вспомогательные действия интерфейса
_decoys_write_theme_js() {
    local out_file="$1"
    cat > "$out_file" <<'EOF'
(function () {
  var key = 'omega_ui_theme';
  var root = document.documentElement;
  function applyTheme(t) {
    if (t === 'light') {
      root.setAttribute('data-theme', 'light');
    } else {
      root.removeAttribute('data-theme');
    }
    var btn = document.getElementById('themeToggleBtn');
    if (btn) {
      btn.textContent = t === 'light' ? 'Dark' : 'Light';
      btn.setAttribute('aria-label', t === 'light' ? 'Switch to dark theme' : 'Switch to light theme');
    }
  }
  var saved = 'dark';
  try { saved = localStorage.getItem(key) || 'dark'; } catch (e) {}
  applyTheme(saved);
  document.addEventListener('DOMContentLoaded', function () {
    applyTheme(saved);
    var btn = document.getElementById('themeToggleBtn');
    if (btn) {
      btn.addEventListener('click', function () {
        saved = root.getAttribute('data-theme') === 'light' ? 'dark' : 'light';
        try { localStorage.setItem(key, saved); } catch (e) {}
        applyTheme(saved);
      });
    }
    document.querySelectorAll('[data-copy-target]').forEach(function (el) {
      el.addEventListener('click', function () {
        var id = el.getAttribute('data-copy-target');
        var src = document.getElementById(id);
        if (!src) return;
        var val = src.textContent || '';
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(val).then(function () {
            var old = el.textContent;
            el.textContent = 'Copied';
            setTimeout(function () { el.textContent = old; }, 1600);
          });
        }
      });
    });
    document.querySelectorAll('[data-tab-target]').forEach(function (btnTab) {
      btnTab.addEventListener('click', function () {
        var target = btnTab.getAttribute('data-tab-target');
        document.querySelectorAll('[data-tab-target]').forEach(function (b) { b.classList.remove('active'); });
        document.querySelectorAll('.tab-panel').forEach(function (p) { p.classList.remove('active'); });
        btnTab.classList.add('active');
        var panel = document.getElementById(target);
        if (panel) panel.classList.add('active');
      });
    });
    var pwdBtn = document.getElementById('pwdToggleBtn');
    var pwdInp = document.getElementById('passwordInput');
    if (pwdBtn && pwdInp) {
      pwdBtn.addEventListener('click', function () {
        var isPwd = pwdInp.type === 'password';
        pwdInp.type = isPwd ? 'text' : 'password';
        pwdBtn.textContent = isPwd ? 'Hide' : 'Show';
      });
    }
    var qrModal = document.getElementById('qrModal');
    var qrTitle = document.getElementById('qrModalTitle');
    var qrBody = document.getElementById('qrModalBody');
    var qrClose = document.getElementById('qrModalClose');
    function closeQrModal() {
      if (qrModal) qrModal.classList.remove('open');
    }
    if (qrClose) qrClose.addEventListener('click', closeQrModal);
    if (qrModal) {
      qrModal.addEventListener('click', function (ev) {
        if (ev.target === qrModal) closeQrModal();
      });
      document.addEventListener('keydown', function (ev) {
        if (ev.key === 'Escape') closeQrModal();
      });
    }
    document.querySelectorAll('[data-qr-url]').forEach(function (qbtn) {
      qbtn.addEventListener('click', function () {
        if (!qrModal || !qrBody) return;
        var url = qbtn.getAttribute('data-qr-url');
        var title = qbtn.getAttribute('data-qr-title') || 'QR Code';
        if (qrTitle) qrTitle.textContent = title;
        qrBody.textContent = 'Generating QR...';
        qrModal.classList.add('open');
        fetch(url, { credentials: 'same-origin' })
          .then(function (r) {
            if (!r.ok) throw new Error('HTTP ' + r.status);
            return r.text();
          })
          .then(function (svg) {
            qrBody.innerHTML = svg;
          })
          .catch(function () {
            qrBody.textContent = 'Failed to generate QR code.';
          });
      });
    });
    var cd = document.getElementById('lockCountdown');
    if (cd) {
      var secs = parseInt(cd.getAttribute('data-seconds') || '0', 10);
      var subBtn = document.getElementById('loginSubmitBtn');
      if (secs > 0) {
        var timer = setInterval(function () {
          secs -= 1;
          if (secs <= 0) {
            clearInterval(timer);
            cd.textContent = '0';
            if (subBtn) subBtn.disabled = false;
            window.location.href = '/';
          } else {
            cd.textContent = String(secs);
          }
        }, 1000);
      }
    }
  });
})();
EOF
}

_decoys_write_robots() {
    local out_file="$1"
    cat > "$out_file" <<'EOF'
User-agent: *
Disallow: /auth/
Disallow: /api/
Disallow: /internal/
EOF
}

# Страница Terms of Use & Access Policy (/policy.html) — уникальна для выбранной тематики
_decoys_write_policy_html() {
    local out_file="$1" dom="$2" base_d="$3" brand="$4" industry="$5" policy_lead="$6" policy_scope="$7" policy_ret="$8" year="$9"
    cat > "$out_file" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Terms of Use — ${brand}</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/style.css">
  <script src="/theme.js"></script>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="topbar-left">
        <a class="brand" href="https://${base_d}/"><img src="/favicon.svg" alt=""><span>${brand}</span></a>
        <nav class="nav-tabs">
          <a class="nav-tab" href="https://${base_d}/">Portal</a>
          <a class="nav-tab active" href="/policy.html">Terms of Use</a>
        </nav>
      </div>
      <div class="topbar-right">
        <button type="button" class="icon-btn" id="themeToggleBtn">Light</button>
      </div>
    </div>
  </header>
  <main>
    <article class="card policy-shell">
      <span class="pill"><span class="pill-dot"></span>${dom}</span>
      <h1>Terms of Use &amp; Access Governance</h1>
      <p class="subtitle">${industry} &middot; Effective ${year}</p>
      <div class="alert-info">${policy_lead}</div>
      <h2>1. Authorized Access Scope</h2>
      <p>${policy_scope}</p>
      <h2>2. Audit Logging &amp; Session Retention</h2>
      <p>${policy_ret}</p>
      <h2>3. Prohibited Automated Probing</h2>
      <p>Credential stuffing, automated enumeration of internal endpoints, and unauthorized scraping against <code>${base_d}</code> or its regional service nodes are strictly prohibited and subject to automated rate limiting.</p>
      <h2>4. Governance Contact</h2>
      <p>Operational inquiries regarding access credentials or compliance records should be directed to <code>governance@${base_d}</code>.</p>
      <div style="margin-top:24px;">
        <a class="btn btn-secondary btn-sm" href="https://${base_d}/">&larr; Return to Authorization Portal</a>
      </div>
    </article>
  </main>
  <footer>
    <div class="footer-inner">
      <span>&copy; ${year} ${brand}. All rights reserved.</span>
      <span><a href="/policy.html">Terms of Use</a></span>
    </div>
  </footer>
</body>
</html>
EOF
}

# Страница Unauthorized Access (EN) для всех поддоменов
_decoys_write_unauth_html() {
    local out_file="$1" dom="$2" base_d="$3" brand="$4" year="$5" build_id="$6"
    cat > "$out_file" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Unauthorized Access — ${brand} (${dom})</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/style.css">
  <script src="/theme.js"></script>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="topbar-left">
        <a class="brand" href="https://${base_d}/"><img src="/favicon.svg" alt=""><span>${brand}</span></a>
        <nav class="nav-tabs">
          <a class="nav-tab" href="https://${base_d}/">Portal</a>
          <a class="nav-tab" href="/policy.html">Terms of Use</a>
        </nav>
      </div>
      <div class="topbar-right">
        <button type="button" class="icon-btn" id="themeToggleBtn">Light</button>
      </div>
    </div>
  </header>
  <main class="center-shell">
    <section class="card unauth-card" data-node="${dom}" data-rev="${build_id}">
      <div class="lock-circle" aria-hidden="true">
        <svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
          <rect x="3" y="11" width="18" height="11" rx="2" ry="2"></rect>
          <path d="M7 11V7a5 5 0 0 1 10 0v4"></path>
        </svg>
      </div>
      <span class="pill"><span class="pill-dot"></span>${dom}</span>
      <h1>Unauthorized Access</h1>
      <p class="subtitle">Access to this resource requires an active authenticated session. To authorize, please proceed to the Authorization Portal.</p>
      <a class="btn btn-primary btn-block" href="https://${base_d}/">Go to Authorization Portal &rarr;</a>
    </section>
  </main>
  <footer>
    <div class="footer-inner">
      <span>&copy; ${year} ${brand}. All rights reserved.</span>
      <span><a href="/policy.html">Terms of Use</a></span>
    </div>
  </footer>
</body>
</html>
EOF
}

# Статический резервный HTML для корневого домена (до активации omega-portal; в боевом режиме корень обслуживает omega-portal)
_decoys_write_root_fallback_html() {
    local out_file="$1" base_d="$2" brand="$3" portal_title="$4" portal_sub="$5" year="$6" build_id="$7"
    cat > "$out_file" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${portal_title} — ${brand}</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/style.css">
  <script src="/theme.js"></script>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="topbar-left">
        <a class="brand" href="/"><img src="/favicon.svg" alt=""><span>${brand}</span></a>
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
    <section class="card auth-card" data-node="${base_d}" data-rev="${build_id}">
      <span class="pill"><span class="pill-dot"></span>${base_d}</span>
      <h1>${portal_title}</h1>
      <p class="subtitle">${portal_sub}</p>
      <form method="post" action="/auth/login" autocomplete="off">
        <div class="form-group">
          <label class="form-label" for="usernameInput">Operator ID</label>
          <input class="input" id="usernameInput" name="username" type="text" required autocomplete="username" placeholder="Enter your operator ID">
        </div>
        <div class="form-group">
          <label class="form-label" for="passwordInput">Access Key</label>
          <div class="input-wrap">
            <input class="input has-toggle" id="passwordInput" name="password" type="password" required autocomplete="current-password" placeholder="Enter your access key">
            <button type="button" class="pwd-toggle" id="pwdToggleBtn">Show</button>
          </div>
        </div>
        <button type="submit" class="btn btn-primary btn-block" id="loginSubmitBtn">Sign In</button>
      </form>
    </section>
  </main>
  <footer>
    <div class="footer-inner">
      <span>&copy; ${year} ${brand}. All rights reserved.</span>
      <span><a href="/policy.html">Terms of Use</a></span>
    </div>
  </footer>
</body>
</html>
EOF
}

# Транзакционная генерация единого оформления Zensical/Material для всех 6 доменов
# shellcheck disable=SC2120
decoys_install_and_configure() {
    local force_regen="${1:-0}"

    if [[ ! -f "$OMEGA_CONFIG_FILE" ]]; then
        log_error "decoys" "Не найден ${OMEGA_CONFIG_FILE}. Сначала настройте домены."
        return 1
    fi

    local base_d xhttp_d naive_d telemt_d hy2_d portal_d
    base_d="$(jq -r '.domains.base // empty' "$OMEGA_CONFIG_FILE")"
    xhttp_d="$(jq -r '.domains.roles.xhttp // empty' "$OMEGA_CONFIG_FILE")"
    naive_d="$(jq -r '.domains.roles.naive // empty' "$OMEGA_CONFIG_FILE")"
    telemt_d="$(jq -r '.domains.roles.telemt // empty' "$OMEGA_CONFIG_FILE")"
    hy2_d="$(jq -r '.domains.roles.hysteria // empty' "$OMEGA_CONFIG_FILE")"
    portal_d="$(jq -r '.domains.roles.portal // empty' "$OMEGA_CONFIG_FILE")"

    local domains=("$base_d" "$xhttp_d" "$hy2_d" "$portal_d")
    if protocols_is_enabled naive; then
        if [[ -z "$naive_d" ]]; then
            log_error "decoys" "В ${OMEGA_CONFIG_FILE} не задан поддомен NaiveProxy."
            return 1
        fi
        domains+=("$naive_d")
    fi
    if protocols_is_enabled telemt; then
        if [[ -z "$telemt_d" ]]; then
            log_error "decoys" "В ${OMEGA_CONFIG_FILE} не задан поддомен TeleMT."
            return 1
        fi
        domains+=("$telemt_d")
    fi

    local d_chk
    for d_chk in "${domains[@]}"; do
        if [[ -z "$d_chk" ]]; then
            log_error "decoys" "В ${OMEGA_CONFIG_FILE} заполнены не все обязательные домены."
            return 1
        fi
    done
    local dom_count="${#domains[@]}"

    local cur_ver
    cur_ver="$(state_get '.components.decoys.design_version' '')"
    if [[ "$force_regen" -ne 1 && "$cur_ver" == "$OMEGA_PORTAL_DESIGN_VER" && -s "${OMEGA_WWW_DIR}/theme.json" ]]; then
        local all_present=1
        for d_chk in "${domains[@]}"; do
            if [[ ! -s "${OMEGA_WWW_DIR}/${d_chk}/index.html" || ! -s "${OMEGA_WWW_DIR}/${d_chk}/policy.html" || ! -s "${OMEGA_WWW_DIR}/${d_chk}/theme.js" ]]; then
                all_present=0
                break
            fi
        done
        if [[ "$all_present" -eq 1 ]]; then
            log_info "decoys" "Единое оформление (${OMEGA_PORTAL_DESIGN_VER}) уже развёрнуто для всех ${dom_count} активных доменов — пропуск."
            return 0
        fi
    fi

    if protocols_is_enabled telemt; then
        tx_begin "install-decoys" "tproxy-server" "caddy" || return 1
    else
        tx_begin "install-decoys" "caddy" || return 1
    fi
    local st_dir st_www bak_www
    st_dir="$(tx_stage_dir)"
    st_www="${st_dir}/www"
    bak_www="${st_dir}/www.old"
    mkdir -p "$st_www"

    local prev_theme theme brand industry accent accent_hover accent_soft shape
    local portal_title portal_sub policy_lead policy_scope policy_ret year build_id
    prev_theme="$(state_get '.components.decoys.theme' '')"
    theme="$(_decoys_pick_theme "$prev_theme")"
    year="$(date -u '+%Y')"
    build_id="$(openssl rand -hex 5)"

    case "$theme" in
        telemetry)
            brand="$(_decoys_pick "Meridian Grid" "Boreal Telemetry" "Kestrel Metrics" "Alder Systems")"
            industry="Industrial Telemetry & Distributed Monitoring"
            accent="#06b6d4"; accent_hover="#22d3ee"; accent_soft="rgba(6, 182, 212, 0.14)"; shape=1
            portal_title="${brand} Operations Portal"
            portal_sub="Sign in with your operator credentials to access regional telemetry workspaces."
            policy_lead="This platform provides restricted access to regional ingestion collectors and diagnostic streams operated by ${brand}."
            policy_scope="Access to ${base_d} and associated collection nodes is granted exclusively to authorized engineering personnel holding valid operator credentials."
            policy_ret="Authentication events and invalid credential submissions are recorded for 90 days to maintain operational security and audit compliance."
            ;;
        logistics)
            brand="$(_decoys_pick "Boreal Freight" "Northstar EDI" "HarborLine Systems" "Solstice Cargo")"
            industry="Maritime Logistics & Supply Chain EDI"
            accent="#6366f1"; accent_hover="#818cf8"; accent_soft="rgba(99, 102, 241, 0.15)"; shape=2
            portal_title="${brand} Dispatch Portal"
            portal_sub="Sign in with your partner credentials to manage EDI corridors and manifests."
            policy_lead="Electronic Data Interchange gateways and freight routing manifests on ${base_d} are operated exclusively for registered logistics partners of ${brand}."
            policy_scope="All customs pre-clearance schedules and regional hub endpoints require an active authenticated session issued via the primary dispatch portal."
            policy_ret="Session identifiers expire automatically after 12 hours of issuance. Failed login attempts are logged and subject to automated lockout thresholds."
            ;;
        geospatial)
            brand="$(_decoys_pick "Kestrel Geo" "Veridian Earth" "Strata Mapping" "Orbis Geomatics")"
            industry="Geospatial Analytics & Earth Observation"
            accent="#10b981"; accent_hover="#34d399"; accent_soft="rgba(16, 185, 129, 0.14)"; shape=3
            portal_title="${brand} Observation Portal"
            portal_sub="Sign in with your analyst credentials to access regional tile catalogs."
            policy_lead="Satellite imagery pipelines, orthorectification queues, and coordinate datasets published by ${brand} are governed under restricted institutional licensing."
            policy_scope="Direct requests to regional dataset endpoints without a verified portal session are denied by default to protect compute quotas."
            policy_ret="Access records, authentication timestamps, and source network metadata are retained for audit verification in accordance with internal security controls."
            ;;
        energy)
            brand="$(_decoys_pick "Strata Power" "Cobalt Grid" "Helios Dispatch" "Vanguard Energy")"
            industry="Energy Grid Dispatch & Load Forecasting"
            accent="#f59e0b"; accent_hover="#fbbf24"; accent_soft="rgba(245, 158, 11, 0.14)"; shape=4
            portal_title="${brand} Control Portal"
            portal_sub="Sign in with your dispatcher credentials to access grid forecasting tools."
            policy_lead="Substation load schedules, regional balancing telemetry, and tariff manifests hosted by ${brand} are restricted to certified energy operators."
            policy_scope="All regional service nodes enforce strict session verification. Unauthenticated access attempts are redirected to the primary control portal."
            policy_ret="Security telemetry regarding invalid credential attempts is retained for 60 days and integrated with automated network protection controls."
            ;;
        archive)
            brand="$(_decoys_pick "Veridian Archive" "Halcyon Index" "Lumen Repository" "Cinder Records")"
            industry="Environmental Research & Dataset Archive"
            accent="#0ea5e9"; accent_hover="#38bdf8"; accent_soft="rgba(14, 165, 233, 0.14)"; shape=5
            portal_title="${brand} Research Portal"
            portal_sub="Sign in with your researcher credentials to access curated dataset collections."
            policy_lead="Climate baselines, hydrological tables, and verified archival manifests maintained by ${brand} are distributed exclusively to registered research accounts."
            policy_scope="Subdomain storage nodes do not permit anonymous browsing. Researchers must authenticate on ${base_d} prior to accessing collection indexes."
            policy_ret="Authentication logs are maintained solely for abuse prevention and quota accounting and are purged on a rolling 90-day schedule."
            ;;
        *)
            brand="$(_decoys_pick "Calder Metrology" "Kova Dynamics" "Meridian Aero" "Alder Calibration")"
            industry="Precision Calibration & Sensor Metrology"
            accent="#8b5cf6"; accent_hover="#a78bfa"; accent_soft="rgba(139, 92, 246, 0.15)"; shape=6
            portal_title="${brand} Calibration Portal"
            portal_sub="Sign in with your laboratory credentials to access signed calibration baselines."
            policy_lead="Signed firmware baselines, thermal tolerance tables, and laboratory certificates hosted by ${brand} require verified operator authentication."
            policy_scope="Access to calibration registries on regional subdomains is restricted to active portal sessions issued exclusively by ${base_d}."
            policy_ret="All authentication attempts are logged with source IP metadata to enforce brute-force protection and laboratory audit standards."
            ;;
    esac

    # Общий метафайл темы для синхронизации с omega-portal
    jq -n \
        --arg dv "$OMEGA_PORTAL_DESIGN_VER" \
        --arg th "$theme" \
        --arg br "$brand" \
        --arg ind "$industry" \
        --arg acc "$accent" \
        --arg pt "$portal_title" \
        --arg ps "$portal_sub" \
        --arg yr "$year" \
        --arg bid "$build_id" \
        '{
            design_version: $dv,
            theme: $th,
            brand: $br,
            industry: $ind,
            accent: $acc,
            portal_title: $pt,
            portal_subtitle: $ps,
            year: $yr,
            build_id: $bid
        }' > "${st_www}/theme.json"

    local dom site_dir
    for dom in "${domains[@]}"; do
        site_dir="${st_www}/${dom}"
        mkdir -p "$site_dir"
        _decoys_write_favicon "${site_dir}/favicon.svg" "$accent" "$shape"
        _decoys_write_style "${site_dir}/style.css" "$accent" "$accent_hover" "$accent_soft" "$brand" "$build_id"
        _decoys_write_theme_js "${site_dir}/theme.js"
        _decoys_write_robots "${site_dir}/robots.txt"
        _decoys_write_policy_html "${site_dir}/policy.html" "$dom" "$base_d" "$brand" "$industry" "$policy_lead" "$policy_scope" "$policy_ret" "$year"

        if [[ "$dom" == "$base_d" ]]; then
            _decoys_write_root_fallback_html "${site_dir}/index.html" "$base_d" "$brand" "$portal_title" "$portal_sub" "$year" "$build_id"
        else
            _decoys_write_unauth_html "${site_dir}/index.html" "$dom" "$base_d" "$brand" "$year" "$build_id"
        fi
    done

    # Самопроверка: уникальные index.html для каждого активного домена и отсутствие стоп-слов
    local uniq_html
    uniq_html="$(sha256sum "${st_www}/"*/index.html | awk '{print $1}' | sort -u | wc -l)"
    if [[ "$uniq_html" -ne "$dom_count" ]]; then
        tx_rollback "Ожидалось ${dom_count} уникальных index.html, получено ${uniq_html}"
        return 1
    fi
    if grep -riEq '\b(xray|vless|hysteria|naiveproxy|telemt|tproxy|amnezia|wireguard|mtproto|vpn|proxy|omega_proxy)\b' "$st_www"; then
        tx_rollback "В сгенерированных сайтах обнаружены запрещённые ключевые слова!"
        return 1
    fi
    log_success "decoys" "Сгенерирована единая тематика '${theme}' (${brand}, акцент ${accent}); проверка стоп-слов и ${dom_count}/${dom_count} HTML пройдена."

    # Атомарная публикация
    if [[ -d "$OMEGA_WWW_DIR" ]]; then
        cp -a "$OMEGA_WWW_DIR" "$bak_www"
    fi
    mkdir -p "$OMEGA_WWW_DIR"
    install -m 0644 -o root -g root "${st_www}/theme.json" "${OMEGA_WWW_DIR}/theme.json"

    for dom in "${domains[@]}"; do
        rm -rf "${OMEGA_WWW_DIR:?}/${dom}.new"
        cp -a "${st_www}/${dom}" "${OMEGA_WWW_DIR}/${dom}.new"
        chown -R root:root "${OMEGA_WWW_DIR}/${dom}.new"
        find "${OMEGA_WWW_DIR}/${dom}.new" -type d -exec chmod 0755 {} +
        find "${OMEGA_WWW_DIR}/${dom}.new" -type f -exec chmod 0644 {} +
        rm -rf "${OMEGA_WWW_DIR:?}/${dom}"
        mv -f "${OMEGA_WWW_DIR}/${dom}.new" "${OMEGA_WWW_DIR}/${dom}"
    done

    # Перезапуск tproxy-server (переиндексация static_routes: "exact" в public_dir)
    if systemctl is-active --quiet tproxy-server.service; then
        systemctl restart tproxy-server.service
        local wait_i tp_ok=0
        for (( wait_i = 1; wait_i <= 10; wait_i++ )); do
            if systemctl is-active --quiet tproxy-server.service \
                && curl -4fsS --max-time 3 "http://${OMEGA_TPROXY_ADMIN}/readyz" >/dev/null 2>&1; then
                tp_ok=1
                break
            fi
            sleep 1
        done
        if [[ "$tp_ok" -ne 1 ]]; then
            if [[ -d "$bak_www" ]]; then
                rm -rf "${OMEGA_WWW_DIR:?}"
                cp -a "$bak_www" "$OMEGA_WWW_DIR"
            fi
            systemctl restart tproxy-server.service 2>/dev/null || true
            tx_rollback "tproxy-server.service не прошёл /readyz после обновления сайтов"
            return 1
        fi
    fi

    # Перезапуск omega-portal и ожидание готовности Unix-сокета (0660 для caddy)
    if systemctl is-active --quiet omega-portal.service 2>/dev/null; then
        systemctl restart omega-portal.service || true
        local p_sock="${OMEGA_PORTAL_SOCK:-/run/omega-portal/portal.sock}"
        local wait_p p_ok=0 p_perm=""
        for (( wait_p = 1; wait_p <= 20; wait_p++ )); do
            p_perm="$(stat -c '%a' "$p_sock" 2>/dev/null || true)"
            if systemctl is-active --quiet omega-portal.service && [[ -S "$p_sock" && "$p_perm" == "660" ]]; then
                p_ok=1
                break
            fi
            sleep 0.5
        done
        if [[ "$p_ok" -ne 1 ]]; then
            if [[ -d "$bak_www" ]]; then
                rm -rf "${OMEGA_WWW_DIR:?}"
                cp -a "$bak_www" "$OMEGA_WWW_DIR"
                systemctl restart tproxy-server.service 2>/dev/null || true
                systemctl restart omega-portal.service 2>/dev/null || true
            fi
            tx_rollback "omega-portal.service не подготовил сокет ${p_sock} после смены темы"
            return 1
        fi
    fi

    # Внешняя проверка HTTPS на всех 6 доменах (с повторами после перезапуска служб)
    local ep ep_ok try_i
    for dom in "${domains[@]}"; do
        for ep in "/" "/policy.html" "/style.css" "/theme.js" "/favicon.svg"; do
            ep_ok=0
            for (( try_i = 1; try_i <= 3; try_i++ )); do
                if curl -4 -fsSI --http2 --max-time 8 "https://${dom}${ep}" >/dev/null 2>&1; then
                    ep_ok=1
                    break
                fi
                sleep 1
            done
            if [[ "$ep_ok" -ne 1 ]]; then
                if [[ -d "$bak_www" ]]; then
                    rm -rf "${OMEGA_WWW_DIR:?}"
                    cp -a "$bak_www" "$OMEGA_WWW_DIR"
                    systemctl restart tproxy-server.service 2>/dev/null || true
                    systemctl restart omega-portal.service 2>/dev/null || true
                fi
                tx_rollback "Проверка HTTPS https://${dom}${ep} не пройдена после публикации единого оформления"
                return 1
            fi
        done
    done

    local now_iso
    now_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    tx_commit
    state_update_jq '.proxy.components.decoys = "installed" | .components.decoys = {design_version: $dv, theme: $th, brand: $br, accent: $acc, generated_at: $t, count: $cnt}' \
        --arg dv "$OMEGA_PORTAL_DESIGN_VER" --arg th "$theme" --arg br "$brand" --arg acc "$accent" --arg t "$now_iso" --argjson cnt "$dom_count"
    log_success "decoys" "Единое оформление (${brand}, тема '${theme}') опубликовано на всех ${dom_count} доменах и проверено по HTTPS."
}
