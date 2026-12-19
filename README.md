## Install

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh)
```

## Update

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh) -update y
```

После обновления заново загрузите подписку в клиенте. Скрипт обновляет штатные шаблоны без перезаписи базы 3x-ui. Собственные правила JSON сохраняются. Если шаблон Clash изменён вручную, новая версия сохраняется рядом с ним в `clash.yaml.tpl.dist`.

## Подписки

- VLESS REALITY работает через XHTTP и TCP на порту 443. Для XHTTP оба формата задают пул из трёх соединений и сохраняют явные настройки пользователя.
- В Clash группы VPN, YouTube и Telegram выбираются вручную. Российские ресурсы, игры и торренты из списков идут напрямую. Для проверки внешнего адреса `ipify.org` идёт через VPN.
- В JSON каждый профиль использует свой узел. Cloudflare и Google DNS идут через него, Яндекс DNS работает напрямую. Для локальных имён используется системный DNS.
- В обоих форматах заблокирован UDP/443. Это затрагивает QUIC и любые другие приложения, использующие этот порт по UDP.

## Delete

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh) -uninstall y
```
