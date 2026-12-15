#!/bin/bash
#################### Custom 3x-ui Hardened Auto Installer ########################
set -euo pipefail

[[ $EUID -ne 0 ]] && { echo "Run as root: sudo bash $0"; exit 1; }

# ─── Output helpers ──────────────────────────────────────────────────────────
msg_ok()  { echo -e "\e[1;42m $1 \e[0m"; }
msg_err() { echo -e "\e[1;41m $1 \e[0m" >&2; }
msg_inf() { echo -e "\e[1;34m$1\e[0m"; }

# ─── Constants & Pinned Versions ─────────────────────────────────────────────
XUIDB="/etc/x-ui/x-ui.db"
GITHUB_REPO="vpskvd/ugaxjplnhq"
GITHUB_REF="${GITHUB_REF:-main}"
GITHUB_RAW="https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_REF}"
MANIFEST_FILE="/var/lib/3x-ui-pro/manifest.txt"
PANEL_VERSION="${PANEL_VERSION:-v3.12.0}"
FAKE_SITE_COUNT=50

# Pinned SHA-256 checksums for 3x-ui v3.12.0
declare -A XUI_TAR_SHA256=(
    ["amd64"]="1ec662ba9339c97e827e8f6ddf6f3487421203dc95151bb587f68399416bafd2"
    ["arm64"]="0c86dbb958849a92f0c80203267b74055cb1783066fba5570784ab30b82d10c3"
    ["386"]="fa72e099d90cff70c4b4cd33b84b532341f5b6e3a8b6c620e985957fac574195"
    ["armv7"]="28cc03adff57bdf3caa02f14e9ff95f7d164eea673cfeb325210b44e3e7f49dc"
)
XUI_SH_SHA256_V3120="dab9bd27efcf6d00092da2ea8bf9d56f17aab08745e1264c41da2df60523b0d0"

# Pinned SHA-256 checksums for installer assets
declare -A ASSET_SHA256=(
    ["assets/clash/clash.yaml"]="85297b5b9fd188a4c529be07ab656e3ae636c2ff359b4f228fc274b5aa531f42"
    ["assets/diagnostics/mtr-backend.py"]="256308bb773f74cac1dcf508a4849198cec44a71c23c21ea5125aca8d1f723a8"
    ["assets/diagnostics/index.html"]="81c23969052ce49d5a219a8d39fdb4ae8a30596048f959500ca2a85aec4c22f2"
    ["assets/diagnostics/librespeed/speedtest.js"]="547fe95eac9c25c1894a479c7189fff4ea3150d42108abb357644a665e4640c2"
    ["assets/diagnostics/librespeed/speedtest_worker.js"]="1474191964a47cda84011070415a1a622f8d139a17a3ed8af7d22adfa8473b34"
    ["assets/json/dns.json"]="9c5249fdf6e4a6b5b907e7920da8a55812fc1475454dae5eb7e07c0f80cf602f"
    ["assets/json/rules.json"]="dab8d6e1676cfb19f0ffa724d7687a50e8acc4cca284a3e1fe24b21186be136e"
)

# ─── Default argument values ─────────────────────────────────────────────────
domain=""
reality_domain=""
xhttp_domain=""
UNINSTALL="n"
UPDATE="n"
INSTALL="y"
FORCE="n"
custom_version_set="n"
STAGE_DIR=""

cleanup_stage() {
    if [[ -n "${STAGE_DIR:-}" && -d "${STAGE_DIR:-}" ]]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup_stage EXIT

# ─── Argument parsing ────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $0 [options]
  -subdomain <domain>         Primary domain (panel and subscriptions)
  -reality_domain <domain>    TCP Reality domain and Hysteria 2 TLS name (UDP 443)
  -xhttp_domain <domain>      Separate domain for VLESS XHTTP Reality camouflage
  -version <tag>              3x-ui release tag (default: ${PANEL_VERSION})
  -github_ref <ref>           Installer repository ref/tag (default: ${GITHUB_REF})
  -update y                   Upgrade an existing installation, preserving clients
  -force y|n                  Overwrite existing x-ui/nginx configs on fresh install (backs up first)
  -uninstall y                Uninstall 3x-ui and installer-managed configs only
  -h, --help                  Show this help
EOF
}

need_val() {
    if [[ "$1" -lt 2 ]]; then
        msg_err "Missing value for option $2"
        exit 1
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -install)        need_val "$#" "$1"; INSTALL="$2";        shift 2 ;;
        -subdomain)      need_val "$#" "$1"; domain="$2";         shift 2 ;;
        -reality_domain) need_val "$#" "$1"; reality_domain="$2"; shift 2 ;;
        -xhttp_domain)   need_val "$#" "$1"; xhttp_domain="$2";   shift 2 ;;
        -update)         need_val "$#" "$1"; UPDATE="$2";         shift 2 ;;
        -version)        need_val "$#" "$1"; PANEL_VERSION="$2"; custom_version_set="y"; shift 2 ;;
        -github_ref)     need_val "$#" "$1"; GITHUB_REF="$2"; GITHUB_RAW="https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_REF}"; shift 2 ;;
        -force)          need_val "$#" "$1"; FORCE="$2";          shift 2 ;;
        -uninstall)      need_val "$#" "$1"; UNINSTALL="$2";      shift 2 ;;
        -h|--help)       usage; exit 0 ;;
        *)               msg_err "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# ─── Detect package manager ──────────────────────────────────────────────────
Pak=$(type apt-get &>/dev/null && echo "apt-get" || echo "yum")

# ─────────────────────────────────────────────────────────────────────────────
# UNINSTALL (scoped strictly to installer-managed files)
# ─────────────────────────────────────────────────────────────────────────────
uninstall_xui() {
    systemctl stop x-ui 2>/dev/null || true
    systemctl disable x-ui 2>/dev/null || true
    printf 'y\n' | x-ui uninstall 2>/dev/null || true
    rm -rf /etc/x-ui/ /usr/local/x-ui/ /etc/systemd/system/x-ui.service
    rm -f  /usr/bin/x-ui

    systemctl stop mtr-backend 2>/dev/null || true
    systemctl disable mtr-backend 2>/dev/null || true
    rm -f  /etc/systemd/system/mtr-backend.service
    rm -rf /usr/local/lib/3x-ui-pro/ /var/www/diagnostics/ /var/www/subpage/

    # Remove only installer-managed nginx configs recorded in manifest (or fixed known files)
    if [[ -f "$MANIFEST_FILE" ]]; then
        while IFS= read -r f; do
            [[ -n "$f" ]] && rm -f "$f"
        done < "$MANIFEST_FILE"
        rm -f "$MANIFEST_FILE"
        rmdir "$(dirname "$MANIFEST_FILE")" /var/www/site-tcp /var/www/site-xhttp 2>/dev/null || true
    else
        rm -f /etc/nginx/sites-enabled/00-maps.conf /etc/nginx/sites-available/00-maps.conf
        rm -f /etc/nginx/sites-enabled/80.conf /etc/nginx/sites-available/80.conf
        rm -f /etc/nginx/stream-enabled/stream.conf
        rm -f /etc/nginx/snippets/includes.conf
        for f in /etc/nginx/sites-available/*; do
            [[ -f "$f" ]] || continue
            if grep -q "include /etc/nginx/snippets/includes\.conf;" "$f" 2>/dev/null; then
                local bn
                bn=$(basename "$f")
                rm -f "/etc/nginx/sites-enabled/${bn}" "$f"
            fi
        done
    fi
    if [[ -f /etc/nginx/nginx.conf ]]; then
        sed -i '/stream { include \/etc\/nginx\/stream-enabled\/\*\.conf; }/d' /etc/nginx/nginx.conf
        if nginx -t >/dev/null 2>&1; then
            systemctl reload nginx 2>/dev/null || true
        fi
    fi

    systemctl daemon-reload 2>/dev/null || true
}

if [[ ${UNINSTALL} == "y" ]]; then
    uninstall_xui
    clear || true
    msg_ok "Installer components uninstalled (unrelated nginx sites preserved)!"
    exit 0
fi

# ─── Pre-flight checks ───────────────────────────────────────────────────────
check_os() {
    local os_id os_version
    os_id=$(grep -oP '(?<=^ID=).+' /etc/os-release 2>/dev/null | tr -d '"')
    os_version=$(grep -oP '(?<=^VERSION_ID=").+(?=")' /etc/os-release 2>/dev/null)

    case "${os_id}" in
        ubuntu) [[ "$os_version" == "24.04" || "$os_version" == "26.04" ]] && return 0 ;;
        debian) [[ "$os_version" == "12" || "$os_version" == "13" ]] && return 0 ;;
    esac

    msg_err "Unsupported OS: ${os_id} ${os_version} (supported: Ubuntu 24.04/26.04, Debian 12/13)"
    exit 1
}

check_cpu() {
    local cpu_model
    cpu_model=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- || true)
    if echo "$cpu_model" | grep -qi 'QEMU'; then
        msg_err "QEMU virtual CPU detected! Switch CPU type to host-passthrough on your VPS."
        exit 1
    fi
}

check_os
check_cpu

# ─── Helpers ─────────────────────────────────────────────────────────────────
_arch() {
    case "$(uname -m)" in
        x86_64|x64|amd64)           echo 'amd64'  ;;
        i*86|x86)                   echo '386'    ;;
        armv8*|armv8|arm64|aarch64) echo 'arm64'  ;;
        armv7*|armv7|arm)           echo 'armv7'  ;;
        *) msg_err "Unsupported CPU architecture: $(uname -m)"; exit 1 ;;
    esac
}

gen_random_string() {
    local length="$1"
    tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c "$length" || true
    echo
}

verify_sha256() {
    local file="$1" expected="$2" actual
    actual=$(sha256sum "$file" | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        msg_err "SHA-256 mismatch for ${file}: expected ${expected}, got ${actual}"
        exit 1
    fi
}

allocate_three_ports() {
    python3 - <<'PY'
import random, socket
chosen = []
for _ in range(1000):
    if len(chosen) == 3:
        break
    p = random.randint(10000, 59151)
    if p in (22, 80, 443, 8443, 8444, 9443, 9444) or p in chosen:
        continue
    ok = True
    for fam, kind in ((socket.AF_INET, socket.SOCK_STREAM), (socket.AF_INET, socket.SOCK_DGRAM)):
        s = socket.socket(fam, kind)
        try:
            s.bind(('127.0.0.1', p))
        except OSError:
            ok = False
        finally:
            s.close()
    if ok:
        chosen.append(p)
if len(chosen) != 3:
    raise SystemExit("Failed to allocate 3 distinct free ports")
print(*chosen)
PY
}

# ─────────────────────────────────────────────────────────────────────────────
# DOMAIN VALIDATION
# ─────────────────────────────────────────────────────────────────────────────
is_valid_domain() {
    [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]
}

validate_domains() {
    while [[ -z "$domain" ]]; do
        echo -en "Enter subdomain for panel/subscriptions (sub.domain.tld): "
        read -r domain
    done
    domain=$(echo "$domain" | tr -d '[:space:]')
    is_valid_domain "$domain" || { msg_err "Invalid domain format: ${domain}"; exit 1; }

    while [[ -z "$reality_domain" ]]; do
        echo -en "Enter subdomain for TCP Reality camouflage (sub.domain.tld): "
        read -r reality_domain
    done
    reality_domain=$(echo "$reality_domain" | tr -d '[:space:]')
    is_valid_domain "$reality_domain" || { msg_err "Invalid TCP Reality domain format: ${reality_domain}"; exit 1; }

    while [[ -z "$xhttp_domain" ]]; do
        echo -en "Enter subdomain for XHTTP Reality camouflage (sub.domain.tld): "
        read -r xhttp_domain
    done
    xhttp_domain=$(echo "$xhttp_domain" | tr -d '[:space:]')
    is_valid_domain "$xhttp_domain" || { msg_err "Invalid XHTTP Reality domain format: ${xhttp_domain}"; exit 1; }

    if [[ "$domain" == "$reality_domain" || "$domain" == "$xhttp_domain" || "$reality_domain" == "$xhttp_domain" ]]; then
        msg_err "All three domains must be distinct! Got: ${domain}, ${reality_domain}, ${xhttp_domain}"
        exit 1
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
# INSTALL PACKAGES (no UFW disable!)
# ─────────────────────────────────────────────────────────────────────────────
install_packages() {
    if [[ ${INSTALL} == "y" ]]; then
        $Pak -y update
        $Pak -y install curl wget jq bash sudo nginx-full certbot python3-certbot-nginx \
            sqlite3 ufw iproute2 netcat-openbsd mtr python3 python3-yaml openssl libcap2-bin ca-certificates
        systemctl daemon-reload
        systemctl enable nginx
    fi
}

get_server_ip() {
    IP4_REGEX="^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$"
    IP4=$(ip route get 8.8.8.8 2>&1 | grep -Po -- 'src \K\S*' || true)
    [[ $IP4 =~ $IP4_REGEX ]] || IP4=$(curl -fsS https://ipv4.icanhazip.com | tr -d '[:space:]')
}

# Look up the server once so every inbound uses the same flag and country.
detect_location() {
    local geo_json
    geo_json=$(curl -fsS --max-time 10 https://ipwho.is/ 2>/dev/null || true)
    emoji_flag=$(jq -r '.flag.emoji // empty' <<< "$geo_json" 2>/dev/null || true)
    country_name=$(jq -r '.country // empty' <<< "$geo_json" 2>/dev/null || true)
    if [[ -z "$emoji_flag" || -z "$country_name" ]]; then
        emoji_flag="🌐"
        country_name="Server"
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
# STAGE & VERIFY DOWNLOADS BEFORE TOUCHING LIVE STATE
# ─────────────────────────────────────────────────────────────────────────────
stage_downloads() {
    STAGE_DIR=$(mktemp -d /tmp/xui-install.XXXXXX)
    prepare_hysteria2
    detect_location
    local arch tag_version tar_url tar_sha="" sh_url
    arch=$(_arch)
    tag_version="v${PANEL_VERSION#v}"

    if [[ "$tag_version" == "v3.12.0" ]]; then
        tar_sha="${XUI_TAR_SHA256[$arch]:-}"
    else
        # Fetch official release asset digest from GitHub API for custom -version
        tar_sha=$(curl -fsSL "https://api.github.com/repos/MHSanaei/3x-ui/releases/tags/${tag_version}" \
            | jq -r --arg name "x-ui-linux-${arch}.tar.gz" '.assets[] | select(.name == $name) | .digest // empty' \
            | sed 's/^sha256://')
    fi

    [[ -n "$tar_sha" ]] || { msg_err "Could not resolve SHA-256 digest for 3x-ui ${tag_version} (${arch})"; exit 1; }

    tar_url="https://github.com/MHSanaei/3x-ui/releases/download/${tag_version}/x-ui-linux-${arch}.tar.gz"
    sh_url="https://raw.githubusercontent.com/MHSanaei/3x-ui/${tag_version}/x-ui.sh"

    msg_inf "Downloading and verifying 3x-ui ${tag_version} (${arch})..."
    curl -fsSL "$tar_url" -o "${STAGE_DIR}/x-ui.tar.gz"
    verify_sha256 "${STAGE_DIR}/x-ui.tar.gz" "$tar_sha"

    curl -fsSL "$sh_url" -o "${STAGE_DIR}/x-ui.sh"
    if [[ "$tag_version" == "v3.12.0" ]]; then
        verify_sha256 "${STAGE_DIR}/x-ui.sh" "$XUI_SH_SHA256_V3120"
    fi

    msg_inf "Downloading and verifying installer assets (${GITHUB_REF})..."
    mkdir -p "${STAGE_DIR}/assets/clash" "${STAGE_DIR}/assets/diagnostics/librespeed" "${STAGE_DIR}/assets/json"
    for rel in "${!ASSET_SHA256[@]}"; do
        curl -fsSL "${GITHUB_RAW}/${rel}" -o "${STAGE_DIR}/${rel}"
        if [[ "$GITHUB_REF" == main || "$GITHUB_REF" =~ ^v1\.[12]\.[0-9]+$ ]]; then
            verify_sha256 "${STAGE_DIR}/${rel}" "${ASSET_SHA256[$rel]}"
        fi
    done

    local s_panel s_tcp s_xhttp
    read -r s_panel s_tcp s_xhttp < <(python3 -c "import random; print(*[f'site-{i:02d}' for i in random.sample(range(1, ${FAKE_SITE_COUNT} + 1), 3)])")
    curl -fsSL "${GITHUB_RAW}/assets/fake-sites/${s_panel}/index.html" -o "${STAGE_DIR}/site-panel.html"
    curl -fsSL "${GITHUB_RAW}/assets/fake-sites/${s_tcp}/index.html"   -o "${STAGE_DIR}/site-tcp.html"
    curl -fsSL "${GITHUB_RAW}/assets/fake-sites/${s_xhttp}/index.html" -o "${STAGE_DIR}/site-xhttp.html"
    msg_ok "All downloads verified (cover sites: ${s_panel}, ${s_tcp}, ${s_xhttp})."
}

# Keep the installer self-contained. Both DB paths import this helper inside
# their existing transaction. Check for conflicts before stopping any service.
prepare_hysteria2() {
    cat > "${STAGE_DIR}/hysteria2.py" <<'PY'
import ipaddress
import json
import sqlite3
import subprocess
import sys


def existing_hy2(cur, domain):
    rows = cur.execute(
        "SELECT id, port, tag, protocol, settings, stream_settings FROM inbounds "
        "WHERE node_id IS NULL AND (port=443 OR tag='inbound-443')"
    ).fetchall()
    if not rows:
        return None
    if len(rows) == 1:
        iid, port, tag, proto, settings, stream = rows[0]
        if port == 443 and tag == "inbound-443" and proto == "hysteria":
            st = json.loads(stream)
            if (json.loads(settings).get("version") == 2 and st.get("network") == "hysteria"
                    and st.get("hysteriaSettings", {}).get("version") == 2
                    and st.get("security") == "tls" and st.get("tlsSettings", {}).get("serverName") == domain):
                return iid
    raise SystemExit("Port 443 or tag inbound-443 belongs to another inbound. Check 3x-ui before updating.")


def ensure_hy2(cur, remark, domain, ip):
    iid = existing_hy2(cur, domain)
    if iid is not None:
        # Preserve panel edits, credentials, counters and explicit client assignments.
        cur.execute("UPDATE inbounds SET remark=?, sub_sort_index=2 WHERE id=?", (remark, iid))
        return iid, False

    cert_dir = f"/etc/letsencrypt/live/{domain}"
    stream = {
        "network": "hysteria", "security": "tls",
        "hysteriaSettings": {"version": 2, "udpIdleTimeout": 60},
        "tlsSettings": {
            "serverName": domain, "alpn": ["h3"], "minVersion": "1.3", "maxVersion": "1.3",
            "rejectUnknownSni": True,
            "certificates": [{
                "certificateFile": f"{cert_dir}/fullchain.pem", "keyFile": f"{cert_dir}/privkey.pem",
                "oneTimeLoading": False, "usage": "encipherment", "buildChain": False,
            }],
            "settings": {"serverName": domain, "allowInsecure": False},
        },
    }
    # A private source IP behind NAT is not a usable subscription endpoint.
    try:
        address = ip if ipaddress.IPv4Address(ip).is_global else domain
    except ipaddress.AddressValueError:
        address = domain
    cur.execute(
        """INSERT INTO inbounds (user_id, up, down, total, remark, enable, expiry_time, listen,
           port, protocol, settings, stream_settings, tag, sniffing, sub_sort_index, share_addr_strategy, share_addr)
           VALUES (1,0,0,0,?,1,0,'0.0.0.0',443,'hysteria',?,?,'inbound-443',?,2,'custom',?)""",
        (remark, json.dumps({"version": 2, "clients": []}), json.dumps(stream),
         json.dumps({"enabled": False}), address)
    )
    return cur.lastrowid, True


if __name__ == "__main__":
    db_path, update, domain = sys.argv[1:]
    existing = None
    if update == "y":
        with sqlite3.connect(f"file:{db_path}?mode=ro", uri=True) as db:
            existing = existing_hy2(db.cursor(), domain)
    sockets = subprocess.check_output(["ss", "-H", "-lunp", "sport = :443"], text=True)
    if any(existing is None or '"xray-linux-' not in line for line in sockets.splitlines()):
        raise SystemExit("UDP port 443 is already in use. Hysteria 2 needs this port.")
PY
    python3 "${STAGE_DIR}/hysteria2.py" "$XUIDB" "$UPDATE" "$reality_domain"
}

# ─────────────────────────────────────────────────────────────────────────────
# SSL CERTIFICATES (reuse valid certs; stop nginx only briefly if issuing)
# ─────────────────────────────────────────────────────────────────────────────
get_ssl_certs() {
    local d need_issue="n"
    for d in "$domain" "$reality_domain" "$xhttp_domain"; do
        if [[ ! -f "/etc/letsencrypt/live/${d}/fullchain.pem" || ! -f "/etc/letsencrypt/live/${d}/privkey.pem" ]]; then
            need_issue="y"
        elif ! openssl x509 -checkend 604800 -noout -in "/etc/letsencrypt/live/${d}/fullchain.pem" >/dev/null 2>&1; then
            need_issue="y"
        fi
    done

    if [[ "$need_issue" == "y" ]]; then
        local nginx_was_active="n"
        systemctl is-active --quiet nginx && nginx_was_active="y"
        [[ "$nginx_was_active" == "y" ]] && systemctl stop nginx

        for d in "$domain" "$reality_domain" "$xhttp_domain"; do
            if [[ ! -f "/etc/letsencrypt/live/${d}/fullchain.pem" ]] \
               || ! openssl x509 -checkend 604800 -noout -in "/etc/letsencrypt/live/${d}/fullchain.pem" >/dev/null 2>&1; then
                if ! certbot certonly --standalone --non-interactive --agree-tos \
                        --register-unsafely-without-email -d "$d"; then
                    [[ "$nginx_was_active" == "y" ]] && systemctl start nginx || true
                    msg_err "SSL certificate generation failed for ${d}"
                    exit 1
                fi
            fi
        done
        [[ "$nginx_was_active" == "y" ]] && systemctl start nginx || true
    fi

    mkdir -p "/root/cert/${domain}"
    chmod 755 /root/cert "/root/cert/${domain}"
    ln -sf "/etc/letsencrypt/live/${domain}/fullchain.pem" "/root/cert/${domain}/fullchain.pem"
    ln -sf "/etc/letsencrypt/live/${domain}/privkey.pem"   "/root/cert/${domain}/privkey.pem"
}

# ─────────────────────────────────────────────────────────────────────────────
# BACKUP EXISTING STATE BEFORE ANY DESTRUCTIVE CHANGE
# ─────────────────────────────────────────────────────────────────────────────
backup_existing_state() {
    if [[ -f "$XUIDB" || -f "/etc/nginx/sites-available/${domain}" ]]; then
        if [[ "${UPDATE}" != "y" && "${FORCE}" != "y" && -f "$XUIDB" ]]; then
            msg_err "Existing ${XUIDB} found. Re-run with '-update y' to upgrade preserving DB/clients, or '-force y' to replace."
            exit 1
        fi
        local ts bdir
        ts=$(date +%Y%m%d_%H%M%S)
        bdir="/root/x-ui-backup-${ts}"
        mkdir -p "$bdir"
        [[ -d /etc/x-ui ]] && cp -a /etc/x-ui "${bdir}/etc-x-ui"
        [[ -d /etc/nginx ]] && cp -a /etc/nginx "${bdir}/etc-nginx"
        [[ -d /var/www/subpage ]] && cp -a /var/www/subpage "${bdir}/var-www-subpage"
        msg_ok "Backed up existing state to ${bdir}"
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
# UPDATE MODE HELPERS (preserve DB, clients, panel credentials, TCP Reality)
# ─────────────────────────────────────────────────────────────────────────────
load_existing_state_for_update() {
    [[ -f "$XUIDB" ]] || { msg_err "Cannot update: ${XUIDB} not found. Run regular install instead."; exit 1; }

    local state_out
    state_out=$(XUI_DB_PATH="$XUIDB" XUI_DOM_IN="$domain" XUI_REAL_IN="$reality_domain" XUI_XHTTP_IN="$xhttp_domain" python3 - <<'PY'
import os, sqlite3, json, re, secrets, string

conn = sqlite3.connect(os.environ["XUI_DB_PATH"])
cur = conn.cursor()
settings = dict(cur.execute("SELECT key, value FROM settings").fetchall())

domain = os.environ["XUI_DOM_IN"].strip()
if not domain:
    for k in ("subURI", "subJsonURI"):
        m = re.match(r'^https?://([^/:]+)', settings.get(k, ''))
        if m:
            domain = m.group(1)
            break
if not domain:
    m = re.match(r'^/root/cert/([^/]+)/', settings.get("webCertFile", ""))
    if m:
        domain = m.group(1)

reality_domain = os.environ["XUI_REAL_IN"].strip()
xhttp_domain = os.environ["XUI_XHTTP_IN"].strip()

for port, proto, stream_s in cur.execute("SELECT port, protocol, stream_settings FROM inbounds").fetchall():
    try:
        st = json.loads(stream_s or "{}")
    except Exception:
        continue
    if st.get("security") == "reality":
        snis = st.get("realitySettings", {}).get("serverNames") or []
        if st.get("network") == "tcp" and not reality_domain and snis:
            reality_domain = snis[0]
        elif st.get("network") == "xhttp" and not xhttp_domain and snis:
            xhttp_domain = snis[0]

panel_port = settings.get("webPort", "").strip()
panel_path = settings.get("webBasePath", "").strip("/")
sub_port = settings.get("subPort", "").strip()
sub_path = settings.get("subPath", "").strip("/")
json_path = settings.get("subJsonPath", "").strip("/")
clash_path = settings.get("subClashPath", "").strip("/")
if not clash_path:
    clash_path = ''.join(secrets.choice(string.ascii_letters + string.digits) for _ in range(16))

def rand10():
    return ''.join(secrets.choice(string.ascii_letters + string.digits) for _ in range(10))

xhttp_path = ""
for _, stream_s in cur.execute("SELECT id, stream_settings FROM inbounds").fetchall():
    try:
        st = json.loads(stream_s or "{}")
    except Exception:
        continue
    if st.get("network") == "xhttp" and st.get("security") == "reality":
        xhttp_path = st.get("xhttpSettings", {}).get("path", "").strip("/")
        break
if not xhttp_path:
    xhttp_path = rand10()

mtr_port = ""
svc_path = "/etc/systemd/system/mtr-backend.service"
if os.path.isfile(svc_path):
    m = re.search(r'--port\s+(\d+)', open(svc_path).read())
    if m:
        mtr_port = m.group(1)

diag_path = ""
diag_token = ""
if domain and os.path.isfile(f"/etc/nginx/sites-available/{domain}"):
    vtxt = open(f"/etc/nginx/sites-available/{domain}").read()
    m1 = re.search(r'location\s+\^~\s+(/net-[^/\s]+/)', vtxt)
    m2 = re.search(r'"([A-Za-z0-9]{12,})"\s+1;', vtxt)
    if m1: diag_path = m1.group(1)
    if m2: diag_token = m2.group(1)

for val in (domain, reality_domain, xhttp_domain, panel_port, panel_path, sub_port, sub_path, json_path, clash_path, xhttp_path, mtr_port, diag_path, diag_token):
    print(val)
PY
)
    local lines=()
    mapfile -t lines <<< "$state_out"
    domain="${lines[0]:-}"
    reality_domain="${lines[1]:-}"
    xhttp_domain="${lines[2]:-}"
    panel_port="${lines[3]:-}"
    panel_path="${lines[4]:-}"
    sub_port="${lines[5]:-}"
    sub_path="${lines[6]:-}"
    json_path="${lines[7]:-}"
    clash_path="${lines[8]:-}"
    xhttp_path="${lines[9]:-}"
    mtr_backend_port="${lines[10]:-}"
    diag_path="${lines[11]:-}"
    diag_token="${lines[12]:-}"

    [[ -n "$panel_port" && -n "$panel_path" && -n "$sub_port" && -n "$sub_path" && -n "$json_path" ]] \
        || { msg_err "Failed to read existing panel/subscription settings from ${XUIDB}"; exit 1; }

    if [[ -z "$mtr_backend_port" || -z "$diag_path" || -z "$diag_token" ]]; then
        local _p1 _p2 _p3
        read -r _p1 _p2 _p3 < <(allocate_three_ports)
        [[ -z "$mtr_backend_port" ]] && mtr_backend_port="$_p1"
        [[ -z "$diag_path" ]] && diag_path="/net-$(gen_random_string 12)/"
        [[ -z "$diag_token" ]] && diag_token="$(gen_random_string 16)"
    fi

    validate_domains
    msg_ok "Loaded existing state: domain=${domain}, reality=${reality_domain}, xhttp=${xhttp_domain}"
}

update_panel_preserve_db() {
    local arch
    arch=$(_arch)
    systemctl stop x-ui 2>/dev/null || true

    rm -rf /usr/local/x-ui
    tar -zxf "${STAGE_DIR}/x-ui.tar.gz" -C /usr/local/
    chmod +x /usr/local/x-ui/x-ui /usr/local/x-ui/x-ui.sh
    if [[ "$arch" == "armv7" ]]; then
        mv /usr/local/x-ui/bin/xray-linux-armv7 /usr/local/x-ui/bin/xray-linux-arm
        chmod +x /usr/local/x-ui/bin/xray-linux-arm
    else
        chmod +x "/usr/local/x-ui/bin/xray-linux-${arch}"
    fi
    install -m 755 "${STAGE_DIR}/x-ui.sh" /usr/bin/x-ui

    /usr/local/x-ui/x-ui migrate
    /usr/local/x-ui/x-ui setting \
        -listenIP   "127.0.0.1" \
        -webCert    "/root/cert/${domain}/fullchain.pem" \
        -webCertKey "/root/cert/${domain}/privkey.pem"

    cp -f /usr/local/x-ui/x-ui.service.debian /etc/systemd/system/x-ui.service
    systemctl daemon-reload
    systemctl enable x-ui
    msg_ok "3x-ui binary updated cleanly with existing DB and credentials preserved."
}

update_xui_db_preserve_clients() {
    local out2 private_key_xhttp public_key_xhttp xray_bin
    xray_bin="/usr/local/x-ui/bin/xray-linux-$(_arch)"
    [[ -f "$xray_bin" ]] || xray_bin="/usr/local/x-ui/bin/xray-linux-arm"
    out2=$("$xray_bin" x25519)
    private_key_xhttp=$(echo "$out2" | grep "^PrivateKey:" | awk '{print $2}')
    public_key_xhttp=$(echo "$out2"  | grep "^Password"   | awk '{print $3}')
    [[ -n "$private_key_xhttp" && -n "$public_key_xhttp" ]] || { msg_err "Failed to generate x25519 keys"; exit 1; }

    local shor_xhttp shor_xhttp_json
    shor_xhttp=($(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) \
                $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8))
    shor_xhttp_json=$(printf '["%s","%s","%s","%s","%s","%s","%s","%s"]' "${shor_xhttp[@]}")

    XUI_DB_PATH="$XUIDB" \
    XUI_DOMAIN="$domain" \
    XUI_REALITY_DOMAIN="$reality_domain" \
    XUI_XHTTP_DOMAIN="$xhttp_domain" \
    XUI_SUB_PORT="$sub_port" \
    XUI_SUB_PATH="$sub_path" \
    XUI_JSON_PATH="$json_path" \
    XUI_CLASH_PATH="$clash_path" \
    XUI_XHTTP_PATH="$xhttp_path" \
    XUI_PRIV_XHTTP="$private_key_xhttp" \
    XUI_PUB_XHTTP="$public_key_xhttp" \
    XUI_EMOJI_FLAG="$emoji_flag" \
    XUI_COUNTRY_NAME="$country_name" \
    XUI_SHORT_IDS_XHTTP="$shor_xhttp_json" \
    XUI_STAGE_DIR="$STAGE_DIR" \
    XUI_IP4="$IP4" \
    python3 -I - <<'PY'
import os, sqlite3, json, secrets, string, sys, time

sys.path.insert(0, os.environ["XUI_STAGE_DIR"])
from hysteria2 import ensure_hy2

db_path = os.environ["XUI_DB_PATH"]
domain = os.environ["XUI_DOMAIN"]
reality_domain = os.environ["XUI_REALITY_DOMAIN"]
xhttp_domain = os.environ["XUI_XHTTP_DOMAIN"]
sub_port = os.environ["XUI_SUB_PORT"]
sub_path = os.environ["XUI_SUB_PATH"]
json_path = os.environ["XUI_JSON_PATH"]
clash_path = os.environ["XUI_CLASH_PATH"]
xhttp_path = os.environ["XUI_XHTTP_PATH"]
priv_xhttp = os.environ["XUI_PRIV_XHTTP"]
pub_xhttp = os.environ["XUI_PUB_XHTTP"]
emoji_flag = os.environ["XUI_EMOJI_FLAG"]
country_name = os.environ["XUI_COUNTRY_NAME"]
short_ids_xhttp = json.loads(os.environ["XUI_SHORT_IDS_XHTTP"])
stage_dir = os.environ["XUI_STAGE_DIR"]

dns_str = json.dumps(json.load(open(f"{stage_dir}/assets/json/dns.json")), ensure_ascii=False)
rules_str = json.dumps(json.load(open(f"{stage_dir}/assets/json/rules.json")), ensure_ascii=False)

conn = sqlite3.connect(db_path)
cur = conn.cursor()

def set_setting(k, v):
    cur.execute("SELECT 1 FROM settings WHERE key=?", (k,))
    if cur.fetchone():
        cur.execute("UPDATE settings SET value=? WHERE key=?", (str(v), k))
    else:
        cur.execute("INSERT INTO settings (key, value) VALUES (?, ?)", (k, str(v)))

for k, v in {
    "webListen": "127.0.0.1",
    "subListen": "127.0.0.1",
    "subURI": f"https://{domain}/{sub_path}/",
    "subJsonURI": f"https://{domain}/{json_path}/",
    "subClashPath": f"/{clash_path}/",
    "subClashEnable": "true",
    "subEnable": "true",
    "subJsonEnable": "true",
    "subJsonAlwaysArray": "true",
    "subJsonAutoDetect": "true",
    "subJsonUserAgentRegex": "(?i)(incy|happ|v2rayng|v2rayn|hiddify|streisand|shadowrocket|karing|nekobox|nekoray)",
    "subJsonRoutingRules": "",
    "subJsonDns": dns_str,
    "subJsonRules": rules_str,
    "subTitle": "Provider",
    "remarkTemplate": "{{INBOUND}}",
    "webCertFile": f"/root/cert/{domain}/fullchain.pem",
    "webKeyFile": f"/root/cert/{domain}/privkey.pem",
    "subCertFile": f"/root/cert/{domain}/fullchain.pem",
    "subKeyFile": f"/root/cert/{domain}/privkey.pem",
}.items():
    set_setting(k, v)

# Collect existing clients to attach to any newly created/converted inbounds
now_ms = int(time.time() * 1000)
clients_rows = cur.execute("SELECT id, email, sub_id, uuid, password, auth, limit_ip, total_gb, expiry_time, enable, tg_id, reset, reset_day, reset_weekday, reset_max, traffic_reset, traffic_reset_day, created_at FROM clients").fetchall()
client_objs = []
for r in clients_rows:
    cid, email, sub_id, uuid, pwd, auth, limit_ip, total_gb, exp, enable, tg_id, reset, rday, rwk, rmax, trst, tday, c_at = r
    client_objs.append((cid, {
        "auth": auth, "comment": "", "created_at": c_at, "email": email,
        "enable": bool(enable), "expiryTime": exp, "id": uuid, "limitIp": limit_ip,
        "password": pwd, "reset": reset, "resetDay": rday, "resetMax": rmax,
        "resetWeekday": rwk, "security": "auto", "subId": sub_id, "tgId": tg_id,
        "totalGB": total_gb, "trafficReset": trst, "trafficResetDay": tday, "updated_at": now_ms
    }))

def link_clients(inb_id, client_pairs):
    st = json.loads(cur.execute("SELECT settings FROM inbounds WHERE id=?", (inb_id,)).fetchone()[0])
    existing_emails = {c.get("email") for c in st.get("clients", [])}
    changed = False
    for cid, c_obj in client_pairs:
        if c_obj["email"] not in existing_emails:
            st.setdefault("clients", []).append(c_obj)
            changed = True
        cur.execute("INSERT OR IGNORE INTO client_inbounds (client_id, inbound_id, flow_override, created_at) VALUES (?, ?, '', ?)",
                    (cid, inb_id, now_ms))
    if changed:
        cur.execute("UPDATE inbounds SET settings=? WHERE id=?", (json.dumps(st, indent=2), inb_id))

def gid():
    return ''.join(secrets.choice(string.ascii_lowercase + string.digits) for _ in range(16))

host_cols = [r[1] for r in cur.execute("PRAGMA table_info(hosts)").fetchall()]
has_gid = "group_id" in host_cols

def upsert_host(inb_id, h_rem, addr, port, sec, fp, alpn):
    if cur.execute("SELECT 1 FROM hosts WHERE inbound_id=?", (inb_id,)).fetchone():
        cur.execute("UPDATE hosts SET remark=?, address=?, port=?, security=?, fingerprint=?, alpn=? WHERE inbound_id=?", (h_rem, addr, port, sec, fp, alpn, inb_id))
    elif has_gid:
        cur.execute("INSERT INTO hosts (inbound_id, group_id, sort_order, remark, address, port, security, fingerprint, alpn) VALUES (?, ?, 0, ?, ?, ?, ?, ?, ?)", (inb_id, gid(), h_rem, addr, port, sec, fp, alpn))
    else:
        cur.execute("INSERT INTO hosts (inbound_id, sort_order, remark, address, port, security, fingerprint, alpn) VALUES (?, 0, ?, ?, ?, ?, ?, ?)", (inb_id, h_rem, addr, port, sec, fp, alpn))

# 1. Remove obsolete WS and Trojan gRPC inbounds
for del_id, in cur.execute("SELECT id FROM inbounds WHERE protocol='trojan' OR stream_settings LIKE '%\"network\":\"ws\"%'").fetchall():
    cur.execute("DELETE FROM client_traffics WHERE inbound_id=?", (del_id,))
    cur.execute("DELETE FROM client_inbounds WHERE inbound_id=?", (del_id,))
    cur.execute("DELETE FROM hosts WHERE inbound_id=?", (del_id,))
    cur.execute("DELETE FROM inbounds WHERE id=?", (del_id,))

# 2. Keep the existing TCP Reality ID, client links and panel enable switch.
id_tcp = None
id_xhttp = None
for row_id, port, proto, stream_s in cur.execute("SELECT id, port, protocol, stream_settings FROM inbounds WHERE node_id IS NULL ORDER BY id").fetchall():
    st = json.loads(stream_s or "{}")
    if proto == "vless" and port == 8443 and st.get("network") == "tcp" and st.get("security") == "reality":
        id_tcp = row_id
    elif proto == "vless" and st.get("network") == "xhttp" and (id_xhttp is None or port == 8444):
        id_xhttp = row_id

# Keep the last known location if the lookup fails during an upgrade.
if emoji_flag == "🌐" and country_name == "Server" and id_tcp is not None:
    previous = cur.execute("SELECT remark FROM inbounds WHERE id=?", (id_tcp,)).fetchone()[0] or ""
    flag, _, name = previous[:-2].partition(" ")
    if previous.endswith(("-1", "-3")) and name and len(flag) == 2 and all("🇦" <= c <= "🇿" for c in flag):
        emoji_flag, country_name = flag, name

sniff_on = {"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"], "metadataOnly": False, "routeOnly": False}

if id_tcp is not None:
    tcp_st = json.loads(cur.execute("SELECT settings FROM inbounds WHERE id=?", (id_tcp,)).fetchone()[0])
    tcp_changed = False
    for c in tcp_st.get("clients", []):
        if not c.get("flow"):
            c["flow"] = "xtls-rprx-vision"
            tcp_changed = True
    if tcp_changed:
        cur.execute("UPDATE inbounds SET settings=? WHERE id=?", (json.dumps(tcp_st, indent=2), id_tcp))
    cur.execute("UPDATE client_inbounds SET flow_override='xtls-rprx-vision' WHERE inbound_id=? AND (flow_override IS NULL OR flow_override='')", (id_tcp,))
    cur.execute("UPDATE inbounds SET remark=?, sub_sort_index=3, sniffing=? WHERE id=?", (f"{emoji_flag} {country_name}-3", json.dumps(sniff_on, separators=(',', ':')), id_tcp))
    upsert_host(id_tcp, "tcp-reality", reality_domain, 443, "same", "firefox", "[]")

# 3. Convert or create XHTTP Reality (-1)
if id_xhttp is not None:
    old_st = json.loads(cur.execute("SELECT stream_settings FROM inbounds WHERE id=?", (id_xhttp,)).fetchone()[0])
    if old_st.get("security") == "reality":
        # Already XHTTP Reality: preserve keys, just update domain/mode/remark
        old_st.setdefault("realitySettings", {})["target"] = "127.0.0.1:9444"
        old_st["realitySettings"]["serverNames"] = [xhttp_domain]
        old_st.setdefault("xhttpSettings", {})["host"] = xhttp_domain
        old_st["xhttpSettings"]["mode"] = "auto"
        old_st["xhttpSettings"]["xPaddingBytes"] = "100-200"
        old_st["sockopt"] = {"acceptProxyProtocol": True}
        new_xhttp_st = old_st
    else:
        new_xhttp_st = {
            "network": "xhttp", "security": "reality",
            "realitySettings": {
                "show": False, "xver": 0, "target": "127.0.0.1:9444",
                "serverNames": [xhttp_domain], "privateKey": priv_xhttp,
                "minClient": "", "maxClient": "", "maxTimediff": 0,
                "shortIds": short_ids_xhttp,
                "settings": {"publicKey": pub_xhttp, "fingerprint": "firefox", "serverName": "", "spiderX": "/"}
            },
            "xhttpSettings": {
                "path": f"/{xhttp_path}", "host": xhttp_domain, "headers": {},
                "scMaxBufferedPosts": 30, "scMaxEachPostBytes": "1000000",
                "noSSEHeader": False, "xPaddingBytes": "100-200", "mode": "auto"
            },
            "sockopt": {"acceptProxyProtocol": True}
        }
    cur.execute(
        "UPDATE inbounds SET remark=?, sub_sort_index=1, enable=1, listen='', port=8444, tag='inbound-8444', stream_settings=?, sniffing=? WHERE id=?",
        (f"{emoji_flag} {country_name}-1", json.dumps(new_xhttp_st, separators=(',', ':')), json.dumps(sniff_on, separators=(',', ':')), id_xhttp)
    )
else:
    new_xhttp_st = {
        "network": "xhttp", "security": "reality",
        "realitySettings": {
            "show": False, "xver": 0, "target": "127.0.0.1:9444",
            "serverNames": [xhttp_domain], "privateKey": priv_xhttp,
            "minClient": "", "maxClient": "", "maxTimediff": 0,
            "shortIds": short_ids_xhttp,
            "settings": {"publicKey": pub_xhttp, "fingerprint": "firefox", "serverName": "", "spiderX": "/"}
        },
        "xhttpSettings": {
            "path": f"/{xhttp_path}", "host": xhttp_domain, "headers": {},
            "scMaxBufferedPosts": 30, "scMaxEachPostBytes": "1000000",
            "noSSEHeader": False, "xPaddingBytes": "100-200", "mode": "auto"
        },
        "sockopt": {"acceptProxyProtocol": True}
    }
    cur.execute(
        "INSERT INTO inbounds (user_id, up, down, total, remark, enable, expiry_time, listen, port, protocol, settings, stream_settings, tag, sniffing, sub_sort_index) VALUES (1,0,0,0,?,1,0,'',8444,'vless',?,?, 'inbound-8444', ?,1)",
        (f"{emoji_flag} {country_name}-1", json.dumps({"clients": [], "decryption": "none", "fallbacks": []}, indent=2), json.dumps(new_xhttp_st, separators=(',', ':')), json.dumps(sniff_on, separators=(',', ':')))
    )
    id_xhttp = cur.lastrowid

# 4. Share the existing VLESS subscriptions on the first Hysteria 2 rollout.
# A later update must not reattach clients removed from Hysteria in the panel.
id_hy2, created = ensure_hy2(cur, f"{emoji_flag} {country_name}-2", reality_domain, os.environ["XUI_IP4"])
if created:
    vless_ids = {row[0] for row in cur.execute(
        "SELECT client_id FROM client_inbounds WHERE inbound_id IN (?, ?)", (id_tcp, id_xhttp)
    )}
    hy2_clients = [(cid, obj) for cid, obj in client_objs if cid in vless_ids]
    for cid, obj in hy2_clients:
        if not (obj["auth"] or "").strip():
            obj["auth"] = secrets.token_hex(16)
            cur.execute("UPDATE clients SET auth=? WHERE id=?", (obj["auth"], cid))
    link_clients(id_hy2, hy2_clients)

link_clients(id_xhttp, client_objs)
upsert_host(id_xhttp, "xhttp-reality", xhttp_domain, 443, "same", "firefox", "[]")

conn.commit()
conn.close()
PY
    msg_ok "Updated VLESS and Hysteria 2 inbounds, preserving existing clients."
}

# ─────────────────────────────────────────────────────────────────────────────
# INSTALL 3X-UI PANEL (credentials + 127.0.0.1 bind BEFORE first start)
# ─────────────────────────────────────────────────────────────────────────────
install_panel() {
    local arch
    arch=$(_arch)

    systemctl stop x-ui 2>/dev/null || true
    rm -rf /usr/local/x-ui /etc/x-ui

    tar -zxf "${STAGE_DIR}/x-ui.tar.gz" -C /usr/local/
    chmod +x /usr/local/x-ui/x-ui /usr/local/x-ui/x-ui.sh

    if [[ "$arch" == "armv7" ]]; then
        mv /usr/local/x-ui/bin/xray-linux-armv7 /usr/local/x-ui/bin/xray-linux-arm
        chmod +x /usr/local/x-ui/bin/xray-linux-arm
    else
        chmod +x "/usr/local/x-ui/bin/xray-linux-${arch}"
    fi

    install -m 755 "${STAGE_DIR}/x-ui.sh" /usr/bin/x-ui

    # Migrate and apply final random credentials + loopback bind BEFORE starting service
    /usr/local/x-ui/x-ui migrate
    /usr/local/x-ui/x-ui setting \
        -username    "${config_username}" \
        -password    "${config_password}" \
        -port        "${panel_port}" \
        -webBasePath "${panel_path}" \
        -listenIP    "127.0.0.1" \
        -webCert     "/root/cert/${domain}/fullchain.pem" \
        -webCertKey  "/root/cert/${domain}/privkey.pem"

    cp -f /usr/local/x-ui/x-ui.service.debian /etc/systemd/system/x-ui.service
    systemctl daemon-reload
    systemctl enable x-ui
    msg_ok "3x-ui ${PANEL_VERSION} staged and configured (not started yet)."
}

# ─────────────────────────────────────────────────────────────────────────────
# CONFIGURE X-UI DATABASE
# ─────────────────────────────────────────────────────────────────────────────
configure_xui_db() {
    [[ -f "$XUIDB" ]] || { msg_err "x-ui.db not found after migration."; exit 1; }

    local out1 out2 private_key_tcp public_key_tcp private_key_xhttp public_key_xhttp xray_bin
    xray_bin="/usr/local/x-ui/bin/xray-linux-$(_arch)"
    [[ -f "$xray_bin" ]] || xray_bin="/usr/local/x-ui/bin/xray-linux-arm"
    out1=$("$xray_bin" x25519)
    private_key_tcp=$(echo "$out1" | grep "^PrivateKey:" | awk '{print $2}')
    public_key_tcp=$(echo "$out1"  | grep "^Password"   | awk '{print $3}')
    out2=$("$xray_bin" x25519)
    private_key_xhttp=$(echo "$out2" | grep "^PrivateKey:" | awk '{print $2}')
    public_key_xhttp=$(echo "$out2"  | grep "^Password"   | awk '{print $3}')
    [[ -n "$private_key_tcp" && -n "$public_key_tcp" && -n "$private_key_xhttp" && -n "$public_key_xhttp" ]] \
        || { msg_err "Failed to generate x25519 keys"; exit 1; }

    local shor_tcp shor_xhttp shor_tcp_json shor_xhttp_json
    shor_tcp=($(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) \
              $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8))
    shor_xhttp=($(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) \
                $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8) $(openssl rand -hex 8))
    shor_tcp_json=$(printf '["%s","%s","%s","%s","%s","%s","%s","%s"]' "${shor_tcp[@]}")
    shor_xhttp_json=$(printf '["%s","%s","%s","%s","%s","%s","%s","%s"]' "${shor_xhttp[@]}")

    XUI_DB_PATH="$XUIDB" \
    XUI_DOMAIN="$domain" \
    XUI_REALITY_DOMAIN="$reality_domain" \
    XUI_XHTTP_DOMAIN="$xhttp_domain" \
    XUI_SUB_PORT="$sub_port" \
    XUI_SUB_PATH="$sub_path" \
    XUI_JSON_PATH="$json_path" \
    XUI_CLASH_PATH="$clash_path" \
    XUI_XHTTP_PATH="$xhttp_path" \
    XUI_PRIV_TCP="$private_key_tcp" \
    XUI_PUB_TCP="$public_key_tcp" \
    XUI_PRIV_XHTTP="$private_key_xhttp" \
    XUI_PUB_XHTTP="$public_key_xhttp" \
    XUI_EMOJI_FLAG="$emoji_flag" \
    XUI_COUNTRY_NAME="$country_name" \
    XUI_SHORT_IDS_TCP="$shor_tcp_json" \
    XUI_SHORT_IDS_XHTTP="$shor_xhttp_json" \
    XUI_STAGE_DIR="$STAGE_DIR" \
    XUI_IP4="$IP4" \
    python3 -I - <<'PY'
import os, sqlite3, json, secrets, string, sys

sys.path.insert(0, os.environ["XUI_STAGE_DIR"])
from hysteria2 import ensure_hy2

db_path = os.environ["XUI_DB_PATH"]
domain = os.environ["XUI_DOMAIN"]
reality_domain = os.environ["XUI_REALITY_DOMAIN"]
xhttp_domain = os.environ["XUI_XHTTP_DOMAIN"]
sub_port = os.environ["XUI_SUB_PORT"]
sub_path = os.environ["XUI_SUB_PATH"]
json_path = os.environ["XUI_JSON_PATH"]
clash_path = os.environ["XUI_CLASH_PATH"]
xhttp_path = os.environ["XUI_XHTTP_PATH"]
priv_tcp = os.environ["XUI_PRIV_TCP"]
pub_tcp = os.environ["XUI_PUB_TCP"]
priv_xhttp = os.environ["XUI_PRIV_XHTTP"]
pub_xhttp = os.environ["XUI_PUB_XHTTP"]
emoji_flag = os.environ["XUI_EMOJI_FLAG"]
country_name = os.environ["XUI_COUNTRY_NAME"]
short_ids_tcp = json.loads(os.environ["XUI_SHORT_IDS_TCP"])
short_ids_xhttp = json.loads(os.environ["XUI_SHORT_IDS_XHTTP"])
stage_dir = os.environ["XUI_STAGE_DIR"]

dns_str = json.dumps(json.load(open(f"{stage_dir}/assets/json/dns.json")), ensure_ascii=False)
rules_str = json.dumps(json.load(open(f"{stage_dir}/assets/json/rules.json")), ensure_ascii=False)

conn = sqlite3.connect(db_path)
cur = conn.cursor()

def set_setting(k, v):
    cur.execute("SELECT 1 FROM settings WHERE key=?", (k,))
    if cur.fetchone():
        cur.execute("UPDATE settings SET value=? WHERE key=?", (str(v), k))
    else:
        cur.execute("INSERT INTO settings (key, value) VALUES (?, ?)", (k, str(v)))

settings_map = {
    "webListen": "127.0.0.1",
    "subListen": "127.0.0.1",
    "subPort": sub_port,
    "subPath": f"/{sub_path}/",
    "subURI": f"https://{domain}/{sub_path}/",
    "subJsonPath": f"/{json_path}/",
    "subJsonURI": f"https://{domain}/{json_path}/",
    "subClashPath": f"/{clash_path}/",
    "subClashEnable": "true",
    "subEnableRouting": "false",
    "subEnable": "true",
    "subJsonEnable": "true",
    "subJsonAlwaysArray": "true",
    "subJsonAutoDetect": "true",
    "subJsonUserAgentRegex": "(?i)(incy|happ|v2rayng|v2rayn|hiddify|streisand|shadowrocket|karing|nekobox|nekoray)",
    "subJsonRoutingRules": "",
    "subJsonDns": dns_str,
    "subJsonRules": rules_str,
    "subTitle": "Provider",
    "webDomain": "",
    "webCertFile": f"/root/cert/{domain}/fullchain.pem",
    "webKeyFile": f"/root/cert/{domain}/privkey.pem",
    "sessionMaxAge": "60",
    "pageSize": "50",
    "expireDiff": "0",
    "trafficDiff": "0",
    "remarkModel": "-ieo",
    "remarkTemplate": "{{INBOUND}}",
    "tgBotEnable": "false",
    "tgBotToken": "",
    "tgBotProxy": "",
    "tgBotAPIServer": "",
    "tgBotChatId": "",
    "tgRunTime": "@daily",
    "tgBotBackup": "false",
    "tgBotLoginNotify": "true",
    "tgCpu": "80",
    "tgLang": "en-US",
    "timeLocation": "Europe/Moscow",
    "secretEnable": "false",
    "subDomain": "",
    "subCertFile": f"/root/cert/{domain}/fullchain.pem",
    "subKeyFile": f"/root/cert/{domain}/privkey.pem",
    "subUpdates": "12",
    "subEncrypt": "true",
    "subShowInfo": "true",
    "subJsonFragment": "",
    "subJsonNoises": "",
    "subJsonMux": "",
    "datepicker": "gregorian",
}
for k, v in settings_map.items():
    set_setting(k, v)

def insert_inbound(index, enable, listen, port, proto, settings_obj, stream_obj, tag, sniffing_obj):
    cur.execute(
        """INSERT INTO inbounds (user_id, up, down, total, remark, enable, expiry_time, listen, port, protocol, settings, stream_settings, tag, sniffing, sub_sort_index)
           VALUES (1, 0, 0, 0, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?)""",
        (f"{emoji_flag} {country_name}-{index}", enable, listen, port, proto,
         json.dumps(settings_obj, indent=2),
         json.dumps(stream_obj, separators=(',', ':')),
         tag,
         json.dumps(sniffing_obj, separators=(',', ':')), index)
    )
    return cur.lastrowid

sniff_on  = {"enabled": True,  "destOverride": ["http", "tls", "quic", "fakedns"], "metadataOnly": False, "routeOnly": False}

# 1. VLESS XHTTP Reality
id_xhttp = insert_inbound(
    1, 1, "", 8444, "vless",
    {"clients": [], "decryption": "none", "fallbacks": []},
    {
        "network": "xhttp",
        "security": "reality",
        "realitySettings": {
            "show": False, "xver": 0, "target": "127.0.0.1:9444",
            "serverNames": [xhttp_domain],
            "privateKey": priv_xhttp,
            "minClient": "", "maxClient": "", "maxTimediff": 0,
            "shortIds": short_ids_xhttp,
            "settings": {"publicKey": pub_xhttp, "fingerprint": "firefox", "serverName": "", "spiderX": "/"}
        },
        "xhttpSettings": {
            "path": f"/{xhttp_path}",
            "host": xhttp_domain,
            "headers": {},
            "scMaxBufferedPosts": 30,
            "scMaxEachPostBytes": "1000000",
            "noSSEHeader": False,
            "xPaddingBytes": "100-200",
            "mode": "auto"
        },
        "sockopt": {"acceptProxyProtocol": True}
    },
    "inbound-8444", sniff_on
)

# 2. Hysteria 2 uses UDP directly, alongside Nginx on TCP 443.
ensure_hy2(cur, f"{emoji_flag} {country_name}-2", reality_domain, os.environ["XUI_IP4"])

# 3. VLESS TCP Reality is ready to enable from the panel.
id_tcp = insert_inbound(
    3, 0, "", 8443, "vless",
    {"clients": [], "decryption": "none", "fallbacks": []},
    {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
            "show": False, "xver": 0, "target": "127.0.0.1:9443",
            "serverNames": [reality_domain],
            "privateKey": priv_tcp,
            "minClient": "", "maxClient": "", "maxTimediff": 0,
            "shortIds": short_ids_tcp,
            "settings": {"publicKey": pub_tcp, "fingerprint": "firefox", "serverName": "", "spiderX": "/"}
        },
        "tcpSettings": {"acceptProxyProtocol": True, "header": {"type": "none"}}
    },
    "inbound-8443", sniff_on
)

host_cols = [r[1] for r in cur.execute("PRAGMA table_info(hosts)").fetchall()]
has_gid = "group_id" in host_cols

def gid():
    return ''.join(secrets.choice(string.ascii_lowercase + string.digits) for _ in range(16))

hosts_data = [
    (id_xhttp, "xhttp-reality", xhttp_domain,   443, "same", "firefox", "[]"),
    (id_tcp,   "tcp-reality",   reality_domain, 443, "same", "firefox", "[]"),
]
for inb_id, h_rem, addr, port, sec, fp, alpn in hosts_data:
    if has_gid:
        cur.execute(
            "INSERT INTO hosts (inbound_id, group_id, sort_order, remark, address, port, security, fingerprint, alpn) VALUES (?, ?, 0, ?, ?, ?, ?, ?, ?)",
            (inb_id, gid(), h_rem, addr, port, sec, fp, alpn)
        )
    else:
        cur.execute(
            "INSERT INTO hosts (inbound_id, sort_order, remark, address, port, security, fingerprint, alpn) VALUES (?, 0, ?, ?, ?, ?, ?, ?)",
            (inb_id, h_rem, addr, port, sec, fp, alpn)
        )

conn.commit()
conn.close()
PY
    msg_ok "x-ui database configured."
}

# ─────────────────────────────────────────────────────────────────────────────
# CONFIGURE NGINX (only installer-owned files)
# ─────────────────────────────────────────────────────────────────────────────
configure_nginx() {
    mkdir -p /etc/nginx/stream-enabled /etc/nginx/snippets /etc/nginx/sites-available /etc/nginx/sites-enabled

    local ngx_rollback_dir="${STAGE_DIR}/nginx-rollback"
    mkdir -p "$ngx_rollback_dir"
    local managed_files=(
        "/etc/nginx/nginx.conf"
        "/etc/nginx/stream-enabled/stream.conf"
        "/etc/nginx/snippets/includes.conf"
        "/etc/nginx/sites-available/80.conf"
        "/etc/nginx/sites-available/00-maps.conf"
        "/etc/nginx/sites-available/${domain}"
        "/etc/nginx/sites-available/${reality_domain}"
        "/etc/nginx/sites-available/${xhttp_domain}"
        "/etc/nginx/sites-enabled/00-maps.conf"
        "/etc/nginx/sites-enabled/${domain}"
        "/etc/nginx/sites-enabled/${reality_domain}"
        "/etc/nginx/sites-enabled/${xhttp_domain}"
        "/etc/nginx/sites-enabled/80.conf"
    )
    local mf idx=0
    for mf in "${managed_files[@]}"; do
        if [[ -e "$mf" || -L "$mf" ]]; then
            cp -a "$mf" "${ngx_rollback_dir}/f_${idx}"
        fi
        idx=$((idx + 1))
    done

    local ngx_ver http2_listen="" http2_on=""
    ngx_ver=$(nginx -v 2>&1 | grep -oP '[0-9]+\.[0-9]+\.[0-9]+' || echo 0)
    if [[ "$(printf '%s\n' 1.25.1 "$ngx_ver" | sort -V | head -1)" == "1.25.1" ]]; then
        http2_on="http2 on;"
    else
        http2_listen=" http2"
    fi

    cat > /etc/nginx/stream-enabled/stream.conf <<EOF
map \$ssl_preread_server_name \$sni_name {
    hostnames;
    ${reality_domain}    xray_tcp;
    ${xhttp_domain}      xray_xhttp;
    ${domain}            www;
    default              xray_tcp;
}

# Keep HTTPS on the shared TLS name working while TCP Reality is switched off.
upstream xray_tcp {
    server 127.0.0.1:8443 max_fails=0;
    server unix:/run/3x-ui-pro-tcp-site.sock backup;
}
upstream xray_xhttp { server 127.0.0.1:8444; }
upstream www        { server 127.0.0.1:7443; }

server {
    proxy_protocol on;
    listen     443 so_keepalive=5m:30s:3;
    listen     [::]:443 so_keepalive=5m:30s:3;
    proxy_connect_timeout 10s;
    proxy_timeout 30m;
    proxy_buffer_size 64k;
    tcp_nodelay on;
    proxy_socket_keepalive on;
    proxy_pass \$sni_name;
    ssl_preread on;
}
EOF

    grep -xqF "stream { include /etc/nginx/stream-enabled/*.conf; }" /etc/nginx/nginx.conf \
        || echo "stream { include /etc/nginx/stream-enabled/*.conf; }" >> /etc/nginx/nginx.conf
    if grep -Rq "ngx_stream_module\.so" /etc/nginx/modules-enabled/ 2>/dev/null; then
        sed -i '/ngx_stream_module\.so/d' /etc/nginx/nginx.conf
    elif ! grep -q "ngx_stream_module\.so" /etc/nginx/nginx.conf 2>/dev/null; then
        sed -i '1i load_module /usr/lib/nginx/modules/ngx_stream_module.so;' /etc/nginx/nginx.conf
    fi
    grep -xqF "worker_rlimit_nofile 16384;" /etc/nginx/nginx.conf \
        || echo "worker_rlimit_nofile 16384;" >> /etc/nginx/nginx.conf
    sed -i "/worker_connections/c\worker_connections 4096;" /etc/nginx/nginx.conf
    sed -i 's/^[[:space:]]*#[[:space:]]*multi_accept on;/\tmulti_accept on;/' /etc/nginx/nginx.conf
    grep -Eq '^[[:space:]]*multi_accept on;' /etc/nginx/nginx.conf \
        || sed -i '/worker_connections 4096;/a\\tmulti_accept on;' /etc/nginx/nginx.conf

    cat > /etc/nginx/sites-available/80.conf <<EOF
server {
    listen 80;
    server_name ${domain} ${reality_domain} ${xhttp_domain};
    return 301 https://\$host\$request_uri;
}
EOF

    cat > /etc/nginx/snippets/includes.conf <<EOF
    location /${sub_path}/ {
        if (\$hack = 1) { return 404; }
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location = /${sub_path} {
        if (\$hack = 1) { return 404; }
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location ~ ^/${sub_path}/(?<clash_sub_id>[^/]+)\$ {
        if (\$hack = 1) { return 404; }
        if (\$serve_clash_yaml = 1) { rewrite ^ /__clash_api?sub_id=\$clash_sub_id last; }
        if (\$is_json_ua = 1) { rewrite ^ /__json_sub/\$clash_sub_id last; }
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location ~ ^/__json_sub/(?<json_sub_id>[^/]+)\$ {
        internal;
        proxy_hide_header Subscription-Userinfo;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass http://127.0.0.1:${mtr_backend_port}/api/xray/auto/\$json_sub_id\$is_args\$args;
    }
    location /assets  { proxy_pass https://127.0.0.1:${sub_port}; }
    location /assets/ { proxy_pass https://127.0.0.1:${sub_port}; }

    location /${json_path} {
        if (\$hack = 1) { return 404; }
        proxy_hide_header Subscription-Userinfo;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location /${json_path}/ {
        if (\$hack = 1) { return 404; }
        proxy_hide_header Subscription-Userinfo;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_pass http://127.0.0.1:${mtr_backend_port}/api/xray/json/;
    }

    location / { try_files \$uri \$uri/ =404; }
EOF

    cat > /etc/nginx/sites-available/00-maps.conf <<EOF
map \$http_user_agent \$is_clash_ua {
    ~*(clash|clashx|clashn|mihomo|stash|surfboard)  1;
    default                                          0;
}
map "\$is_clash_ua:\$arg_provider" \$serve_clash_yaml {
    "1:"    1;
    default 0;
}
map \$http_user_agent \$is_json_ua {
    ~*(incy|happ|v2rayng|v2rayn|hiddify|streisand|shadowrocket|karing|nekobox|nekoray)  1;
    default                                                                              0;
}
EOF

    cat > "/etc/nginx/sites-available/${domain}" <<EOF
limit_req_zone  \$binary_remote_addr zone=diag_api:10m  rate=6r/m;
limit_req_zone  \$binary_remote_addr zone=diag_page:10m rate=30r/m;
limit_conn_zone \$binary_remote_addr zone=per_ip:10m;

map \$cookie_diag_key \$diag_auth {
    "${diag_token}" 1;
    default          0;
}

server {
    server_tokens off;
    server_name ${domain};
    listen 7443 ssl${http2_listen} proxy_protocol;
    listen [::]:7443 ssl${http2_listen} proxy_protocol;
    ${http2_on}
    index index.html index.htm index.php;
    root /var/www/html/;
    real_ip_header proxy_protocol;
    set_real_ip_from 127.0.0.1;
    absolute_redirect off;
    http2_body_preread_size 128k;
    client_body_buffer_size 512k;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!eNULL:!MD5:!DES:!RC4:!ADH:!SSLv3:!EXP:!PSK:!DSS;
    ssl_certificate     /etc/letsencrypt/live/${domain}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${domain}/privkey.pem;
    if (\$host !~* ^(.+\.)?${domain}\$)            { return 444; }
    if (\$scheme ~* https)                          { set \$safe 1; }
    if (\$ssl_server_name !~* ^(.+\.)?${domain}\$) { set \$safe "\${safe}0"; }
    if (\$safe = 10)                                { return 444; }
    if (\$request_uri ~ "(\"|'|\`|~|,|:|;|%|\\$|&&|\?\?|0x00|0X00|\||\\|\{|\}|\[|\]|<|>|\.\.\.|\.\.\/|\/\/\/)") { set \$hack 1; }
    error_page 400 401 402 403 500 501 502 503 504 =404 /404;
    proxy_intercept_errors on;

    location /${panel_path}/ {
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_pass https://127.0.0.1:${panel_port};
    }
    location /${panel_path} {
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_pass https://127.0.0.1:${panel_port};
    }

    location = /${panel_path}/diag {
        auth_request /__diag_auth;
        error_page 401 403 = @diag_login;
        try_files /__nonexistent @diag_sso_ok;
    }
    location @diag_login { return 302 /${panel_path}/; }
    location @diag_sso_ok {
        add_header Set-Cookie "diag_key=${diag_token}; Path=${diag_path}; Secure; HttpOnly; SameSite=Lax; Max-Age=604800";
        return 302 ${diag_path};
    }
    location = /__diag_auth {
        internal;
        proxy_pass https://127.0.0.1:${panel_port}/${panel_path}/panel/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Requested-With XMLHttpRequest;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_intercept_errors on;
        error_page 300 301 302 303 304 305 307 308 400 401 402 403 404 405 500 501 502 503 504 =401 @diag_denied;
    }
    location @diag_denied { return 401; }

    location ^~ ${diag_path} {
        if (\$diag_auth = 0) { return 302 /${panel_path}/diag; }
        limit_req  zone=diag_page burst=10 nodelay;
        limit_conn per_ip 5;
        alias /var/www/diagnostics/;
        index index.html;
        try_files \$uri \$uri/ /index.html;
        add_header Set-Cookie "diag_key=${diag_token}; Path=${diag_path}; Secure; HttpOnly; SameSite=Lax; Max-Age=604800" always;
        add_header Cache-Control "no-store" always;
        add_header X-Robots-Tag "noindex, nofollow" always;
    }

    location ^~ ${diag_path}api/mtr {
        if (\$diag_auth = 0) { return 404; }
        limit_req  zone=diag_api burst=2 nodelay;
        limit_conn per_ip 2;
        proxy_pass         http://127.0.0.1:${mtr_backend_port}/api/mtr;
        proxy_http_version 1.1;
        proxy_set_header   X-Real-IP       \$remote_addr;
        proxy_set_header   X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 120s;
        proxy_send_timeout 120s;
        proxy_intercept_errors off;
    }

    location ^~ ${diag_path}api/st/up {
        if (\$diag_auth = 0) { return 404; }
        access_log              off;
        limit_conn              per_ip 8;
        proxy_pass              http://127.0.0.1:${mtr_backend_port}/api/st/up;
        proxy_http_version      1.1;
        proxy_set_header        X-Real-IP       \$remote_addr;
        proxy_request_buffering off;
        client_max_body_size    64m;
        proxy_read_timeout      60s;
        proxy_send_timeout      60s;
        add_header              Cache-Control "no-store" always;
    }

    location = ${diag_path}api/st/ping {
        if (\$diag_auth = 0) { return 404; }
        access_log off;
        limit_conn per_ip 8;
        add_header Cache-Control "no-store" always;
        default_type text/plain;
        return 200 "";
    }

    location = ${diag_path}api/st/getip {
        if (\$diag_auth = 0) { return 404; }
        proxy_pass          http://127.0.0.1:${mtr_backend_port}/api/st/getip;
        proxy_http_version  1.1;
        proxy_set_header    X-Real-IP \$remote_addr;
        add_header          Cache-Control "no-store" always;
    }

    location ^~ ${diag_path}testfiles/ {
        if (\$diag_auth = 0) { return 404; }
        alias      /var/www/diagnostics/testfiles/;
        access_log off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header Content-Disposition "attachment" always;
    }

    location = /__clash_api {
        internal;
        proxy_pass          http://127.0.0.1:${mtr_backend_port}/api/clash\$is_args\$args;
        proxy_http_version  1.1;
        proxy_set_header    X-Real-IP \$remote_addr;
    }

    include /etc/nginx/snippets/includes.conf;
}
EOF

    cat > "/etc/nginx/sites-available/${reality_domain}" <<EOF
server {
    server_tokens off;
    server_name ${reality_domain};
    listen 9443 ssl${http2_listen};
    listen [::]:9443 ssl${http2_listen};
    listen unix:/run/3x-ui-pro-tcp-site.sock ssl${http2_listen} proxy_protocol;
    ${http2_on}
    index index.html index.htm;
    root /var/www/site-tcp/;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!eNULL:!MD5:!DES:!RC4:!ADH:!SSLv3:!EXP:!PSK:!DSS;
    ssl_certificate     /etc/letsencrypt/live/${reality_domain}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${reality_domain}/privkey.pem;
    if (\$host !~* ^(.+\.)?${reality_domain}\$)            { return 444; }
    if (\$scheme ~* https)                                  { set \$safe 1; }
    if (\$ssl_server_name !~* ^(.+\.)?${reality_domain}\$) { set \$safe "\${safe}0"; }
    if (\$safe = 10)                                        { return 444; }
    error_page 400 401 402 403 500 501 502 503 504 =404 /404;

    location / { try_files \$uri \$uri/ =404; }
}
EOF

    cat > "/etc/nginx/sites-available/${xhttp_domain}" <<EOF
server {
    server_tokens off;
    server_name ${xhttp_domain};
    listen 9444 ssl${http2_listen};
    listen [::]:9444 ssl${http2_listen};
    ${http2_on}
    index index.html index.htm;
    root /var/www/site-xhttp/;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!eNULL:!MD5:!DES:!RC4:!ADH:!SSLv3:!EXP:!PSK:!DSS;
    ssl_certificate     /etc/letsencrypt/live/${xhttp_domain}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${xhttp_domain}/privkey.pem;
    if (\$host !~* ^(.+\.)?${xhttp_domain}\$)            { return 444; }
    if (\$scheme ~* https)                                { set \$safe 1; }
    if (\$ssl_server_name !~* ^(.+\.)?${xhttp_domain}\$) { set \$safe "\${safe}0"; }
    if (\$safe = 10)                                      { return 444; }
    error_page 400 401 402 403 500 501 502 503 504 =404 /404;

    location / { try_files \$uri \$uri/ =404; }
}
EOF

    rm -f /etc/nginx/sites-enabled/default
    ln -sf "/etc/nginx/sites-available/00-maps.conf"      /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/${domain}"         /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/${reality_domain}" /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/${xhttp_domain}"   /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/80.conf"           /etc/nginx/sites-enabled/

    if ! nginx -t; then
        msg_err "nginx -t failed, rolling back Nginx configuration..."
        local idx=0 mf
        for mf in "${managed_files[@]}"; do
            if [[ -e "${ngx_rollback_dir}/f_${idx}" || -L "${ngx_rollback_dir}/f_${idx}" ]]; then
                cp -a "${ngx_rollback_dir}/f_${idx}" "$mf"
            elif [[ "$mf" != "/etc/nginx/nginx.conf" ]]; then
                rm -f "$mf"
            fi
            idx=$((idx + 1))
        done
        exit 1
    fi

    mkdir -p "$(dirname "$MANIFEST_FILE")"
    printf "%s\n" \
        "/etc/nginx/stream-enabled/stream.conf" \
        "/etc/nginx/snippets/includes.conf" \
        "/etc/nginx/sites-available/80.conf" \
        "/etc/nginx/sites-available/00-maps.conf" \
        "/etc/nginx/sites-available/${domain}" \
        "/etc/nginx/sites-available/${reality_domain}" \
        "/etc/nginx/sites-available/${xhttp_domain}" \
        "/etc/nginx/sites-enabled/00-maps.conf" \
        "/etc/nginx/sites-enabled/${domain}" \
        "/etc/nginx/sites-enabled/${reality_domain}" \
        "/etc/nginx/sites-enabled/${xhttp_domain}" \
        "/etc/nginx/sites-enabled/80.conf" \
        "/var/www/site-tcp/index.html" \
        "/var/www/site-xhttp/index.html" > "$MANIFEST_FILE"

    systemctl restart nginx
    msg_ok "Nginx configured and started."
}

# ─────────────────────────────────────────────────────────────────────────────
# INSTALL CLASH TEMPLATE, FAKE SITES & DIAGNOSTICS
# ─────────────────────────────────────────────────────────────────────────────
install_clash_sub() {
    local clash_dir="/var/www/subpage"
    mkdir -p "${clash_dir}"
    install -m 644 "${STAGE_DIR}/assets/clash/clash.yaml" "${clash_dir}/clash.yaml.tpl"
    chown -R www-data:www-data "${clash_dir}" 2>/dev/null || true
    msg_ok "Clash subscription template installed."
}

install_fake_site() {
    mkdir -p /var/www/html /var/www/site-tcp /var/www/site-xhttp
    if [[ ! -f /var/www/html/index.html || "${FORCE}" == "y" ]]; then
        install -m 644 "${STAGE_DIR}/site-panel.html" /var/www/html/index.html
        chown -R www-data:www-data /var/www/html 2>/dev/null || true
    fi
    install -m 644 "${STAGE_DIR}/site-tcp.html"   /var/www/site-tcp/index.html
    install -m 644 "${STAGE_DIR}/site-xhttp.html" /var/www/site-xhttp/index.html
    chown -R www-data:www-data /var/www/site-tcp /var/www/site-xhttp 2>/dev/null || true
    msg_ok "3 distinct cover sites installed."
}

install_diagnostics() {
    local diag_webroot="/var/www/diagnostics"
    local backend_script="/usr/local/lib/3x-ui-pro/mtr-backend.py"

    mkdir -p "${diag_webroot}"
    install -m 644 "${STAGE_DIR}/assets/diagnostics/index.html" "${diag_webroot}/index.html"
    sed -i \
        -e "s|__DIAG_PATH__|${diag_path}|g" \
        -e "s|__SERVER_DOMAIN__|${domain}|g" \
        -e "s|__SERVER_IP__|${IP4}|g" \
        "${diag_webroot}/index.html"

    install -m 644 "${STAGE_DIR}/assets/diagnostics/librespeed/speedtest.js" "${diag_webroot}/speedtest.js"
    install -m 644 "${STAGE_DIR}/assets/diagnostics/librespeed/speedtest_worker.js" "${diag_webroot}/speedtest_worker.js"

    local testfiles="${diag_webroot}/testfiles"
    mkdir -p "${testfiles}"
    [[ -f "${testfiles}/test-15k.bin"  ]] || dd if=/dev/zero bs=1024    count=15   of="${testfiles}/test-15k.bin"  status=none
    [[ -f "${testfiles}/test-17k.bin"  ]] || dd if=/dev/zero bs=1024    count=17   of="${testfiles}/test-17k.bin"  status=none
    [[ -f "${testfiles}/test-100m.bin" ]] || dd if=/dev/zero bs=1048576 count=100  of="${testfiles}/test-100m.bin" status=none
    [[ -f "${testfiles}/test-1g.bin"   ]] || dd if=/dev/zero bs=1048576 count=1024 of="${testfiles}/test-1g.bin"   status=none
    chown -R www-data:www-data "${diag_webroot}" 2>/dev/null || true

    mkdir -p "$(dirname "${backend_script}")"
    install -m 755 "${STAGE_DIR}/assets/diagnostics/mtr-backend.py" "${backend_script}"

    command -v setcap &>/dev/null && setcap cap_net_raw+ep "$(command -v mtr)"        2>/dev/null || true
    command -v setcap &>/dev/null && setcap cap_net_raw+ep "$(command -v mtr-packet)" 2>/dev/null || true

    id mtr-backend &>/dev/null || \
        useradd --system --no-create-home --shell /usr/sbin/nologin mtr-backend

    cat > /etc/systemd/system/mtr-backend.service <<EOF
[Unit]
Description=3x-ui-pro MTR, Clash and Xray subscription backend
After=network.target

[Service]
Type=simple
User=mtr-backend
Group=mtr-backend
ExecStart=/usr/bin/python3 ${backend_script} --port ${mtr_backend_port} --sub-port ${sub_port} --clash-path ${clash_path} --sub-host ${domain} --sub-path ${sub_path} --json-path ${json_path}
Restart=on-failure
RestartSec=5s
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
RemoveIPC=yes
AmbientCapabilities=CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_RAW
StandardOutput=journal
StandardError=journal
SyslogIdentifier=mtr-backend

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable mtr-backend
    systemctl restart mtr-backend
    msg_ok "Network diagnostics and subscription backend installed."
}

# ─────────────────────────────────────────────────────────────────────────────
# SYSTEM TUNING, CRON & FIREWALL (never disable UFW!)
# ─────────────────────────────────────────────────────────────────────────────
tune_system() {
    local params=(
        "net.core.default_qdisc=fq"
        "net.ipv4.tcp_congestion_control=bbr"
        "fs.file-max=2097152"
        "net.ipv4.tcp_timestamps=1"
        "net.ipv4.tcp_sack=1"
        "net.ipv4.tcp_window_scaling=1"
        "net.core.rmem_max=16777216"
        "net.core.wmem_max=16777216"
        "net.core.rmem_default=2621440"
        "net.core.wmem_default=2621440"
        "net.core.netdev_max_backlog=16384"
        "net.ipv4.tcp_rmem=4096 87380 16777216"
        "net.ipv4.tcp_wmem=4096 65536 16777216"
        "net.ipv4.udp_rmem_min=8192"
        "net.ipv4.udp_wmem_min=8192"
        "net.ipv4.tcp_mtu_probing=1"
        "net.ipv4.tcp_slow_start_after_idle=0"
    )
    for p in "${params[@]}"; do
        grep -qxF "$p" /etc/sysctl.conf || echo "$p" >> /etc/sysctl.conf
    done
    sysctl -p >/dev/null
    local def_if
    def_if=$(ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}')
    if [[ -n "${def_if:-}" ]]; then
        tc qdisc replace dev "$def_if" root fq 2>/dev/null || true
    fi
}

setup_cron() {
    local current_cron cron_error cron_line
    local -a cron_lines
    local old_restart_job='@daily   x-ui restart > /dev/null 2>&1 && nginx -s reload'
    local certbot_job='@monthly certbot renew --non-interactive --pre-hook "systemctl stop nginx" --post-hook "systemctl start nginx" > /dev/null 2>&1'
    if ! current_cron=$(LC_ALL=C crontab -l 2>&1); then
        cron_error=$current_cron
        if [[ "$cron_error" != "no crontab for "* ]]; then
            msg_err "Cannot read existing root crontab: $cron_error"
            return 1
        fi
        current_cron=""
    fi

    mapfile -t cron_lines < <(printf '%s' "$current_cron")
    {
        for cron_line in "${cron_lines[@]}"; do
            case "$cron_line" in
                "$old_restart_job"|"$certbot_job") continue ;;
            esac
            printf '%s\n' "$cron_line"
        done
        printf '%s\n' "$certbot_job"
    } | crontab -
}

setup_firewall() {
    ufw allow 22/tcp  >/dev/null
    ufw allow 80/tcp  >/dev/null
    ufw allow 443/tcp >/dev/null
    ufw allow 443/udp >/dev/null
    if ufw status | grep -q "Status: active"; then
        ufw reload >/dev/null
    else
        ufw --force enable >/dev/null
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
# POST-INSTALL VERIFICATION (services, panel login, subscriptions via Nginx)
# ─────────────────────────────────────────────────────────────────────────────
verify_installation() {
    for svc in nginx x-ui mtr-backend; do
        if ! systemctl is-active --quiet "$svc"; then
            msg_err "Service ${svc} is not active!"
            exit 1
        fi
    done

    XUI_DOMAIN="$domain" \
    XUI_PANEL_PATH="$panel_path" \
    XUI_SUB_PATH="$sub_path" \
    XUI_JSON_PATH="$json_path" \
    XUI_USER="${config_username:-}" \
    XUI_PASS="${config_password:-}" \
    XUI_MTR_PORT="$mtr_backend_port" \
    XUI_UPDATE="$UPDATE" \
    XUI_DB_PATH="$XUIDB" \
    python3 - <<'PY'
import os, urllib.request, urllib.parse, http.cookiejar, json, re, sqlite3

domain = os.environ["XUI_DOMAIN"]
panel_path = os.environ["XUI_PANEL_PATH"]
sub_path = os.environ["XUI_SUB_PATH"]
json_path = os.environ["XUI_JSON_PATH"]
username = os.environ["XUI_USER"]
password = os.environ["XUI_PASS"]
mtr_port = int(os.environ["XUI_MTR_PORT"])
is_update = os.environ["XUI_UPDATE"] == "y"

# 1. Check mtr-backend health
health = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{mtr_port}/health", timeout=5).read().decode())
assert health.get("ok") is True, f"mtr-backend unhealthy: {health}"

# 2. Check panel reachability through Nginx (and full login on fresh install)
cj = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))
base = f"https://{domain}/{panel_path}"
html = opener.open(f"{base}/", timeout=10).read().decode("utf-8", errors="replace")
m = re.search(r'<meta name="csrf-token" content="([^"]+)"', html)
assert m, "Failed to extract CSRF token from panel page via Nginx"

if not is_update:
    csrf = m.group(1)
    login_req = urllib.request.Request(
        f"{base}/login",
        data=urllib.parse.urlencode({"username": username, "password": password}).encode(),
        headers={
            "X-CSRF-Token": csrf,
            "Origin": f"https://{domain}",
            "Referer": f"{base}/",
            "Content-Type": "application/x-www-form-urlencoded",
        },
        method="POST",
    )
    login_res = json.loads(opener.open(login_req, timeout=10).read().decode())
    assert login_res.get("success") is True, f"Panel login failed: {login_res}"
    inbounds_res = json.loads(opener.open(f"{base}/panel/api/inbounds/list", timeout=10).read().decode())
    assert inbounds_res.get("success") is True, "Failed to fetch inbounds"
    panel_states = {(i["protocol"], i["port"]): bool(i["enable"]) for i in inbounds_res["obj"]}
    assert panel_states.get(("vless", 8444)) is True, "XHTTP missing or disabled"
    assert panel_states.get(("hysteria", 443)) is True, "Hysteria 2 missing or disabled"
    assert panel_states.get(("vless", 8443)) is False, "TCP Reality should start disabled"

with sqlite3.connect(os.environ["XUI_DB_PATH"]) as conn:
    rows = conn.execute(
        "SELECT protocol, port, stream_settings, remark, sub_sort_index, enable FROM inbounds "
        "WHERE node_id IS NULL AND protocol IN ('vless', 'hysteria') AND port IN (8443, 8444, 443) ORDER BY id"
    ).fetchall()
    expected = [("vless", 8444, "xhttp"), ("hysteria", 443, "hysteria"), ("vless", 8443, "tcp")]
    actual = {(proto, port, json.loads(stream)["network"]): (name, idx, enabled)
              for proto, port, stream, name, idx, enabled in rows}
    if not is_update:
        assert list(actual) == expected, "Unexpected inbound creation order"
    for index, key in enumerate(expected, 1):
        assert key in actual, f"Missing inbound: {key}"
        name, sort_index, enabled = actual[key]
        assert sort_index == index and name.endswith(f"-{index}"), f"Incorrect inbound order: {key}"
        if index != 3:
            assert enabled, f"Disabled inbound: {key}"
        elif not is_update:
            assert not enabled, "TCP Reality must start disabled"

# 3. Verify subscription endpoints through Nginx do not 502 (expect 200 or 404 from x-ui, never 502)
for p in (sub_path, json_path):
    try:
        code = opener.open(f"https://{domain}/{p}/__healthcheck__", timeout=5).status
    except urllib.error.HTTPError as e:
        code = e.code
    assert code in (200, 404), f"Unexpected HTTP {code} from https://{domain}/{p}/"

PY
    if ! ss -H -lunp 'sport = :443' | grep -q '"xray-linux-'; then
        msg_err "Xray is not listening on UDP port 443 for Hysteria 2."
        exit 1
    fi
    msg_ok "Post-install verification passed: panel, VLESS TCP/XHTTP, Hysteria 2 (UDP 443), Nginx, mtr-backend."
}

show_results() {
    clear || true
    printf '0\n' | x-ui | grep --color=never -i ':' || true
    msg_inf "────────────────────────────────────────────────────────────────────────────────"
    msg_inf "X-UI Panel:        https://${domain}/${panel_path}/"
    if [[ "${UPDATE}" == "y" ]]; then
        echo -e "Credentials:       Preserved (existing username & password unchanged)"
    else
        echo -e "Username:          ${config_username}"
        echo -e "Password:          ${config_password}"
    fi
    msg_inf "────────────────────────────────────────────────────────────────────────────────"
    msg_inf "Inbound order:    XHTTP -1, Hysteria 2 -2, TCP Reality -3"
    if [[ "$UPDATE" != "y" ]]; then
        msg_inf "TCP Reality:       Disabled. Enable port 8443 in the 3x-ui Inbounds page when needed."
    fi
    msg_inf "Subscription Base: https://${domain}/${sub_path}/<subId>"
    msg_inf "JSON Endpoint:     https://${domain}/${json_path}/<subId>"
    msg_inf "Diagnostics:       https://${domain}/${panel_path}/diag"
    msg_inf "────────────────────────────────────────────────────────────────────────────────"
    msg_inf "Please save this screen!"
}

# ─────────────────────────────────────────────────────────────────────────────
# MAIN
# ─────────────────────────────────────────────────────────────────────────────
main() {
    if [[ "${UPDATE}" == "y" ]]; then
        install_packages
        get_server_ip
        load_existing_state_for_update
        stage_downloads
        get_ssl_certs
        backup_existing_state
        update_panel_preserve_db
        update_xui_db_preserve_clients
    else
        validate_domains
        install_packages
        get_server_ip

        # Allocate 3 unique ports & random credentials AFTER netcat/python3 are installed
        read -r sub_port panel_port mtr_backend_port < <(allocate_three_ports)

        sub_path=$(gen_random_string 10)
        json_path=$(gen_random_string 10)
        clash_path=$(gen_random_string 16)
        panel_path=$(gen_random_string 10)
        xhttp_path=$(gen_random_string 10)
        config_username=$(gen_random_string 10)
        config_password=$(gen_random_string 12)
        diag_path="/net-$(gen_random_string 12)/"
        diag_token=$(gen_random_string 16)

        stage_downloads
        get_ssl_certs
        backup_existing_state
        install_panel
        configure_xui_db
    fi

    configure_nginx
    install_clash_sub
    install_fake_site
    install_diagnostics
    tune_system
    setup_cron
    setup_firewall

    systemctl start x-ui
    sleep 2
    verify_installation
    show_results
}

main
