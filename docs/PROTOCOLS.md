# Поддерживаемые протоколы и клиентские приложения

[Назад к README (RU)](../README.md) | [Back to README (EN)](../README.en.md)

## 1. Сводная таблица протоколов

| Протокол | Тип | Транспорт / порт | Статус при установке | Особенности |
| :--- | :--- | :--- | :--- | :--- |
| **VLESS XHTTP** | Прокси (Xray) | TCP 443 (через Caddy → `/run/xray/xhttp.sock`) | Базовый (всегда) | Шифрование `vlessenc` (ML-KEM), настраиваемый uTLS fingerprint |
| **VLESS gRPC** | Прокси (Xray) | TCP 443 (через Caddy → `/run/xray/grpc.sock`) | Базовый (всегда) | Мультиплексированный HTTP/2 gRPC транспорт за Caddy |
| **Hysteria 2** | Прокси (Xray) | UDP 443 (прямой) | Базовый (всегда) | Обфускация Salamander, высокая пропускная способность на потерях |
| **NaiveProxy** | HTTPS-прокси (Caddy) | TCP 443 (HTTP/2 `forwardproxy`) | Опциональный | `probe_resistance`, отдельный поддомен с сайтом-заглушкой |
| **AmneziaWG 3.1** | L3 VPN (DKMS) | Выделенный UDP-порт (`awg0`) | Опциональный | Обфускация заголовков (S1–S4, H1–H4, I1), MTU 1280, watchdog ядра |
| **TeleMT Web Proxy** | Прокси для Telegram | TCP 443 (Caddy → `tproxy-server` → `telemt`) | Опциональный | Ссылка `tg://webproxy`, выход через внутренний SOCKS5 Xray |
| **TeleMT MTProto** | MTProto для Telegram | Выделенный TCP-порт | Опциональный | Fake-TLS (`ee`-секрет), Self-SNI-Steal, независим от Web Proxy |
| **Mieru (`mita`)** | Мультитранспортный прокси | Выделенные диапазоны TCP/UDP | Опциональный | Режим выхода `direct` или `xray_socks5`, экспорт `mierus://` |
| **TrustTunnel** | HTTPS-туннель (Rust) | Выделенный порт TCP+UDP (`11443`) | Опциональный | HTTP/3 (QUIC) + HTTP/2 (TLS), экспорт `tt://` (вкл. подписку Karing) и `.toml` |

## 2. Совместимые клиенты и форматы выдачи на портале

После завершения Пункта 2 все активные конфигурации публикуются на защищённом портале `https://<portal-domain>/`:

- **HAPP:** единая JSON-подписка `/sub/happ/<token>` (VLESS XHTTP, VLESS gRPC, Hysteria 2, NaiveProxy при включении).
- **Karing:** Clash/Mihomo YAML-подписка `/sub/<token>` (все активные узлы стека: VLESS XHTTP, VLESS gRPC, Hysteria 2, NaiveProxy, Mieru TCP/UDP и TrustTunnel; legacy Base64 доступен по `/sub/<token>?format=base64`).
- **AmneziaVPN / AmneziaWG:** экспорт в форматах `vpn://` и `.conf` (с очисткой и валидацией параметра `I1`).
- **Telegram:** прямые ссылки `tg://webproxy` (для TeleMT Web Proxy) и `tg://proxy` (для TeleMT MTProto).

## 3. Подробные руководства по отдельным компонентам

- [Техническое руководство по Mieru](MIERU.md)
- [Техническое руководство по TeleMT MTProto](TELEMT_MTPROTO.md)
- [Техническое руководство по TrustTunnel](TRUSTTUNNEL.md)
- [Динамический загрузчик модулей](LOADER.md)
