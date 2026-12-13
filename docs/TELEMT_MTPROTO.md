# TeleMT Standalone MTProto Proxy в Omega_Proxy (v1.0.0-rc9)

## Назначение и изоляция

Модуль `modules/telemt_mtproto.sh` разворачивает второй, полностью независимый экземпляр официального MTProto-прокси `telemt/telemt` в режиме **Fake-TLS (`ee`)** с маскировкой **Self-SNI-Steal**.

Существующий компонент **TeleMT Web Proxy** (`telemt.service` + `tproxy-server.service` + `/usr/local/bin/telemt` + `/etc/telemt/telemt.toml` + `/etc/caddy/conf.d/30-telemt.caddy`) **не изменяется**.

| Компонент | TeleMT Web Proxy (без изменений) | TeleMT MTProto (новый сервис) |
| :--- | :--- | :--- |
| Systemd-служба | `telemt.service`, `tproxy-server.service` | `telemt-mtproto.service` |
| Бинарник | `/usr/local/bin/telemt` | `/opt/telemt-mtproto/bin/telemt-mtproto` |
| Системный пользователь | `telemt:telemt`, `tproxy:tproxy` | `telemt-mtproto:telemt-mtproto` |
| Конфигурация | `/etc/telemt/telemt.toml` | `/etc/telemt-mtproto/config.toml` (`0640`) |
| Рабочий каталог / TLS-кэш | `/var/lib/telemt` | `/var/lib/telemt-mtproto` (`tlsfront/`) |
| Секреты (`secrets.json`) | `.telemt` | `.telemt_mtproto` |
| Сетевой порт | `127.0.0.1:2398` (через Caddy 443) | Выделенный TCP-порт (по умолчанию `8443/TCP`) |
| Firewall (`nftables`) | Через `20-proxy.nft` (443) | `/etc/nftables.d/tables/50-telemt-mtproto.nft` |

## Конфигурация и маскировка Self-SNI-Steal

* **Строгий Fake-TLS (`ee`):** `classic = false`, `secure = false`, `tls = true`. В `[access.users]` хранится 32-символьный hex-секрет; клиентская ссылка автоматически кодируется в формате `ee<32_hex><hex(tls_domain)>`.
* **Self-SNI-Steal на домене TeleMT Web Proxy:** `tls_domain` берётся строго из `.domains.roles.telemt` (`/etc/omega-proxy/config.json`). При неавторизованном подключении или активном зондировании трафик прозрачно перенаправляется на локальный Caddy (`mask_host = "127.0.0.1"`, `mask_port = 443`, `unknown_sni_action = "mask"`, `tls_emulation = true`).
* **Адаптация к российским сетям и ограниченным ресурсам:** `client_mss = "tspu"` (фрагментация `ServerHello`), `client_mss_bulk = "1400"` (снятие оверхеда на основном трафике), `use_middle_proxy = true`, `fast_mode = true`, `max_connections = 1024`, `ipv6 = false`.
* **Гигиена логов:** `show = []` и `server.api.enabled = false` предотвращают попадание секрета `ee` в `journald` и открытие лишних портов.

## Управление и ссылки доступа

* Сценарий установки: интерактивный запрос на установку обычного TeleMT MTProto (`[y/N]`, отказ по умолчанию) выводится **исключительно** во время установки **TeleMT Web Proxy**; при уже установленном сервисе повторный запрос не задаётся.
* Автономное меню: **Пункт 3 (Обслуживание) -> 9 (Управление TeleMT MTProto)** (ручная установка, старт/стоп/рестарт, обновление бинарника, ротация `ee`, переустановка, бэкап/восстановление и изолированное удаление сохранены).
* Веб-портал: отображается как самостоятельный вариант **TeleMT MTProto** внутри раздела **Telegram** (`tg://proxy`, `https://t.me/proxy`, QR `/api/qr/telemt-mtproto`); подписки `HAPP` и `Karing` не затрагиваются.

## Диагностика и восстановление

    systemctl status telemt-mtproto.service
    journalctl -u telemt-mtproto.service -n 50 --no-pager
    nft -n list chain inet omega_filter input

Проверка маскировки Self-SNI-Steal (должен вернуться подлинный сертификат домена TeleMT Web Proxy и ответ `HTTP 200`):

    DOMAIN="$(jq -r '.domains.roles.telemt' /etc/omega-proxy/config.json)"
    PORT="$(jq -r '.telemt_mtproto.port' /etc/omega-proxy/secrets/secrets.json)"
    IP="$(jq -r '.server_ipv4' /etc/omega-proxy/config.json)"
    curl -4 -fsSI --resolve "${DOMAIN}:${PORT}:${IP}" "https://${DOMAIN}:${PORT}/"

Восстановление из резервной копии `age` выполняется через **Пункт 3 -> 9 -> 10** или через общий менеджер бэкапов **Пункт 3 -> 6**.
