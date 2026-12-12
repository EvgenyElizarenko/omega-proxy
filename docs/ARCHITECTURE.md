# Архитектура и сетевая схема Omega_Proxy

[Назад к README (RU)](../README.md) | [Back to README (EN)](../README.en.md)

## 1. Общая схема потоков трафика

```text
Internet (IPv4)
 ├── TCP 80 / 443 ──► Caddy (custom build with klzgrad/forwardproxy)
 │                     ├── XHTTP path       ──► /run/xray/xhttp.sock ──► Xray-core
 │                     ├── gRPC serviceName ──► /run/xray/grpc.sock  ──► Xray-core
 │                     ├── NaiveProxy host  ──► forwardproxy (HTTP/2 + probe_resistance)
 │                     ├── TeleMT Web host  ──► tproxy-server (127.0.0.1) ──► TeleMT ──► Xray SOCKS5
 │                     ├── Portal host      ──► omega-portal (127.0.0.1)
 │                     └── Decoy hosts      ──► static Zensical sites (/var/www/omega/*)
 ├── UDP 443      ──► Xray-core (Hysteria 2 + Salamander)
 ├── UDP <awg>    ──► AmneziaWG 3.1 (awg0, DKMS, MTU 1280, nftables NAT/MSS)   [опционально]
 ├── TCP/UDP <m>  ──► Mieru (mita.service, DIRECT или Xray SOCKS5)              [опционально]
 ├── TCP <mt>     ──► TeleMT MTProto (Fake-TLS ee, Self-SNI-Steal)              [опционально]
 ├── TCP/UDP <tt> ──► TrustTunnel (HTTP/3 QUIC + HTTP/2 TLS, direct IPv4)       [опционально]
 └── TCP <ssh>    ──► OpenSSH (динамический rate-limit + Fail2ban)
```

## 2. Порты и правила `nftables`

Политика `inet omega_filter`: `input drop`, `forward drop`, `output accept`, IPv6 заблокирован на уровне ядра и `meta nfproto ipv6 drop`.

| Файл правил | Назначение |
| :--- | :--- |
| `/etc/nftables.conf` | Базовая таблица `inet omega_filter`, `lo`, `established/related`, ICMP rate-limit, подключения `include` |
| `/etc/nftables.d/10-ssh.nft` | Нестандартный SSH-порт с динамическим `@ssh_ratelimit` |
| `/etc/nftables.d/20-proxy.nft` | Базовые порты прокси (`80/tcp`, `443/tcp`, `443/udp`) |
| `/etc/nftables.d/tables/00-keep.nft` | Базовая заглушка каталога модульных таблиц |
| `/etc/nftables.d/tables/30-amneziawg.nft` | Правила входа, форвардинга, NAT и MSS clamping для `awg0` |
| `/etc/nftables.d/tables/40-mieru.nft` | Изолированные диапазоны/порты TCP и UDP для `mita` |
| `/etc/nftables.d/tables/50-telemt-mtproto.nft` | Изолированный TCP-порт для `telemt-mtproto` |
| `/etc/nftables.d/tables/60-trusttunnel.nft` | Изолированный порт TCP+UDP для `trusttunnel` |

## 3. Структура каталогов на VPS

| Путь | Назначение | Права |
| :--- | :--- | :--- |
| `/home/<admin>/omega-proxy/` | Установщик `omega-proxy.sh`, динамически загруженные `core/*.sh`, `modules/*.sh` и `SHA256SUMS` | `root:<admin>`, `0750`/`0640` |
| `/etc/omega-proxy/config.json` | Конфигурация доменов, ACME, IPv4 и включённых протоколов | `root:root`, `0640` |
| `/etc/omega-proxy/secrets/` | `secrets.json`, `dns-api.env` (чувствительные ключи и пароли) | `root:root`, `0700`/`0600` |
| `/etc/omega-proxy/keys/` | Ключевая пара `age` (`backup.age.key`, `backup.age.pub`) | `root:root`, `0700`/`0600` |
| `/etc/omega-proxy/portal/` | Конфигурация и артефакты портала `omega-portal` | `root:root` |
| `/var/lib/omega-proxy/state.json` | Состояние этапов инициализации и установленных компонентов | `root:<admin>`, `0640` |
| `/var/backups/omega-proxy/` | Зашифрованные снимки `age` и их контрольные суммы | `root:root`, `0700` |
| `/var/log/omega-proxy/omega-proxy.log` | Единый журнал операций с настроенным `logrotate` | `root:root` |

## 4. Основные systemd-службы

- `caddy.service` — TLS-терминация, HTTP/2-фронтенд, NaiveProxy, проксирование в сокеты Xray и локальные бэкенды.
- `xray.service` — VLESS XHTTP, VLESS gRPC, Hysteria 2, локальный SOCKS5-выход, маршрутизация и таймер автообновления geo-баз.
- `omega-portal.service` — локальный веб-портал авторизации, выдачи подписок HAPP/Karing и клиентских конфигов.
- `nftables.service` и `fail2ban.service` — сетевой периметр и защита от брутфорса SSH/портала.
- Опциональные: `awg-quick@awg0.service`, `telemt.service`, `tproxy-server.service`, `mita.service`, `telemt-mtproto.service`, `trusttunnel.service`.
