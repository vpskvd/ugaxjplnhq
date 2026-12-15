## Install

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh)
```

The installer detects the server's country once and names all three inbounds
with its flag and country. For example, a server in Sweden gets
`🇸🇪 Sweden-1` (VLESS TCP), `🇸🇪 Sweden-2` (VLESS XHTTP) and
`🇸🇪 Sweden-3` (Hysteria 2). Hysteria 2 uses UDP 443 and the existing
TCP Reality domain's TLS certificate. Allow UDP 443 in the provider firewall.

## Update

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/v1.2.6/install.sh) -github_ref v1.2.6 -update y
```

The first upgrade adds Hysteria 2 to existing VLESS subscriptions. If the
matching Hysteria 2 inbound already exists, the installer updates its name
and keeps its client assignments and credentials. Refresh the subscription
in your client after upgrading.

## Delete

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vpskvd/ugaxjplnhq/main/install.sh) -uninstall y
```
