# Установка на сервере

Поддерживаемые ОС: **Ubuntu 24.04 / 26.04**, **Debian 12 / 13** (x86_64 / arm64 / armv7 / 386, с правами `root` и двумя A-записями доменов на IP сервера).

## Интерактивная установка

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/v1.1.1/install.sh)
```

Скрипт запросит два домена:
1. Основной домен (для панели, подписок, XHTTP, gRPC и Hysteria2)
2. Отдельный домен для маскировки VLESS TCP Reality

## Установка в одну команду с параметрами

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/v1.1.1/install.sh) \
  -subdomain sub1.example.com \
  -reality_domain sub2.example.com
```

При повторной установке поверх существующей `/etc/x-ui/x-ui.db` добавьте `-force y` (перед заменой создаётся резервная копия в `/root/x-ui-backup-...`).

## Удаление (удаляются только компоненты установщика, сторонние сайты Nginx сохраняются)

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/v1.1.1/install.sh) -uninstall y
```
