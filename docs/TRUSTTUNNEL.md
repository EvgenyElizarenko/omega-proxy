# Техническое руководство по TrustTunnel (v1.0.0-rc9)

[Назад к README (RU)](../README.md) | [Back to README (EN)](../README.en.md)

## Обзор

Модуль `modules/trusttunnel.sh` разворачивает и управляет официальным сервером **TrustTunnel** (`TrustTunnel/TrustTunnel`, `trusttunnel_endpoint` на Rust) как изолированным компонентом `Omega_Proxy`.

## Архитектура и ключевые параметры

- **Бинарник и пользователь:** `/opt/trusttunnel/bin/trusttunnel_endpoint`, системный пользователь `trusttunnel` (без login shell).
- **Служба:** `trusttunnel.service` с ограничениями systemd (`ProtectSystem=strict`, `NoNewPrivileges=true`, `ReadOnlyPaths`) и перезагрузкой без разрыва процесса через `SIGHUP` (`ExecReload`).
- **Порт и транспорты:** один выделенный внешний порт (по умолчанию `11443`, настраиваемый в `1024–65535`) одновременно для **TCP (HTTP/2 TLS 1.2+)** и **UDP (HTTP/3 QUIC)** с автоматическим fallback на HTTP/2 при блокировке UDP.
- **Firewall:** изолированный файл `/etc/nftables.d/tables/60-trusttunnel.nft` (подключается через `include "/etc/nftables.d/tables/*.nft"`).
- **TLS и домены (Вариант A):**
  - В режиме ACME DNS-01 Wildcard (`lego`): отдельный нейтральный поддомен `domains.roles.trusttunnel` и изолированная копия wildcard-сертификата в `/var/lib/trusttunnel/cert/` с автопродлением через `omega-acme-renew.timer` + `SIGHUP`.
  - В режиме ACME HTTP-01: автоматический fallback на сертификат и домен `hysteria` без изменения `Caddyfile`.
- **Egress и безопасность:** прямой IPv4-выход (`direct = {}`), `ipv6_available = false`, `allow_private_network_connections = false`, статус `404` при ошибке авторизации. Опциональная защита `client_random_auth_key` переключается в меню.
- **Подлинность релиза:** загрузка исключительно из официальных стабильных релизов `TrustTunnel/TrustTunnel` с обязательной проверкой SHA-256.

## Клиентские конфигурации и подписка Karing

- Официальный deep-link `tt://?...` (генерируется штатным бинарником `trusttunnel_endpoint --format deeplink --name Omega-TrustTunnel`) публикуется:
  - в разделе **TrustTunnel** веб-портала (с кнопкой копирования и QR-кодом);
  - внутри Clash/Mihomo YAML-подписки **Karing** (`/sub/<token>`, для legacy Base64 доступен `/sub/<token>?format=base64`).
- Полный клиентский конфиг `trusttunnel_client.toml` доступен на портале для копирования и скачивания (`/download/trusttunnel_client.toml`).
- Поддерживаемые клиенты: официальные TrustTunnel Flutter Client (Android, iOS, macOS) и TrustTunnel CLI (Linux, Windows, macOS), Karing, Shadowrocket, FreeTunnel.

## Управление и диагностика

- Меню управления: **Пункт 3 → 10** (`установка`, `статус`, `старт/стоп/рестарт`, `обновление`, `ротация`, `смена порта`, `переключение client_random_auth_key`, `переустановка`, `удаление`).
- Быстрая проверка на VPS:
```bash
sudo systemctl status trusttunnel.service --no-pager
sudo ss -tulnp | grep trusttunnel_end
sudo nft -n list chain inet omega_filter input
```
