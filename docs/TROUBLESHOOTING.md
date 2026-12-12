# Диагностика и устранение неполадок

[Назад к README (RU)](../README.ru.md) | [Back to README (EN)](../README.md)

## 1. Быстрая диагностика на сервере

Основные команды для проверки состояния инфраструктуры:

```bash
# Статус базовых служб
sudo systemctl status caddy xray omega-portal nftables fail2ban --no-pager

# Активные правила входящего трафика nftables
sudo nft -n list chain inet omega_filter input

# Слушающие порты и сокеты
sudo ss -tulnp

# Последние записи журнала установщика
sudo tail -n 80 /var/log/omega-proxy/omega-proxy.log
```

Встроенный аудит стека, сертификатов TLS и банов `Fail2ban` доступен через **Пункт 3 → 1** меню `omega-proxy.sh`.

## 2. Частые проблемы и решения

| Симптом | Вероятная причина | Как проверить и исправить |
| :--- | :--- | :--- |
| Ошибка загрузки модуля при старте (`HTTP 000` / таймаут) | Временная недоступность `raw.githubusercontent.com` или DNS на VPS | Проверьте `curl -I https://raw.githubusercontent.com`. Уже кэшированные модули работают оффлайн; для альтернативного зеркала можно задать `OMEGA_REMOTE_BASE_URL` (проверка SHA-256 сохраняется) |
| Ошибка проверки SHA-256 в `verify_script_integrity` | Локальный файл модуля был изменён вручную или повреждён | Удалите повреждённый файл из `~/omega-proxy/core/` или `modules/` и перезапустите `sudo ~/omega-proxy/omega-proxy.sh` — загрузчик восстановит эталон с GitHub |
| Не выпускается ACME-сертификат | DNS-записи ещё не обновились или неверный API-токен DNS-провайдера | Проверьте `dig +short A <domain>` и логи ACME в `/var/log/omega-proxy/omega-proxy.log`, затем повторите настройку |
| Портал не открывается после нескольких неудачных входов | IP попал в бан `Fail2ban` | Проверьте `sudo fail2ban-client status` и при необходимости разблокируйте свой IP через `sudo fail2ban-client set <jail> unbanip <IP>` |
| Нехватка RAM при сборке `caddy` / `tproxy-server` / `AmneziaWG` | Менее 2 ГБ оперативной памяти без swap | Убедитесь, что активен `/swapfile` (`swapon --show`), или пересоздайте его через Пункт 2 / Пункт 4 |
| Сбой после перезагрузки (`--resume-init`) | Не прошла одна из post-boot проверок (`ssh`, `nftables`, `fail2ban`, IPv6, `SHA256SUMS`) | Посмотрите поле `postboot_report` в `/var/lib/omega-proxy/state.json` и устраните указанный пункт |
