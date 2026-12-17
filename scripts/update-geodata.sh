#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

HELPER="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/xui_egress.py"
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
BACKUP_DIR=""
STOPPED=0
UPDATED=0
SUCCESS=0

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

restore_geodata() {
    if (( UPDATED == 1 )) && [[ -d "${BACKUP_DIR}" ]]; then
        install -o root -g root -m 0644 "${BACKUP_DIR}/ads_geosite.dat" "${ASSET_DIR}/ads_geosite.dat"
        install -o root -g root -m 0644 "${BACKUP_DIR}/telegram_geoip.dat" "${ASSET_DIR}/telegram_geoip.dat"
    fi
}

cleanup() {
    local status=$?
    if (( status != 0 && SUCCESS == 0 )); then
        if (( UPDATED == 1 )); then
            systemctl stop "${SERVICE}" >/dev/null 2>&1 || true
            if ! systemctl is-active --quiet "${SERVICE}"; then
                restore_geodata
                systemctl start "${SERVICE}" >/dev/null 2>&1 || true
            else
                printf 'Could not stop x-ui safely; previous geodata could not be restored.\n' >&2
            fi
        elif (( STOPPED == 1 )); then
            systemctl start "${SERVICE}" >/dev/null 2>&1 || true
        fi
        printf 'Geodata update did not complete; inspect systemctl status x-ui.\n' >&2
    fi
    [[ -z "${TMP_DIR}" || ! -d "${TMP_DIR}" ]] || rm -rf -- "${TMP_DIR}"
}
trap cleanup EXIT

[[ "${EUID}" -eq 0 ]] || die "Run this utility as root (sudo)."
[[ -x "${HELPER}" && -x "${XRAY}" && -s /usr/local/x-ui/bin/config.json ]] || die "This is not a complete Sanaei 3x-ui installation."
[[ -s "${ASSET_DIR}/ads_geosite.dat" && -s "${ASSET_DIR}/telegram_geoip.dat" ]] || die "Current geodata files are missing."
systemctl is-active --quiet "${SERVICE}" || die "x-ui must be active before updating geodata."
TMP_DIR="$(mktemp -d "${ASSET_DIR}/.update.XXXXXX")"
install -d -o root -g root -m 0700 /etc/x-ui/backups
BACKUP_DIR="$(mktemp -d "/etc/x-ui/backups/geodata-$(date -u +%Y%m%dT%H%M%S%N)-XXXXXX")"
python3 "${HELPER}" refresh-geodata --output-dir "${TMP_DIR}"
cp -p "${ASSET_DIR}/geoip.dat" "${TMP_DIR}/geoip.dat"
cp -p "${ASSET_DIR}/geosite.dat" "${TMP_DIR}/geosite.dat"

if ! XRAY_LOCATION_ASSET="${TMP_DIR}" "${XRAY}" run -test -c /usr/local/x-ui/bin/config.json; then
    die "Xray rejected the new verified geodata; current files were not changed."
fi
systemctl stop "${SERVICE}" || die "Could not stop x-ui for an atomic geodata update."
STOPPED=1
cp -p "${ASSET_DIR}/ads_geosite.dat" "${BACKUP_DIR}/ads_geosite.dat"
cp -p "${ASSET_DIR}/telegram_geoip.dat" "${BACKUP_DIR}/telegram_geoip.dat"
UPDATED=1
mv -f -- "${TMP_DIR}/ads_geosite.dat" "${ASSET_DIR}/ads_geosite.dat"
mv -f -- "${TMP_DIR}/telegram_geoip.dat" "${ASSET_DIR}/telegram_geoip.dat"
systemctl start "${SERVICE}" || die "x-ui failed to start with the updated geodata."
STOPPED=0
systemctl is-active --quiet "${SERVICE}" || die "x-ui is not active after the geodata update."
if ! XRAY_LOCATION_ASSET="${ASSET_DIR}" "${XRAY}" run -test -c /usr/local/x-ui/bin/config.json; then
    die "Xray rejected its runtime configuration after the geodata update."
fi
SUCCESS=1
printf 'Verified geodata updated. Previous files are backed up in %s.\n' "${BACKUP_DIR}"
