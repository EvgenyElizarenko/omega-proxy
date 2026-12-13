# VLESS gRPC в Omega_Proxy (v1.0.0-rc9)

## 1. Архитектура совместной работы XHTTP и gRPC

Начиная с версии **1.0.0-rc5**, в Xray одновременно работают два независимых VLESS-транспорта на одном и том же домене (`.domains.roles.xhttp`):

| Параметр | VLESS XHTTP | VLESS gRPC |
| :--- | :--- | :--- |
| Inbound-тег в Xray | `vsXHTTPtls` | `vsGRPCtls` |
| Unix-сокет (`0660 xray:xray`) | `/run/xray/xhttp.sock` | `/run/xray/grpc.sock` |
| Домен и внешний порт | `.domains.roles.xhttp` (`443/TCP`) | `.domains.roles.xhttp` (`443/TCP`) |
| UUID и VLESS Encryption | `.xhttp.uuid` + ML-KEM-768+X25519 | Общие `.xhttp.uuid` + ML-KEM-768+X25519 |
| Идентификатор маршрута | `.xhttp.path` (25 символов CSPRNG) | `.grpc.service_name` (25 символов CSPRNG) |
| Маршрут Caddy (`10-xhttp.caddy`) | `@xhttp` (`path /<path>`) | `@grpc` (`path /<serviceName>/*` + `Content-Type: application/grpc*`) |
| Внешний TLS / HTTP | Caddy TLS 1.2/1.3 + `h2` (`h2c` к UDS) | Caddy TLS 1.2/1.3 + `h2` (`h2c` к UDS) |

Глобальный `/etc/caddy/Caddyfile`, правила `nftables`, маршрутизация Xray (`BLOCK РФ`) и существующий inbound `vsXHTTPtls` не изменяются.

## 2. Клиентские ссылки, подписки и ротация

- **Портал конфигураций:** отображается в разделе **XRAY** отдельной карточкой **VLESS gRPC** с кнопкой копирования URI и QR-кодом `/api/qr/vless-grpc`.
- **Подписка HAPP (JSON):** добавлен профиль **Omega VLESS gRPC** (`network: "grpc"`, `multiMode: false`, `alpn: ["h2"]`) с едиными правилами маршрутизации.
- **Подписка Karing (Clash/Mihomo YAML):** добавлен профиль `Omega-VLESS-gRPC` с сохранением `Omega-VLESS-XHTTP`, `Omega-Hysteria2`, NaiveProxy, Mieru и TrustTunnel (`/sub/<token>`, legacy Base64 доступен по `/sub/<token>?format=base64`).
- **Ротация ключей:** `Пункт 3 -> 3 -> 2` (или полная ротация `8`) ротирует одновременно UUID, `xhttp.path`, `grpc.service_name` и ключи ML-KEM с синхронизацией Caddy, Xray и портала.

## 3. Диагностика

    ls -la /run/xray/xhttp.sock /run/xray/grpc.sock
    /usr/local/bin/xray run -test -c /etc/xray/config.json
    /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
    systemctl status xray.service caddy.service
