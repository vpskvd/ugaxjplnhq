# Установка на сервере

Поддерживаемые ОС: **Ubuntu 24.04 / 26.04**, **Debian 12 / 13** (x86_64 / arm64 / armv7 / 386, с правами `root` и тремя A-записями доменов на IP сервера).

## Интерактивная установка

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh)
```

Скрипт запросит три сабдомена (для каждого устанавливается отдельный случайный сайт-заглушка):
1. Основной домен (панель, подписки, Hysteria2)
2. Домен маскировки для VLESS TCP Reality (`-1`)
3. Домен маскировки для VLESS XHTTP Reality (`-2`)

## Установка в одну команду с параметрами

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh) \
  -subdomain panel.example.com \
  -reality_domain tcp.example.com \
  -xhttp_domain xhttp.example.com
```

При повторной установке поверх существующей `/etc/x-ui/x-ui.db` добавьте `-force y` (перед заменой создаётся резервная копия в `/root/x-ui-backup-...`).

## Удаление (удаляются только компоненты установщика, сторонние сайты Nginx сохраняются)

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh) -uninstall y
```


## Подписка Clash / Mihomo

Профиль из `main` проверен на Mihomo `v1.19.34`. Группы VPN, YouTube,
Discord и Telegram выбирают узел независимо. FINAL по умолчанию направляет
неизвестный трафик напрямую. Это профиль раздельной маршрутизации.
Правила игр, торрентов и локальных сетей допускают прямые подключения.

Списки правил загружаются напрямую по закреплённым URL. Основные DNS-запросы
идут по DoH через VPN, для bootstrap и DIRECT используются отдельные прямые
DoH-резолверы. Для локальных зон используется системный резолвер.
Контроллер привязан к localhost. Если клиент даёт настроить секрет API,
задайте свой секрет в клиенте. Для входящих соединений оставлен mixed-порт
7890 на localhost.

Для диагностики Discord проверьте в Connections фактическую цепочку для
голосового UDP. При выборе узла без поддержки UDP трафик, совпавший с
правилами Discord или Telegram, отклоняется. Проверка задержки узла через
HTTP не измеряет качество голосового UDP.
