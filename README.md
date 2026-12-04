## Интерактивная установка

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh)
```

## Установка в одну команду с параметрами

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh) \
  -subdomain panel.example.com \
  -reality_domain tcp.example.com \
  -xhttp_domain xhttp.example.com
```

## Удаление (удаляются только компоненты установщика, сторонние сайты Nginx сохраняются)

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh) -uninstall y
```
