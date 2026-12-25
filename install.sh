#!/bin/bash
#################### Custom 3x-ui Hardened Auto Installer ########################
set -euo pipefail

[[ $EUID -ne 0 ]] && { echo "Run as root: sudo bash $0"; exit 1; }

# ─── Output helpers ──────────────────────────────────────────────────────────
exec {status_fd}>&2
msg_ok()  { printf '\033[1;32m✓\033[0m %s\n' "$1"; }
msg_err() {
    stop_dots
    printf '\033[1;31m✗\033[0m %s\n' "$1" >&"$status_fd"
}

DOTS_OWNER=""
start_dots() {
    [[ -t 1 && -t "$status_fd" && ${TERM:-dumb} != dumb ]] || return 0
    DOTS_OWNER=$BASHPID
    # A private pipe doubles as a timer. Closing it wakes the loop immediately,
    # without reading the user's input or starting a new sleep process per frame.
    coproc STEP_DOTS {
        while :; do
            for frame in '·' '··' '···' '··' '·' ''; do
                IFS= read -r -t 0.25 _ && exit 0
                (( $? > 128 )) || exit 0  # EOF stops the loop, timeout advances it.
                printf '\r\033[?25l\033[1;32m%s\033[0m\033[K' "$frame" >&"$status_fd"
            done
        done
    }
}

stop_dots() {
    # Bash drops the coprocess variables if the animation was interrupted first.
    [[ $DOTS_OWNER == "$BASHPID" ]] || return 0
    local pid=${STEP_DOTS_PID:-} input=${STEP_DOTS[1]:-}
    if [[ -n "$input" ]]; then
        exec {input}>&-
    fi
    if [[ -n "$pid" ]]; then
        wait "$pid" 2>/dev/null || true
    fi
    printf '\r\033[K\033[?25h' >&"$status_fd" || true
    DOTS_OWNER=""
}

# Run in the current shell so generated paths and ports survive each step.
# A normal command (not "if" or "||") keeps errexit active inside functions.
STEP_LOG=""
STEP_NAME=""
run_logged_step() {
    STEP_NAME=$1
    shift
    STEP_LOG=$(mktemp /var/log/3x-ui-pro.XXXXXXXX)
    start_dots
    "$@" >"$STEP_LOG" 2>&1
    stop_dots
    rm -f -- "$STEP_LOG"
    STEP_LOG=""
    STEP_NAME=""
}

run_step() {
    run_logged_step "$@"
    msg_ok "$1"
}

# ─── Constants & Pinned Versions ─────────────────────────────────────────────
XUIDB="/etc/x-ui/x-ui.db"
GITHUB_REPO="vpskvd/ugaxjplnhq"
GITHUB_REF="${GITHUB_REF:-main}"
GITHUB_RAW="https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_REF}"
MANIFEST_FILE="/var/lib/3x-ui-pro/manifest.txt"
PANEL_SCREEN="/usr/local/sbin/3x-ui-screen"
LOGIN_HOOK="/etc/profile.d/3x-ui-pro.sh"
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
    ["assets/clash/clash.yaml"]="7dd331e5060dfe3bb2bf3dcb6afa2429355e65886c93dba0235449ed1e007c95"
    ["assets/diagnostics/index.html"]="332bddf26b3d1a61f92132f9940f534a1cd9fdddf83bf8a9bf32b842f3ce0f97"
    ["assets/diagnostics/librespeed/speedtest.js"]="3a68c913367f4839bab620f136d43b4d797b9f622b9dbda4f1750b6bd8260ee3"
    ["assets/diagnostics/librespeed/speedtest_worker.js"]="5f719e808a14467a21d1f0202149b870a6f7b4052ff22a4754b0d7028043a96c"
    ["assets/diagnostics/mtr-backend.py"]="02dabeb23eadf81ad521cba1d5576fa4ee83f963b4d59c9891955ab723ec7720"
    ["assets/json/dns.json"]="c0d315792e5e74823470d925b117468826015e5c414dca977abda82571c7bb78"
    ["assets/json/rules.json"]="ec0ec0728da4fd18388ba9e4a697a2a9a347b01b164f60fd9aa3afbf87144b97"
    ["assets/panel-screen.py"]="25bd72da986da973ec9fa5297a53ac1b2b6bfbf75a6e9905feb233d046893812"
    ["assets/preserve.py"]="99fa326b63c2a15aa4f6ce576a051638f29c9d2dfc543b5641d7bc5a53862194"
    ["assets/reality.py"]="6cf648b96b27c0e3cbcd783fda4b73bec767fb8b2d8d31095648695bc1f3596e"
    ["assets/transaction.py"]="3fe1fe49f5fe9ef08cf96345db128557c3bfdb7c3794dc85c06e39867d99cc72"
    ["assets/verify.py"]="28cb90bf4deca06688f85065a8b1f7550d5a5bdbd841285b311268b6537b7143"
)
declare -A SITE_SHA256=(
    ["01"]="8770a22a1efe185d861c3acc9e069d755940a6947d057caee0714bf2da5d01ad"
    ["02"]="cbc8bf570ee6cecf5ad2089b87d31ee5502f4b19abe65de8af6767cccf0f67eb"
    ["03"]="86e41f5b9be51dde377fc38efcf9268293d867f9cc5043831391fbcb9d074d41"
    ["04"]="9ea160b849f434efb815b238d776d4f0fcdea821540d779d6b0c522971aa81bd"
    ["05"]="01189296f6b2b9f44ddc9da6888c4517a79a0bcf141424d3be36bbe2f47cb20b"
    ["06"]="6e2b764faa7880fce0a6773dcae5f02210e2869e72cfd2f078f538177c41b578"
    ["07"]="2824e865952d77da8f3303e567c4744a7eeb96356480fab6ad252d666782bee1"
    ["08"]="3b8322013fd723d379089bf326b51a81be08b997ca349b29f8c0608011059faf"
    ["09"]="698ebfb43690364ee86a48017cc552666e544265655572a76bcb7c1c4b6cdabd"
    ["10"]="6fa1f64e57bdc3d80e8c57f166333ae1be02eadd4a71bcfcaaaf8d31e293a1e5"
    ["11"]="77b2fae99cd1964b8ed2849c1ae18cf89a4ebc46614e13b513d543a9f242b7b1"
    ["12"]="76f9f6edfd0529025945aa27bdafc0a868c04fd595f682f1b9a4576a21499992"
    ["13"]="9947f4a039e45ca3fd3b8c099db5dcaa8c6a99e7bdabe1fe129590d9181a9fec"
    ["14"]="583b91cd359565f65adf21f85ccb17480bd546c13041a96805d5ed77f6e7f86c"
    ["15"]="2f582fd63b5aa2be5d0ea8836aa6cca0f35f36c9f94ad824e7daa9316b3971e1"
    ["16"]="64231ec886a5ca8f583576dbe0f381576f75b7f17e2bb37e453cbe875f7ceb68"
    ["17"]="de9b2bd3d093a0fd9f2b6cf39798cbdbe40233560e36608c11c53b51b153926f"
    ["18"]="3ca79446bcd91d4cf7eefd4a0ccfae84c14fb866be7fd8cce8d56c1cb8326c4b"
    ["19"]="3245642008be7bcda39f1a80f49b50dc26b71a52c2119814b9595859b3b1b439"
    ["20"]="93c5a3b88bbc411ec1d83ae98ea92e3a46adb0a44cbdad369757d3c2def6aae0"
    ["21"]="be3980c46146391c4673f4efdc41d34d7a3245fe24913c83d707b02ed61b1a76"
    ["22"]="8b317401835b4eac17488319f8c9ecfcb42728bdc9d3658d134ec0f6352b67f4"
    ["23"]="7317c161605531593d4d829701668dd635774dce1976bed57da7336a6ea2eef7"
    ["24"]="9b3157c69cc3cd38a691b57f6ecf17d6e253c5ba1d9eb4d06b4b36107c513080"
    ["25"]="6effb3888aa5297f3c3ce652c2d09c452552a5b303a09101b898a9e727eee74a"
    ["26"]="2262456eee8ef60e0880c48cb7be994737e3155ee27977d17d27462b7f5b0846"
    ["27"]="1b64a222ed190b2fd65a0c662a887475182a8d752ccb184e9fab6ce465077d53"
    ["28"]="86e2a5fb0973ad031f4e9e5c778c09f01da9dc069e45ae2b410ecfbdab8e313e"
    ["29"]="84c056842f2ce31e0117eedcd75b3b1fb57f358adb2cf2ac9aba7bd2489c878d"
    ["30"]="13a8d61354dbf4c475d684df4244a8ddd69e35f8cec469dda019300348bbe5fc"
    ["31"]="80811db432f9c9f33bf988e371b226fec675c7e84bb093fa67a634b8218d1337"
    ["32"]="28eaf3e7619f46375143b26665f1b243f237397611969ef55574e2dce1126d62"
    ["33"]="6055fe9616fc88fae63ff80fc89dfdfe99c8f0f60f10dc725ad7d3451a5a2ec8"
    ["34"]="6737bdc128849702ae56f2f73d61150e92118794b7da4b3881cf0ba8b5eb0244"
    ["35"]="f274dd6796e890eeb394039a9a2c81780c0ebc207ae94664699bf5534dac7181"
    ["36"]="048cf92bb028c562a9c229baafc72a0682f56b24d1356d07d58c02d6f613e017"
    ["37"]="bd2d5f190a653ba2ba27530304011cd951317375f592a770528a632a42e41ca8"
    ["38"]="65b38ea6a73a515729f9e293919c2f5d9e626101d00c87d85f600805372fb4e2"
    ["39"]="382b879d4d3271fbebb5c0cb57f39a2a682631a79a3b1abcf094cf53e24012bc"
    ["40"]="e8b996121f81cfe56a4b17ad37833864740c14e71b154da30f878b2b0700b3ae"
    ["41"]="6312b9c85a252789418f9835ccc08dd81bb481a0d10d2ae64a7a6a5806d283f9"
    ["42"]="676ee3323369645cf8321e762e391c23448b503d0b8265170a0e76daa768f7b7"
    ["43"]="07f06ce3364d4f0d8f6dac12b376e04b132e89dee5cb878941ed9932ad7bf5af"
    ["44"]="ff0a64b4ddc3a4623e9f818e88aa528155e2c25accbe650367670e64238b85fe"
    ["45"]="4cbe520cce374fb1e5123cf2e3c79d6c08c3195865df670c6cbf633e44a6f6a0"
    ["46"]="03e12867567a9f94f767a30c6a7f2547d57ce93e08f3e7e9837095371c950dc3"
    ["47"]="a09233cb4aae3ceef95c3f1f5a920067bfe2c0869349b0c4a06ecd9786cccd9e"
    ["48"]="c1189994228cb46e14fb5f2a4bde373459473ff903044778dcb1107ea0bc4034"
    ["49"]="99c22a99160e23b8a9be219b71785f4aacc1b716d14f0b8853418da8f4925784"
    ["50"]="7b67374d5b629d7412f3d1fbc2fdfed0151ee40e9207de66574109179608c347"
)
# ─── Default argument values ─────────────────────────────────────────────────
domain=""
reality_domain=""
xhttp_domain=""
UNINSTALL="n"
UPDATE="n"
INSTALL="y"
FORCE="n"
SOURCE_DIR=""
RELEASE_DIR=""
REPAIR_CLASH=n
PURGE=n
PLAN_ONLY=n
STAGE_DIR=""
BACKUP_DIR=""
ROLLBACK=n
MODE=fresh
PANEL_STAGE=""
APP=/usr/local/x-ui
PRESERVE=""
STATE_TOOL=""
old_domain=""
old_tcp=""
old_xhttp=""
tcp_enabled=1
xhttp_enabled=1
sub_enabled=1
json_enabled=1
clash_enabled=1
json_auto=1
edit_db=""
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
if [[ -f "$SCRIPT_DIR/assets/preserve.py" ]]; then SOURCE_DIR=$SCRIPT_DIR; fi

cleanup_stage() {
    local rc=$?
    trap - EXIT INT TERM HUP
    set +e
    stop_dots
    if (( rc != 0 )); then
        if [[ -n "$STEP_LOG" && -e "$STEP_LOG" ]]; then
            msg_err "Step failed ($rc) - $STEP_NAME. Details in $STEP_LOG"
        fi
        if [[ "$ROLLBACK" == y ]]; then
            msg_err "Restoring the previous installation from $BACKUP_DIR"
            if python3 -I "$BACKUP_DIR/transaction.py" restore "$BACKUP_DIR" >>"$BACKUP_DIR/restore.log" 2>&1; then
                msg_ok "Rollback completed"
            else
                msg_err "Rollback failed. Keep $BACKUP_DIR and check restore.log before retrying."
                rc=2
            fi
        fi
    fi
    if [[ -n "$PANEL_STAGE" && "$PANEL_STAGE" == /usr/local/.3x-ui-stage.* ]]; then
        rm -rf -- "$PANEL_STAGE"
    fi
    if [[ -n "$STAGE_DIR" && "$STAGE_DIR" == /tmp/xui-install.* ]]; then
        rm -rf -- "$STAGE_DIR"
    fi
    exit "$rc"
}
trap cleanup_stage EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

usage() {
    cat <<EOF
Usage: $0 [options]
  -subdomain <name>         Main domain (override on update only to rename)
  -reality_domain <name>    TCP Reality domain
  -xhttp_domain <name>      XHTTP Reality domain
  -version <tag>            Panel release (default: ${PANEL_VERSION})
  -github_ref <ref>         Download assets from a matching installer revision
  -source-dir <dir>         Local directory with assets (automatic next to install.sh)
  -release-dir <dir>        Local x-ui-linux-ARCH.tar.gz and x-ui.sh
  -install y|n              Install packages if missing (default y)
  -update y                 Preserve installed data, assignments and disabled entries
  -plan y                   Print the proposed actions without changing the installation
  -repair-clash-url y       Fill an empty public Clash URL on update
  -force y                  Replace an existing installation after taking a backup
  -uninstall y              Remove installed services, keep database and panel files
  -purge y                  With -uninstall only, remove application and data after backup
  -h, --help                Show this help
EOF
}

need_val() {
    if (( $1 < 2 )); then msg_err "Missing value for $2"; exit 1; fi
}

parse_options() {
    local value
    while (( $# )); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
        esac
        need_val "$#" "$1"
        value=$2
        [[ -n "$value" && "$value" != -* ]] || { msg_err "Missing value for $1"; return 1; }
        case "$1" in
            -install|-update|-force|-uninstall|-purge|-plan|-repair-clash-url)
                [[ "$value" == y || "$value" == n ]] || { msg_err "Expected y or n for $1"; return 1; } ;;
        esac
        case "$1" in
            -install) INSTALL=$value ;;
            -update) UPDATE=$value ;;
            -force) FORCE=$value ;;
            -uninstall) UNINSTALL=$value ;;
            -purge) PURGE=$value ;;
            -repair-clash-url) REPAIR_CLASH=$value ;;
            -plan) PLAN_ONLY=$value ;;
            -version) PANEL_VERSION=$value ;;
            -github_ref) GITHUB_REF=$value; SOURCE_DIR="" ;;
            -source-dir) SOURCE_DIR=$(realpath -e -- "$value") ;;
            -release-dir) RELEASE_DIR=$(realpath -e -- "$value") ;;
            -subdomain) domain=$value ;;
            -reality_domain) reality_domain=$value ;;
            -xhttp_domain) xhttp_domain=$value ;;
            *) msg_err "Unknown option: $1"; return 1 ;;
        esac
        shift 2
    done
    if [[ "$UPDATE" == y && ( "$FORCE" == y || "$UNINSTALL" == y ) ]] ||
       [[ "$FORCE" == y && "$UNINSTALL" == y ]] ||
       [[ "$PURGE" == y && "$UNINSTALL" != y ]] ||
       [[ "$REPAIR_CLASH" == y && "$UPDATE" != y ]] ||
       [[ "$UNINSTALL" == y && -n "$domain$reality_domain$xhttp_domain" ]]; then
        msg_err "Incompatible install, update, replace or uninstall options"
        return 1
    fi
    PANEL_VERSION="v${PANEL_VERSION#v}"
    [[ "$PANEL_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.]+)?$ ]] || { msg_err "Invalid version"; return 1; }
    [[ "$GITHUB_REF" =~ ^[A-Za-z0-9._/-]+$ && "$GITHUB_REF" != *..* ]] || { msg_err "Invalid Git reference"; return 1; }
    GITHUB_RAW="https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_REF}"
}
parse_options "$@"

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

_arch() {
    local arch
    arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
    case "$arch" in
        x86_64|x64|amd64) echo amd64 ;;
        i*86|x86) echo 386 ;;
        arm64|aarch64) echo arm64 ;;
        armv7*|armv8l|armhf) echo armv7 ;;
        *) msg_err "Unsupported architecture: $arch"; return 1 ;;
    esac
}

xray_name() {
    local arch
    arch=$(_arch)
    if [[ "$arch" == armv7 ]]; then arch=arm32; fi
    printf 'xray-linux-%s\n' "$arch"
}

gen_random_string() {
    local length="$1"
    python3 -I -c 'import secrets,string,sys; print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(int(sys.argv[1]))))' "$length"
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

check_fresh_ports() {
    # Check before changing Nginx or stopping any daemon. Recheck service ownership at startup.
    local port filters listeners
    for port in 80 443 7443 8443 8444 9443 9444; do
        filters="sport = :$port"
        listeners=$(ss -H -ltnp "$filters")
        if [[ "$port" == 80 && -n "$listeners" ]] && ! grep -qv '"nginx"' <<<"$listeners"; then
            continue
        fi
        if [[ -n "$listeners" ]]; then
            msg_err "Port $port already has a listener. No existing service will be stopped."
            return 1
        fi
    done
}

# ─────────────────────────────────────────────────────────────────────────────
# DOMAIN VALIDATION
# ─────────────────────────────────────────────────────────────────────────────
is_valid_domain() {
    [[ ${#1} -le 253 && "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{1,58}[a-z0-9])$ ]]
}

validate_domains() {
    local var name prompt
    for var in domain reality_domain xhttp_domain; do
        case "$var" in
            domain) prompt='panel' ;;
            reality_domain) prompt='TCP Reality' ;;
            xhttp_domain) prompt='XHTTP Reality' ;;
        esac
        name=${!var}
        if [[ -z "$name" ]]; then
            printf 'Enter subdomain for %s: ' "$prompt" >&"$status_fd"
            read -r name || return 1
        fi
        name=${name,,}
        is_valid_domain "$name" || { msg_err "Invalid $prompt domain"; return 1; }
        printf -v "$var" '%s' "$name"
    done
    if [[ "$domain" == "$reality_domain" || "$domain" == "$xhttp_domain" || "$reality_domain" == "$xhttp_domain" ]]; then
        msg_err "All three domains must be distinct"
        return 1
    fi
    return 0
}

run_apt() {
    local -x LC_ALL=C
    local rc errors offset remaining=300 deadline=$((SECONDS + 300))
    while :; do
        offset=$(wc -c <"$STEP_LOG")
        # APT waits for unattended-upgrades to release the dpkg locks. The list
        # and archive locks can still fail immediately, particularly at boot.
        if apt-get -y -o Dpkg::Use-Pty=0 -o DPkg::Lock::Timeout="$remaining" "$@"; then
            return 0
        else
            rc=$?
        fi

        # Only inspect this attempt. Never retry unrelated package errors.
        errors=$(tail -c "+$((offset + 1))" "$STEP_LOG" |
            grep -E '^(E:|Error:|Err:[0-9]+|dpkg: error)' | tail -n 3 |
            sed -E 's#(https?://)[^ /@]+@#\1[redacted]@#g; s/[[:cntrl:]]//g' || true)
        if [[ $rc != 100 || "$errors" != *"Could not get lock /var/"* ]]; then
            break
        fi
        remaining=$((deadline - SECONDS))
        if (( remaining <= 0 )); then
            msg_err "APT is still busy after 5 minutes. Wait for the system update to finish and retry."
            break
        fi
        sleep "$((remaining < 3 ? remaining : 3))"
        remaining=$((deadline - SECONDS))
        if (( remaining <= 0 )); then break; fi
    done
    STEP_NAME="apt-get $1"
    if [[ -n "$errors" ]]; then
        msg_err "$errors"
    fi
    return "$rc"
}

get_server_ip() {
    IP4_REGEX="^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$"
    IP4=$(ip route get 8.8.8.8 2>&1 | grep -Po -- 'src \K\S*' || true)
    [[ $IP4 =~ $IP4_REGEX ]] || IP4=$(curl -fsS --max-time 10 https://ipv4.icanhazip.com | tr -d '[:space:]')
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

check_space() {
    local dir=$1 bytes=$2 free
    free=$(df --output=avail -B1 "$dir" | tail -n 1)
    if (( free < bytes )); then
        msg_err "Insufficient free space on the filesystem for $dir"
        return 1
    fi
}

guard_installation() {
    if [[ "$UNINSTALL" == y ]]; then
        MODE=uninstall
        [[ -f "$MANIFEST_FILE" ]] || { msg_err "No managed manifest found"; return 1; }
    elif [[ "$UPDATE" == y ]]; then
        [[ -s "$XUIDB" && -x "$APP/x-ui" && -f "$MANIFEST_FILE" ]] ||
            { msg_err "Expected an existing installer-managed 3x-ui and SQLite database"; return 1; }
        MODE=upgrade
    elif [[ "$FORCE" != y ]]; then
        local path
        for path in "$XUIDB" /etc/x-ui "$APP" "$MANIFEST_FILE" /usr/bin/x-ui \
            /etc/systemd/system/x-ui.service /etc/nginx/stream-enabled/stream.conf \
            /etc/nginx/snippets/includes.conf /etc/nginx/sites-available/{00-maps.conf,80.conf} \
            "/etc/nginx/sites-available/$domain" "/etc/nginx/sites-available/$reality_domain" \
            "/etc/nginx/sites-available/$xhttp_domain" /var/www/{site-tcp,site-xhttp}/index.html \
            /var/www/diagnostics/index.html /var/www/subpage/clash.yaml.tpl; do
            if [[ -e "$path" || -L "$path" ]]; then
                msg_err "Existing $path. Use -update y to keep data. -force y is destructive."
                return 1
            fi
        done
    fi
    if [[ -n "${XUI_DB_DSN:-}" || -n "${XUI_DB_FOLDER:-}" || -n "${XUI_DB_TYPE:-}" ]] ||
        grep -Eq '^[[:space:]]*(export[[:space:]]+)?XUI_(DB_TYPE|DB_DSN|DB_FOLDER|BIN_FOLDER|PORT)=' \
            /etc/default/x-ui /etc/systemd/system/x-ui.service.d/*.conf 2>/dev/null; then
        msg_err "This installer requires the standard local SQLite database and service paths"
        return 1
    fi
    if [[ -L /etc/x-ui || -L "$APP" || -L "$XUIDB" ]]; then
        msg_err "Relocated application or database requires a custom installation"
        return 1
    fi
    return 0
}

stage_assets() {
    local rel
    for rel in "${!ASSET_SHA256[@]}"; do
        if [[ "$UNINSTALL" == y && "$rel" != assets/preserve.py && "$rel" != assets/transaction.py ]]; then continue; fi
        mkdir -p "$STAGE_DIR/$(dirname "$rel")"
        if [[ -n "$SOURCE_DIR" ]]; then
            cp -- "$SOURCE_DIR/$rel" "$STAGE_DIR/$rel"
        else
            curl -fsSL --retry 2 --connect-timeout 12 --max-time 120 "$GITHUB_RAW/$rel" -o "$STAGE_DIR/$rel"
        fi
        verify_sha256 "$STAGE_DIR/$rel" "${ASSET_SHA256[$rel]}"
    done
    PRESERVE="$STAGE_DIR/assets/preserve.py"
    STATE_TOOL="$STAGE_DIR/assets/transaction.py"
}

load_existing_state_for_update() {
    local -a lines
    DOMAIN="$domain" REALITY_DOMAIN="$reality_domain" XHTTP_DOMAIN="$xhttp_domain" \
        REPAIR_CLASH="$REPAIR_CLASH" python3 -I "$PRESERVE" inspect "$XUIDB" "$STAGE_DIR/plan.json" >"$STAGE_DIR/args"
    mapfile -t lines <"$STAGE_DIR/args"
    [[ "${#lines[@]}" == 22 ]] || { msg_err "Incomplete installation state"; return 1; }
    domain=${lines[0]}
    reality_domain=${lines[1]}
    xhttp_domain=${lines[2]}
    panel_port=${lines[3]}
    panel_path=${lines[4]}
    sub_port=${lines[5]}
    sub_path=${lines[6]}
    json_path=${lines[7]}
    clash_path=${lines[8]}
    mtr_backend_port=${lines[9]}
    diag_path=${lines[10]}
    diag_token=${lines[11]}
    edit_db=${lines[12]}
    old_domain=${lines[13]}
    old_tcp=${lines[14]}
    old_xhttp=${lines[15]}
    tcp_enabled=${lines[16]}
    xhttp_enabled=${lines[17]}
    sub_enabled=${lines[18]}
    json_enabled=${lines[19]}
    clash_enabled=${lines[20]}
    json_auto=${lines[21]}
    local new
    for new in "$domain" "$reality_domain" "$xhttp_domain"; do
        if [[ "$new" != "$old_domain" && "$new" != "$old_tcp" && "$new" != "$old_xhttp" ]] &&
            [[ -e "/etc/nginx/sites-available/$new" || -L "/etc/nginx/sites-enabled/$new" ]]; then
            msg_err "New domain collides with an existing Nginx site"
            return 1
        fi
    done
    if [[ -z "$mtr_backend_port" ]]; then
        read -r mtr_backend_port _ _ < <(allocate_three_ports)
    fi
    if [[ -z "$diag_path" ]]; then diag_path="/net-$(gen_random_string 12)/"; fi
    if [[ -z "$diag_token" ]]; then diag_token=$(gen_random_string 16); fi
    # App-only updates of this release do not even stop x-ui or write SQLite.
    local current
    current=$("$APP/x-ui" -v)
    if [[ "$current" == "${PANEL_VERSION#v}" ]] && systemctl is-active --quiet x-ui; then
        if [[ -z "$edit_db" ]]; then MODE=hot; else MODE=reconfigure; fi
    elif [[ "$(printf '%s\n' "$current" "${PANEL_VERSION#v}" | sort -V | head -n 1)" != "$current" ]]; then
        msg_err "Refusing an implicit panel downgrade from $current"
        return 1
    fi
    return 0
}

select_sites() {
    local -a ids
    mapfile -t ids < <(shuf -i "1-$FAKE_SITE_COUNT" -n 3)
    [[ ${#ids[@]} == 3 ]]
    local i dest id file
    for i in 0 1 2; do
        case "$i" in
            0) dest=panel; file=/var/www/html/index.html ;;
            1) dest=tcp; file=/var/www/site-tcp/index.html ;;
            2) dest=xhttp; file=/var/www/site-xhttp/index.html ;;
        esac
        if [[ -f "$file" && "$FORCE" != y ]]; then continue; fi
        printf -v id '%02d' "${ids[i]}"
        local rel="assets/fake-sites/site-$id/index.html"
        if [[ -n "$SOURCE_DIR" ]]; then
            cp -- "$SOURCE_DIR/$rel" "$STAGE_DIR/site-$dest.html"
        else
            curl -fsSL --retry 2 --connect-timeout 12 --max-time 90 "$GITHUB_RAW/$rel" -o "$STAGE_DIR/site-$dest.html"
        fi
        verify_sha256 "$STAGE_DIR/site-$dest.html" "${SITE_SHA256[$id]}"
    done
}

stage_panel() {
    local arch hash name url file
    arch=$(_arch)
    name="x-ui-linux-$arch.tar.gz"
    if [[ "$PANEL_VERSION" == v3.12.0 ]]; then
        hash=${XUI_TAR_SHA256[$arch]}
    else
        hash=$(curl -fsSL --max-time 45 "https://api.github.com/repos/MHSanaei/3x-ui/releases/tags/$PANEL_VERSION" |
            jq -r --arg name "$name" '.assets[] | select(.name == $name) | .digest // empty' | sed 's/^sha256://')
    fi
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || { msg_err "No release digest"; return 1; }
    file="$STAGE_DIR/x-ui.tar.gz"
    url="https://github.com/MHSanaei/3x-ui/releases/download/$PANEL_VERSION/$name"
    if [[ -n "$RELEASE_DIR" ]]; then
        cp -- "$RELEASE_DIR/$name" "$file"
    else
        curl -fsSL --retry 2 --connect-timeout 15 --max-time 600 "$url" -o "$file"
    fi
    verify_sha256 "$file" "$hash"
    PANEL_STAGE=$(mktemp -d /usr/local/.3x-ui-stage.XXXXXXXX)
    tar -zxf "$file" -C "$PANEL_STAGE"
    local tree="$PANEL_STAGE/x-ui"
    if [[ "$arch" == armv7 ]]; then
        mv "$tree/bin/xray-linux-armv7" "$tree/bin/xray-linux-arm32"
        if [[ -f "$tree/bin/mtg-linux-armv7" ]]; then mv "$tree/bin/mtg-linux-armv7" "$tree/bin/mtg-linux-arm"; fi
    fi
    chmod +x "$tree/x-ui" "$tree/x-ui.sh" "$tree/bin/$(xray_name)"
    if [[ -f "$tree/bin/mtg-linux-arm" ]]; then chmod +x "$tree/bin/mtg-linux-arm"; fi
    [[ -s "$tree/x-ui.service.debian" && "$("$tree/x-ui" -v)" == "${PANEL_VERSION#v}" ]] ||
        { msg_err "Panel release does not match expected version"; return 1; }
    "$tree/bin/$(xray_name)" version >/dev/null
    if [[ "$PANEL_VERSION" == v3.12.0 ]]; then
        if [[ -n "$RELEASE_DIR" ]]; then
            cp -- "$RELEASE_DIR/x-ui.sh" "$STAGE_DIR/x-ui.sh"
        else
            curl -fsSL --retry 2 --max-time 90 "https://raw.githubusercontent.com/MHSanaei/3x-ui/$PANEL_VERSION/x-ui.sh" -o "$STAGE_DIR/x-ui.sh"
        fi
        verify_sha256 "$STAGE_DIR/x-ui.sh" "$XUI_SH_SHA256_V3120"
    else
        cp -- "$tree/x-ui.sh" "$STAGE_DIR/x-ui.sh"
    fi
}

preflight_storage() {
    local needed=0 path
    for path in /usr/local/x-ui /etc/x-ui /etc/nginx /var/lib/3x-ui-pro /var/www/diagnostics /var/www/subpage; do
        if [[ -d "$path" ]]; then needed=$((needed+$(du -sb "$path" | cut -f1))); fi
    done
    check_space /root "$((needed+268435456))"
    if [[ "$UNINSTALL" != y ]]; then
        local left=0 size
        for size in 15k:15360 17k:17408 100m:104857600 1g:1073741824; do
            path="/var/www/diagnostics/testfiles/test-${size%:*}.bin"
            if [[ $(stat -c %s "$path" 2>/dev/null || echo 0) != "${size#*:}" ]]; then left=$((left+${size#*:})); fi
        done
        check_space /var "$((left+134217728))"
        if [[ "$MODE" != hot ]]; then check_space /usr/local 524288000; fi
    fi
}

state() { python3 -I "$STATE_TOOL" "$1" "$BACKUP_DIR" "${@:2}"; }

backup_existing_state() {
    BACKUP_DIR=$(mktemp -d "/root/x-ui-backup-$(date -u +%Y%m%d_%H%M%S)-XXXXXXXX")
    if [[ "$MODE" == uninstall ]]; then
        state snapshot "$MODE"
    else
        state snapshot "$MODE" "$domain" "$reality_domain" "$xhttp_domain"
    fi
    ROLLBACK=y
}

migrate_copy() {
    local source=$1 folder=$2
    mkdir -m 700 "$folder"
    python3 -I "$PRESERVE" snapshot "$source" "$folder/x-ui.db"
    if [[ "$MODE" == upgrade ]]; then
        # Initialize the schema on the staging copy. "migrate" also rebuilds
        # client bindings and removes traffic it considers orphaned.
        XUI_DB_FOLDER="$folder" XUI_DB_TYPE=sqlite "$PANEL_STAGE/x-ui/x-ui" setting -show >/dev/null
    fi
    python3 -I "$PRESERVE" compare "$source" "$folder/x-ui.db"
    if [[ -n "$edit_db" ]]; then
        python3 -I "$PRESERVE" apply "$folder/x-ui.db" "$STAGE_DIR/plan.json"
    fi
    python3 -I "$PRESERVE" integrity "$folder/x-ui.db"
}

activate_panel() {
    local next="$PANEL_STAGE/x-ui"
    if [[ -d "$APP" ]]; then
        if [[ "$UPDATE" == y ]]; then
            cp -an "$APP/." "$next/"
        fi
        mv "$APP" "$PANEL_STAGE/previous"
    fi
    mv "$next" "$APP"
    install -m 755 "$STAGE_DIR/x-ui.sh" /usr/bin/x-ui
    install -m 644 "$APP/x-ui.service.debian" /etc/systemd/system/x-ui.service
    systemctl daemon-reload
    systemctl enable x-ui
}

install_panel() {
    if [[ "$MODE" == hot ]]; then
        return 0
    fi
    if systemctl is-active --quiet x-ui; then systemctl stop x-ui; fi
    if [[ -f "$XUIDB" ]]; then state final-db; fi
    touch "$BACKUP_DIR/panel.changing"
    if [[ "$UPDATE" == y ]]; then
        # The earlier trial was online. Repeat on the last committed state *after*
        # shutdown, so traffic and client changes made during downloads are kept.
        migrate_copy "$BACKUP_DIR/etc-x-ui/x-ui.db" "$STAGE_DIR/final"
        if [[ "$MODE" == upgrade ]]; then activate_panel; fi
        python3 -I "$PRESERVE" install "$STAGE_DIR/final/x-ui.db" "$XUIDB"
        python3 -I "$PRESERVE" compare "$STAGE_DIR/final/x-ui.db" "$XUIDB"
    else
        if [[ -d /etc/x-ui ]]; then
            [[ "$FORCE" == y ]] || { msg_err "Existing /etc/x-ui"; return 1; }
            mv /etc/x-ui "$BACKUP_DIR/replaced-x-ui"
        fi
        activate_panel
        "$APP/x-ui" migrate
        "$APP/x-ui" setting -username "$config_username" -password "$config_password" \
            -port "$panel_port" -webBasePath "$panel_path" -listenIP 127.0.0.1 \
            -webCert "/root/cert/$domain/fullchain.pem" -webCertKey "/root/cert/$domain/privkey.pem" >/dev/null
        configure_xui_db
        install_login_screen
        printf '%s' "$config_password" | "$PANEL_SCREEN" --store
    fi
}

check_certificate() {
    local d=$1 base="/etc/letsencrypt/live/$1"
    [[ -s "$base/fullchain.pem" && -s "$base/privkey.pem" ]] &&
        openssl x509 -in "$base/fullchain.pem" -checkend 604800 -noout >/dev/null &&
        openssl x509 -in "$base/fullchain.pem" -noout -checkhost "$d" | grep -q 'does match certificate' &&
        cmp -s <(openssl x509 -in "$base/fullchain.pem" -pubkey -noout) <(openssl pkey -in "$base/privkey.pem" -pubout)
}

get_ssl_certs() {
    local d profile base challenge=/var/www/3x-ui-acme
    mkdir -p "$challenge/.well-known/acme-challenge" /etc/nginx/sites-{available,enabled}
    chmod 755 "$challenge" "$challenge/.well-known" "$challenge/.well-known/acme-challenge"
    cat >/etc/nginx/sites-available/80.conf <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $domain $reality_domain $xhttp_domain;
    location ^~ /.well-known/acme-challenge/ { root $challenge; try_files \$uri =404; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
    ln -sfn /etc/nginx/sites-available/80.conf /etc/nginx/sites-enabled/80.conf
    nginx -t
    systemctl reload-or-restart nginx
    for d in "$domain" "$reality_domain" "$xhttp_domain"; do
        base="/etc/letsencrypt/live/$d"
        profile="/etc/letsencrypt/renewal/$d.conf"
        if [[ -f "$profile" ]] && grep -Eq '^authenticator[[:space:]]*=[[:space:]]*standalone[[:space:]]*$' "$profile"; then
            # Reconfigure tests with the staging CA before saving a webroot profile.
            if ! certbot reconfigure --non-interactive --cert-name "$d" --authenticator webroot --webroot-path "$challenge"; then
                msg_err "Certbot reconfigure failed. Requires Certbot >= 2.3 and working HTTP-01 for $d. Old renewal retained."
                return 1
            fi
            grep -Eq '^authenticator[[:space:]]*=[[:space:]]*webroot[[:space:]]*$' "$profile"
        fi
        if ! check_certificate "$d"; then
            if [[ -e "$base/privkey.pem" && ! -f "$profile" ]]; then
                msg_err "Unmanaged or mismatched certificate for $d. Replace it before updating."
                return 1
            fi
            if [[ -f "$profile" ]]; then
                certbot renew --non-interactive --cert-name "$d"
            else
                certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
                    --webroot -w "$challenge" --cert-name "$d" -d "$d"
            fi
            check_certificate "$d" || { msg_err "No usable certificate for $d"; return 1; }
        fi
    done
    mkdir -p "/root/cert/$domain"
    ln -sfn "/etc/letsencrypt/live/$domain/fullchain.pem" "/root/cert/$domain/fullchain.pem"
    ln -sfn "/etc/letsencrypt/live/$domain/privkey.pem" "/root/cert/$domain/privkey.pem"
}

setup_renewal() {
    local hook=/etc/letsencrypt/renewal-hooks/deploy/50-3x-ui-pro
    mkdir -p "$(dirname "$hook")"
    cat >"$STAGE_DIR/reload-cert" <<EOF
#!/bin/bash
set -euo pipefail
case "\${RENEWED_LINEAGE:-}" in
    /etc/letsencrypt/live/$domain|/etc/letsencrypt/live/$reality_domain|/etc/letsencrypt/live/$xhttp_domain) ;;
    *) exit 0 ;;
esac
/usr/sbin/nginx -t
systemctl reload nginx
if [[ "\$RENEWED_LINEAGE" == "/etc/letsencrypt/live/$domain" ]] && systemctl is-active --quiet x-ui; then
    # In 3x-ui v3.12.0 ExecReload uses SIGUSR1 for Xray, not for the two HTTPS listeners.
    systemctl kill --kill-who=main --signal=HUP x-ui
    python3 -I /usr/local/lib/3x-ui-pro/verify.py --cert-only "$domain" "$panel_port" "$sub_port"
fi
EOF
    install -m 755 "$STAGE_DIR/reload-cert" "$hook"
    systemctl enable --now certbot.timer
    state cron
}

# ─────────────────────────────────────────────────────────────────────────────
# CONFIGURE X-UI DATABASE
# ─────────────────────────────────────────────────────────────────────────────
configure_xui_db() {
    [[ -f "$XUIDB" ]] || { msg_err "x-ui.db not found after migration."; exit 1; }

    local xray_bin
    xray_bin="/usr/local/x-ui/bin/$(xray_name)"

    XUI_XRAY_BIN="$xray_bin" \
    XUI_DB_PATH="$XUIDB" \
    XUI_DOMAIN="$domain" \
    XUI_REALITY_DOMAIN="$reality_domain" \
    XUI_XHTTP_DOMAIN="$xhttp_domain" \
    XUI_SUB_PORT="$sub_port" \
    XUI_SUB_PATH="$sub_path" \
    XUI_JSON_PATH="$json_path" \
    XUI_CLASH_PATH="$clash_path" \
    XUI_XHTTP_PATH="$xhttp_path" \
    XUI_EMOJI_FLAG="$emoji_flag" \
    XUI_COUNTRY_NAME="$country_name" \
    XUI_STAGE_DIR="$STAGE_DIR" \
    python3 -I - <<'PY'
import os, sqlite3, json, secrets, string, sys

sys.path.insert(0, os.path.join(os.environ["XUI_STAGE_DIR"], "assets"))
from reality import create_inbound

db_path = os.environ["XUI_DB_PATH"]
domain = os.environ["XUI_DOMAIN"]
reality_domain = os.environ["XUI_REALITY_DOMAIN"]
xhttp_domain = os.environ["XUI_XHTTP_DOMAIN"]
sub_port = os.environ["XUI_SUB_PORT"]
sub_path = os.environ["XUI_SUB_PATH"]
json_path = os.environ["XUI_JSON_PATH"]
clash_path = os.environ["XUI_CLASH_PATH"]
xhttp_path = os.environ["XUI_XHTTP_PATH"]
emoji_flag = os.environ["XUI_EMOJI_FLAG"]
country_name = os.environ["XUI_COUNTRY_NAME"]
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
    "subClashURI": f"https://{domain}/{clash_path}/",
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
    "remarkTemplate": "{{INBOUND}}",
    "tgBotEnable": "false",
    "tgBotToken": "",
    "tgBotProxy": "",
    "tgBotAPIServer": "",
    "tgBotChatId": "",
    "tgRunTime": "@daily",
    "tgBotBackup": "false",
    "tgCpu": "80",
    "tgLang": "en-US",
    "timeLocation": "Europe/Moscow",
    "subDomain": "",
    "subCertFile": f"/root/cert/{domain}/fullchain.pem",
    "subKeyFile": f"/root/cert/{domain}/privkey.pem",
    "subUpdates": "12",
    "subEncrypt": "true",
    "subJsonMux": "",
    "datepicker": "gregorian",
}
for k, v in settings_map.items():
    set_setting(k, v)

location = f"{emoji_flag} {country_name}"
id_xhttp = create_inbound(cur, "xhttp", location)
id_tcp = create_inbound(cur, "tcp", location)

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
}

# ─────────────────────────────────────────────────────────────────────────────
# CONFIGURE NGINX (only installer-owned files)
# ─────────────────────────────────────────────────────────────────────────────
configure_nginx() {
    mkdir -p /etc/nginx/stream-enabled /etc/nginx/snippets /etc/nginx/sites-available /etc/nginx/sites-enabled

    local ngx_ver http2_listen="" http2_on=""
    ngx_ver=$(nginx -v 2>&1 | grep -oP '[0-9]+\.[0-9]+\.[0-9]+' || echo 0)
    if [[ "$(printf '%s\n' 1.25.1 "$ngx_ver" | sort -V | head -1)" == "1.25.1" ]]; then
        http2_on="http2 on;"
    else
        http2_listen=" http2"
    fi

    local tcp_server="server 127.0.0.1:8443 max_fails=0;"
    local tcp_backup="server unix:/run/3x-ui-pro-tcp-site.sock backup;"
    local xhttp_server="server 127.0.0.1:8444;"
    if [[ "$tcp_enabled" == 0 ]]; then
        tcp_server="server unix:/run/3x-ui-pro-tcp-site.sock;"
        tcp_backup=""
    fi
    if [[ "$xhttp_enabled" == 0 ]]; then
        xhttp_server="server unix:/run/3x-ui-pro-xhttp-site.sock;"
    fi
    local auto_clash=0 auto_json=0 sub_regex
    if [[ "$clash_enabled" == 1 ]]; then auto_clash=1; fi
    if [[ "$json_auto" == 1 && "$json_enabled" == 1 ]]; then auto_json=1; fi
    sub_regex=${sub_path//./\\.}
    cat > /etc/nginx/stream-enabled/stream.conf <<EOF
map \$ssl_preread_server_name \$sni_name {
    hostnames;
    ${reality_domain}    xray_tcp;
    ${xhttp_domain}      xray_xhttp;
    ${domain}            www;
    default              xray_tcp;
}

# Preserve the web endpoint when TCP Reality is manually disabled in the panel.
upstream xray_tcp {
    $tcp_server
    $tcp_backup
}
upstream xray_xhttp { $xhttp_server }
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

    if ! grep -xqF "stream { include /etc/nginx/stream-enabled/*.conf; }" /etc/nginx/nginx.conf; then
        if grep -Eq '^[[:space:]]*stream[[:space:]]*\{' /etc/nginx/nginx.conf; then
            msg_err "Existing custom stream block. Refusing to duplicate or replace it."
            return 1
        fi
        printf '\nstream { include /etc/nginx/stream-enabled/*.conf; }\n' >>/etc/nginx/nginx.conf
    fi
    if ! grep -Rq 'ngx_stream_module\.so' /etc/nginx/modules-enabled/ /etc/nginx/nginx.conf; then
        sed -i '1i load_module /usr/lib/nginx/modules/ngx_stream_module.so;' /etc/nginx/nginx.conf
    fi
    cat > /etc/nginx/snippets/includes.conf <<EOF
    location /${sub_path}/ {
        if (\$hack = 1) { return 404; }
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_intercept_errors off;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location = /${sub_path} {
        if (\$hack = 1) { return 404; }
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_intercept_errors off;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location ~ ^/${sub_regex}/(?<clash_sub_id>[^/]+)\$ {
        if (\$hack = 1) { return 404; }
        if (\$serve_clash_yaml = 1) { rewrite ^ /__clash_api/\$clash_sub_id last; }
        if (\$is_json_ua = 1) { rewrite ^ /__json_sub/\$clash_sub_id last; }
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_intercept_errors off;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location ~ ^/__json_sub/(?<json_sub_id>[^/]+)\$ {
        internal;
        proxy_hide_header Subscription-Userinfo;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_intercept_errors off;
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
        proxy_intercept_errors off;
        proxy_pass https://127.0.0.1:${sub_port};
    }
    location /${json_path}/ {
        if (\$hack = 1) { return 404; }
        proxy_hide_header Subscription-Userinfo;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_intercept_errors off;
        proxy_pass http://127.0.0.1:${mtr_backend_port}/api/xray/json/;
    }

    location ^~ /${clash_path}/ {
        if (\$hack = 1) { return 404; }
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_intercept_errors off;
        proxy_pass http://127.0.0.1:${mtr_backend_port}/api/clash/;
    }

    location / { try_files \$uri \$uri/ =404; }
EOF

    cat > /etc/nginx/sites-available/00-maps.conf <<EOF
map \$http_user_agent \$is_clash_ua {
    ~*(clash|clashx|clashn|mihomo|stash|surfboard)  1;
    default                                          0;
}
map "\$is_clash_ua:\$arg_provider" \$serve_clash_yaml {
    "1:"    $auto_clash;
    default 0;
}
map \$http_user_agent \$is_json_ua {
    ~*(incy|happ|v2rayng|v2rayn|hiddify|streisand|shadowrocket|karing|nekobox|nekoray)  $auto_json;
    default                                                                              0;
}
EOF

    cat > "/etc/nginx/sites-available/${domain}" <<EOF
limit_req_zone  \$binary_remote_addr zone=diag_api:10m  rate=3r/m;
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
        limit_req_status 429;
        limit_conn per_ip 2;
        proxy_pass         http://127.0.0.1:${mtr_backend_port}/api/mtr;
        proxy_http_version 1.1;
        proxy_set_header   X-Real-IP       \$remote_addr;
        proxy_set_header   X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 160s;
        proxy_send_timeout 160s;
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

    location ^~ /__clash_api/ {
        internal;
        proxy_intercept_errors off;
        proxy_pass http://127.0.0.1:${mtr_backend_port}/api/clash/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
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
    listen unix:/run/3x-ui-pro-xhttp-site.sock ssl${http2_listen} proxy_protocol;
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

    ln -sf "/etc/nginx/sites-available/00-maps.conf"      /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/${domain}"         /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/${reality_domain}" /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/${xhttp_domain}"   /etc/nginx/sites-enabled/
    ln -sf "/etc/nginx/sites-available/80.conf"           /etc/nginx/sites-enabled/
    state prune
    nginx -t
}

install_clash_sub() {
    local dst=/var/www/subpage/clash.yaml.tpl
    if [[ "$UPDATE" == y && -s "$dst" ]]; then
        local current
        current=$(sha256sum "$dst" | cut -d' ' -f1)
        if [[ "$current" != "${ASSET_SHA256[assets/clash/clash.yaml]}" &&
            "$current" != ef47040a8b68d3ee2836d979241136a14a65000ba649b6bb63e25a307e44d117 &&
            "$current" != 0a72a857bd37919bf1039d5ea6af7bd6659ce45f8f115833141f8911a174fe4a &&
            "$current" != 2e441477a58fbfce265f6663212782f004c42b0240bdaea8a663f8dc723fed9d &&
            "$current" != 5fba7ab921a3317f987379020ceaf00b8c9cc32197ae8527e3d2c9a44bfb6671 &&
            "$current" != 5e4ac2aa6efed9308382f782e0243e11537e128a7e67aaef6559ce047d01d329 &&
            "$current" != 5a64611bf5c7f3c9e9210d0645fecefe93e0861b9f1c92cb8a1efe675d558ec8 &&
            "$current" != 86935639830f6d2a00e9ebd52d11a844f1d98e87e724a10598f2f1aa7547d30d &&
            "$current" != b784c5cf49a44ef97444ce8ac5ac81bca704b454f45079519b22a9a342ef11a0 &&
            "$current" != 70761d28a284b0065e265cc1f538d775b9582e28ab647c257c664a1a876566b7 &&
            "$current" != 70f4fb324e03490ac9c4a5d7240ce28f6665ac70d37ed65f80294f8456af9ba3 &&
            "$current" != 702eedcc539252737bdfd60e36478769fd4a9e63a88b1418554bda8a5b96e3e7 ]] &&
            ! python3 -I "$STATE_TOOL" template-owned "$BACKUP_DIR"; then
            printf 'Preserved customized Clash template. New defaults saved next to it.\n' >&"$status_fd"
            install -m 644 "$STAGE_DIR/assets/clash/clash.yaml" "$dst.dist"
            touch "$BACKUP_DIR/custom-clash"
            return 0
        fi
    fi
    install -D -m 644 "$STAGE_DIR/assets/clash/clash.yaml" "$dst"
}

install_fake_site() {
    local entry src dst
    for entry in panel:html tcp:site-tcp xhttp:site-xhttp; do
        src="$STAGE_DIR/site-${entry%:*}.html"
        dst="/var/www/${entry#*:}/index.html"
        if [[ -f "$src" ]]; then install -D -m 644 "$src" "$dst"; fi
    done
}

create_test_file() {
    local dst=$1 size=$2 tmp
    if [[ -f "$dst" && $(stat -c %s "$dst") == "$size" ]]; then return 0; fi
    tmp=$(mktemp "$(dirname "$dst")/.test.XXXXXXXX")
    # A sparse file returns the same zero bytes and needs no gigabyte of writes.
    if ! truncate -s "$size" "$tmp" ||
        [[ $(stat -c %s "$tmp") != "$size" ]]; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 644 "$tmp"
    mv -fT -- "$tmp" "$dst"
}

install_diagnostics() {
    local diag_webroot="/var/www/diagnostics"
    local backend_script="/usr/local/lib/3x-ui-pro/mtr-backend.py"
    local testfiles="$diag_webroot/testfiles"
    mkdir -p "$testfiles"
    sed -e "s|__DIAG_PATH__|$diag_path|g" \
        -e "s|__SERVER_DOMAIN__|$domain|g" \
        -e "s|__SERVER_IP__|$IP4|g" "$STAGE_DIR/assets/diagnostics/index.html" >"$STAGE_DIR/diag.html"
    install -m 644 "$STAGE_DIR/diag.html" "$diag_webroot/index.html"
    install -m 644 "$STAGE_DIR"/assets/diagnostics/librespeed/*.js "$diag_webroot/"
    create_test_file "$testfiles/test-15k.bin" 15360
    create_test_file "$testfiles/test-17k.bin" 17408
    create_test_file "$testfiles/test-100m.bin" 104857600
    create_test_file "$testfiles/test-1g.bin" 1073741824
    install -D -m 755 "$STAGE_DIR/assets/diagnostics/mtr-backend.py" "$backend_script"
    install -m 644 "$STAGE_DIR/assets/json/"{dns,rules}.json /usr/local/lib/3x-ui-pro/
    install -D -m 755 "$STAGE_DIR/assets/verify.py" /usr/local/lib/3x-ui-pro/verify.py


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
}

tune_system() {
    local -a params=(
        "net.core.default_qdisc=fq"
        "net.ipv4.tcp_congestion_control=bbr"
        "fs.file-max=2097152"
        "net.ipv4.tcp_syncookies=1"
        "net.ipv4.tcp_max_syn_backlog=4096"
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
    local -a keys=()
    local param key file=/etc/sysctl.d/90-3x-ui-pro.conf
    if [[ "$UPDATE" == y ]]; then return 0; fi
    : >"$STAGE_DIR/sysctl"
    for param in "${params[@]}"; do
        key=${param%%=*}
        if ! sysctl -n "$key" >/dev/null 2>&1; then
            printf 'Unsupported sysctl %s. Skipped.\n' "$key" >&"$status_fd"
            continue
        fi
        if [[ "$param" == *=bbr ]] && ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
            if ! modprobe tcp_bbr; then
                printf 'BBR unavailable. Keeping existing congestion control.\n' >&"$status_fd"
                continue
            fi
        fi
        keys+=("$key")
        printf '%s\n' "$param" >>"$STAGE_DIR/sysctl"
    done
    state sysctl "${keys[@]}"
    install -m 644 "$STAGE_DIR/sysctl" "$file"
    sysctl -p "$file"
}

declare -a ssh_ports=()
detect_ssh_ports() {
    local port
    mapfile -t ssh_ports < <(
        {
            # Ubuntu uses socket activation, even before sshd's runtime directory exists.
            if systemctl is-active --quiet ssh.socket; then
                systemctl show -p Listen --value ssh.socket |
                    awk '$2=="(Stream)" {sub(/^.*:/,"",$1); if ($1 ~ /^[0-9]+$/) print $1}'
            elif command -v sshd >/dev/null; then
                sshd -T 2>/dev/null | awk '$1=="port" {print $2}' || true
            fi
            if [[ -n "${SSH_CONNECTION:-}" ]]; then printf '%s\n' "${SSH_CONNECTION##* }"; fi
        } | sort -u
    )
    if [[ "${#ssh_ports[@]}" == 0 ]]; then
        msg_err "Cannot determine SSH port. Leaving UFW untouched."
        return 1
    fi
    for port in "${ssh_ports[@]}"; do
        [[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]]
    done
}

setup_firewall() {
    if [[ "$UPDATE" == y ]]; then return 0; fi
    local port rule result
    (( ${#ssh_ports[@]} > 0 ))
    for port in "${ssh_ports[@]}" 80 443; do
        rule="$port/tcp"
        result=$(LC_ALL=C ufw allow "$rule")
        if [[ "$result" == *"Rule added"* && "$result" != *"Skipping"* ]]; then state rule "$rule"; fi
    done
    if ! LC_ALL=C ufw status | grep -q '^Status: active'; then
        touch "$BACKUP_DIR/ufw.enabled"
        ufw --force enable
    fi
}

prepare_system() {
    local -a packages=(curl wget jq bash sudo nginx-full certbot python3-certbot-nginx sqlite3 ufw
        iproute2 netcat-openbsd mtr python3 python3-yaml python3-bcrypt openssl libcap2-bin
        ca-certificates cron util-linux coreutils)
    local -a missing=()
    local pkg cmd
    if [[ "$INSTALL" == y ]]; then
        for pkg in "${packages[@]}"; do
            if ! dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null | grep -qx installed; then
                missing+=("$pkg")
            fi
        done
        if (( ${#missing[@]} )); then
            local -x DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none NEEDRESTART_MODE=l
            run_apt update
            run_apt install "${missing[@]}"
        fi
    fi
    for cmd in curl jq nginx certbot sqlite3 ufw ip ss mtr python3 openssl systemd-creds \
        sha256sum shuf sort awk install dpkg tar systemctl flock; do
        command -v "$cmd" >/dev/null || { msg_err "Missing $cmd"; return 1; }
    done
    /usr/bin/python3 -I -c 'import bcrypt, yaml, sqlite3'
    get_server_ip
}

verify_installation() {
    DOMAIN="$domain" PANEL_PORT="$panel_port" SUB_PORT="$sub_port" PANEL_PATH="$panel_path" \
    SUB_PATH="$sub_path" JSON_PATH="$json_path" CLASH_PATH="$clash_path" MTR_PORT="$mtr_backend_port" \
    XHTTP_DOMAIN="$xhttp_domain" TCP_DOMAIN="$reality_domain" XHTTP_ENABLED="$xhttp_enabled" \
    TCP_ENABLED="$tcp_enabled" SUB_ENABLED="$sub_enabled" JSON_ENABLED="$json_enabled" \
    CLASH_ENABLED="$clash_enabled" JSON_AUTO="$json_auto" DB_PATH="$XUIDB" \
    PANEL_USER="${config_username:-}" PANEL_PASS="${config_password:-}" \
    python3 -I "$STAGE_DIR/assets/verify.py"
}

start_services() {
    systemctl enable nginx
    nginx -t
    systemctl reload-or-restart nginx
    if [[ "$MODE" != hot ]]; then systemctl start x-ui; fi
    verify_installation
}

install_login_screen() {
    install -D -o root -g root -m 700 "$STAGE_DIR/assets/panel-screen.py" "$PANEL_SCREEN"
    cat > "$STAGE_DIR/login.sh" <<'LOGIN'
# Only interactive root logins with a terminal. No output for commands or file transfers.
case $- in
    *i*)
        if [ -t 0 ] && [ -t 1 ] && [ "$(id -u)" = 0 ] && [ -z "${SUDO_USER:-}" ] && [ -z "${SSH_ORIGINAL_COMMAND:-}" ]; then
            /usr/local/sbin/3x-ui-screen 2>/dev/null || true
        fi
        ;;
esac
LOGIN
    install -D -o root -g root -m 644 "$STAGE_DIR/login.sh" "$LOGIN_HOOK"
}

setup_web() {
    configure_nginx
    install_clash_sub
    install_fake_site
    install_diagnostics
    setup_renewal
}

print_plan() {
    case "$MODE" in
        fresh) printf 'Install 3x-ui %s and configure services.\n' "$PANEL_VERSION" ;;
        hot) printf 'Update web services and subscriptions without changing the panel database.\n' ;;
        reconfigure) printf 'Reconfigure the existing panel and update web services.\n' ;;
        upgrade) printf 'Install 3x-ui %s and migrate the existing database.\n' "$PANEL_VERSION" ;;
        uninstall) printf 'Remove managed services. Remove application and database: %s\n' "$PURGE" ;;
    esac
}

main() {
    check_os
    export LC_ALL=C
    if [[ "$UPDATE" != y && "$UNINSTALL" != y ]]; then validate_domains; fi
    guard_installation
    command -v flock >/dev/null
    exec {lock_fd}>/run/lock/3x-ui-pro.lock
    flock -n "$lock_fd" || { msg_err "Another installer is running"; return 1; }
    guard_installation
    STAGE_DIR=$(mktemp -d /tmp/xui-install.XXXXXXXX)
    run_step "Installer assets verified" stage_assets
    if [[ "$UPDATE" == y ]]; then
        run_step "SQLite integrity and installation layout verified" load_existing_state_for_update
        validate_domains
    fi
    preflight_storage
    if [[ "$PLAN_ONLY" == y ]]; then
        print_plan
        return 0
    fi
    if [[ "$UNINSTALL" == y ]]; then
        printf 'Remove application and database: %s\n' "$PURGE"
        run_logged_step "Create backup" backup_existing_state
        if systemctl is-active --quiet x-ui; then systemctl stop x-ui; fi
        if [[ -f "$XUIDB" ]]; then state final-db; fi
        touch "$BACKUP_DIR/panel.changing"
        run_step "Managed services removed" state uninstall "$PURGE"
        ROLLBACK=n
        if [[ "$PURGE" != y ]]; then printf 'Preserved /etc/x-ui and /usr/local/x-ui.\n'; fi
        printf 'Prior firewall rules and certificates retained.\n'
        msg_ok "Backup $BACKUP_DIR"
        return 0
    fi
    run_step "Required packages ready" prepare_system
    if [[ "$UPDATE" != y ]]; then
        run_step "Management ports detected" detect_ssh_ports
        if [[ "$FORCE" != y ]]; then run_step "Required listen ports checked" check_fresh_ports; fi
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
        detect_location
    fi
    run_step "Static pages verified" select_sites
    if [[ "$MODE" == fresh || "$MODE" == upgrade ]]; then run_step "Panel release verified" stage_panel; fi
    if [[ "$MODE" == upgrade || "$MODE" == reconfigure ]]; then
        # Run the trial against a frozen snapshot, not against a changing source.
        python3 -I "$PRESERVE" snapshot "$XUIDB" "$STAGE_DIR/trial-source.db"
        run_step "Trial migration preserved existing records" migrate_copy "$STAGE_DIR/trial-source.db" "$STAGE_DIR/trial"
    fi
    run_logged_step "Create backup" backup_existing_state
    run_step "TLS certificates verified" get_ssl_certs
    if [[ "$MODE" != hot ]]; then run_step "Panel activated" install_panel; fi
    run_step "Nginx, subscriptions and diagnostics configured" setup_web
    run_step "Login summary installed" install_login_screen
    run_step "System settings applied" tune_system
    run_step "Services ready" start_services
    run_step "Firewall policy checked" setup_firewall
    state record
    touch "$BACKUP_DIR/committed"
    ROLLBACK=n
    msg_ok "Backup $BACKUP_DIR"
    unset config_password
    if [[ -t 1 ]]; then "$PANEL_SCREEN"; fi
}

main
