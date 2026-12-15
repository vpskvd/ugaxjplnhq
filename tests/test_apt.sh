#!/bin/bash
# Run from the repository root with bash tests/test_apt.sh. No root or network needed.
set -euo pipefail
source <(sed -n '/^run_apt() {$/,/^}$/p' install.sh)
declare -F run_apt >/dev/null
STEP_LOG=$(mktemp)
trap 'rm -f -- "$STEP_LOG"' EXIT

msg_err() { error=$1; }
sleep() { SECONDS=$((SECONDS + $1)); }
apt-get() {
    calls=$((calls + 1))
    if (( calls == 1 )) && [[ "$*" != *"DPkg::Lock::Timeout=300"* ]]; then
        return 2
    fi
    case "$scenario:$calls" in
        released:2) return 0 ;;
        busy:*) SECONDS=$((SECONDS + 301)) ;;
        missing:2)
            echo 'E: Unable to locate package example' >&2
            return 100 ;;
    esac
    echo 'E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 8143 (unattended-upgr)' >&2
    return 100
}

for scenario in released busy missing; do
    calls=0
    rc=0
    error=""
    run_apt install example >"$STEP_LOG" 2>&1 || rc=$?
    case "$scenario" in
        released) [[ $rc == 0 && $calls == 2 && -z "$error" ]] ;;
        busy)     [[ $rc == 100 && $calls == 1 && "$error" == *unattended-upgr* ]] ;;
        missing)  [[ $rc == 100 && $calls == 2 && "$error" == 'E: Unable to locate package example' ]] ;;
    esac
    echo "PASS $scenario"
done
