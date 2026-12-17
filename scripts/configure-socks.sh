#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

HELPER="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/xui_egress.py"
DB="/etc/x-ui/x-ui.db"
ASSET_DIR="/opt/xui-egress"
case "$(uname -m)" in
    x86_64) xray_arch="amd64" ;;
    aarch64|arm64) xray_arch="arm64" ;;
    i386|i486|i586|i686) xray_arch="386" ;;
    armv5*|armv6*|armv7*) xray_arch="arm32" ;;
    s390x) xray_arch="s390x" ;;
    *) printf 'ERROR: Unsupported CPU architecture: %s\n' "$(uname -m)" >&2; exit 1 ;;
esac
XRAY="/usr/local/x-ui/bin/xray-linux-${xray_arch}"
SERVICE="x-ui"
TMP_DIR=""
BACKUP_DB=""
BACKUP_CREDENTIALS=""
HAD_CREDENTIALS=0
APPLIED=0
SUCCESS=0

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

cleanup() {
    local status=$?
    if (( status != 0 && SUCCESS == 0 )); then
        if (( APPLIED == 1 )) && [[ -s "${BACKUP_DB}" ]]; then
            systemctl stop "${SERVICE}" >/dev/null 2>&1 || true
            if ! systemctl is-active --quiet "${SERVICE}"; then
                rm -f -- "${DB}-wal" "${DB}-shm"
                install -o root -g root -m 0600 "${BACKUP_DB}" "${DB}"
                if (( HAD_CREDENTIALS == 1 )) && [[ -s "${BACKUP_CREDENTIALS}" ]]; then
                    install -o root -g root -m 0600 "${BACKUP_CREDENTIALS}" /etc/x-ui/egress-credentials.json
                else
                    rm -f -- /etc/x-ui/egress-credentials.json
                fi
                systemctl start "${SERVICE}" >/dev/null 2>&1 || true
                printf 'The previous proxy settings were restored; inspect systemctl status x-ui.\n' >&2
            else
                printf 'Could not stop x-ui safely; the database was not replaced. Inspect it before manual recovery.\n' >&2
            fi
        else
            systemctl start "${SERVICE}" >/dev/null 2>&1 || true
            printf 'Proxy changes were not applied; inspect systemctl status x-ui.\n' >&2
        fi
    fi
    [[ -z "${TMP_DIR}" || ! -d "${TMP_DIR}" ]] || rm -rf -- "${TMP_DIR}"
}
trap cleanup EXIT

[[ "${EUID}" -eq 0 ]] || die "Run this utility as root (sudo)."
[[ -x "${HELPER}" && -s "${DB}" && -x "${XRAY}" ]] || die "This is not a complete Sanaei 3x-ui installation."
[[ -s "${ASSET_DIR}/ads_geosite.dat" && -s "${ASSET_DIR}/telegram_geoip.dat" ]] || die "Required verified geodata files are missing."
systemctl is-active --quiet "${SERVICE}" || die "x-ui must be active before updating proxy settings."
TMP_DIR="$(mktemp -d /etc/x-ui/.proxy-update.XXXXXX)"
python3 "${HELPER}" prompt-credentials --output "${TMP_DIR}/egress-credentials.json"

if [[ -f /etc/x-ui/egress-credentials.json ]]; then
    HAD_CREDENTIALS=1
    cp -p /etc/x-ui/egress-credentials.json "${TMP_DIR}/previous-credentials.json"
    BACKUP_CREDENTIALS="${TMP_DIR}/previous-credentials.json"
fi
systemctl stop "${SERVICE}" || die "Could not stop x-ui for a safe database update."
backup_dir="/etc/x-ui/backups"
install -d -o root -g root -m 0700 "${backup_dir}"
template_backup="${backup_dir}/xrayTemplateConfig-$(date -u +%Y%m%dT%H%M%S%N).json"
BACKUP_DB="$(python3 "${HELPER}" backup-db --db "${DB}" \
    --backup-dir "${backup_dir}" --template-output "${template_backup}" | sed -n 's/^Database backup: //p')"
[[ -s "${BACKUP_DB}" && -s "${template_backup}" ]] || die "Could not create the required database and template backup."
python3 "${HELPER}" prepare-template --db "${DB}" \
    --credentials "${TMP_DIR}/egress-credentials.json" \
    --output "${TMP_DIR}/xray-candidate.json"
if ! XRAY_LOCATION_ASSET="${ASSET_DIR}" "${XRAY}" run -test -c "${TMP_DIR}/xray-candidate.json"; then
    die "Xray rejected the candidate; the previous database is unchanged."
fi

python3 "${HELPER}" apply-template --db "${DB}" --candidate "${TMP_DIR}/xray-candidate.json"
APPLIED=1
install -o root -g root -m 0600 "${TMP_DIR}/egress-credentials.json" /etc/x-ui/egress-credentials.json
systemctl start "${SERVICE}" || die "x-ui failed to start with the new proxy settings."
systemctl is-active --quiet "${SERVICE}" || die "x-ui is not active after the proxy update."
[[ -s /usr/local/x-ui/bin/config.json ]] || die "3x-ui did not generate its runtime Xray configuration."
if ! XRAY_LOCATION_ASSET="${ASSET_DIR}" "${XRAY}" run -test -c /usr/local/x-ui/bin/config.json; then
    die "Xray rejected the generated runtime configuration."
fi
SUCCESS=1
printf 'Proxy settings updated. The database and template backup is in %s.\n' "${backup_dir}"
