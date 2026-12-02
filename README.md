# Установка на сервере

Поддерживаемые ОС: **Ubuntu 24.04 / 26.04**, **Debian 12 / 13** (x86_64 / arm64 / armv7 / 386, с правами `root` и тремя A-записями доменов на IP сервера).

## Интерактивная установка

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/v1.2.3/install.sh)
```

Скрипт запросит три сабдомена (для каждого устанавливается отдельный случайный сайт-заглушка):
1. Основной домен (панель, подписки, Hysteria2)
2. Домен маскировки для VLESS TCP Reality (`-1`)
3. Домен маскировки для VLESS XHTTP Reality (`-2`)

## Установка в одну команду с параметрами

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/v1.2.3/install.sh) \
  -subdomain panel.example.com \
  -reality_domain tcp.example.com \
  -xhttp_domain xhttp.example.com
```

При повторной установке поверх существующей `/etc/x-ui/x-ui.db` добавьте `-force y` (перед заменой создаётся резервная копия в `/root/x-ui-backup-...`).

## Удаление (удаляются только компоненты установщика, сторонние сайты Nginx сохраняются)

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/v1.2.3/install.sh) -uninstall y
```
