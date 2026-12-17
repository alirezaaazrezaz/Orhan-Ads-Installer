#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
HELPER="${SCRIPT_DIR}/scripts/xui_egress.py"
DB="/etc/x-ui/x-ui.db"
ASSET_DIR="/opt/xui-egress"
SERVICE="x-ui"
SUCCESS=0
SERVICE_INSTALLED=0
APPLIED=0
BACKUP_DB=""
BACKUP_CREDENTIALS=""
TMP_DIR=""
STAGE_DIR=""

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    local status=$?
    local service_stopped=0
    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf -- "${TMP_DIR}"
    fi
    if [[ -n "${STAGE_DIR}" && -d "${STAGE_DIR}" ]]; then
        rm -rf -- "${STAGE_DIR}"
    fi
    if (( status != 0 && SUCCESS == 0 && SERVICE_INSTALLED == 1 )); then
        systemctl stop "${SERVICE}" >/dev/null 2>&1 || true
        if ! systemctl is-active --quiet "${SERVICE}"; then
            service_stopped=1
        fi
        if (( APPLIED == 1 && service_stopped == 1 )) && [[ -n "${BACKUP_DB}" && -f "${BACKUP_DB}" ]]; then
            rm -f -- "${DB}-wal" "${DB}-shm"
            install -o root -g root -m 0600 "${BACKUP_DB}" "${DB}"
            if [[ -n "${BACKUP_CREDENTIALS}" && -f "${BACKUP_CREDENTIALS}" ]]; then
                install -o root -g root -m 0600 "${BACKUP_CREDENTIALS}" /etc/x-ui/egress-credentials.json
            else
                rm -f -- /etc/x-ui/egress-credentials.json
            fi
        fi
        systemctl disable "${SERVICE}" >/dev/null 2>&1 || true
        if (( APPLIED == 1 && service_stopped == 1 )); then
            systemctl start "${SERVICE}" >/dev/null 2>&1 || true
            printf 'The installer restored its database backup; inspect systemctl status x-ui.\n' >&2
        elif (( APPLIED == 1 )); then
            printf 'Could not stop x-ui safely; the database was not replaced. Inspect it before manual recovery.\n' >&2
        else
            printf 'The incomplete x-ui service was stopped and disabled; inspect the reported error before retrying.\n' >&2
        fi
    fi
}
trap cleanup EXIT

[[ "${EUID}" -eq 0 ]] || die "Run this installer as root (sudo)."
[[ -f "${HELPER}" ]] || die "Installer helper is missing. Clone the complete repository and run install.sh from it."
[[ -f /etc/os-release ]] || die "Cannot identify the operating system; no installation was attempted."
# shellcheck disable=SC1091
source /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "Only Ubuntu is supported; no system changes were made."
[[ -d /run/systemd/system && -x "$(command -v systemctl || true)" ]] || die "A running systemd installation is required."

service_present=false
if systemctl cat "${SERVICE}" >/dev/null 2>&1 || systemctl is-active --quiet "${SERVICE}"; then
    service_present=true
fi
for path in /usr/local/x-ui /etc/x-ui /usr/bin/x-ui \
    /etc/systemd/system/x-ui.service /usr/lib/systemd/system/x-ui.service \
    /lib/systemd/system/x-ui.service "${ASSET_DIR}"; do
    [[ ! -e "${path}" && ! -L "${path}" ]] || die "Existing installation data found at ${path}; refusing to overwrite it."
done
[[ "${service_present}" == false ]] || die "An existing x-ui service was detected; refusing to overwrite it."

command -v apt-get >/dev/null || die "apt-get is required."
command -v flock >/dev/null || die "flock is required."
exec 9>/run/lock/orhan-sanaei-egress.lock
flock -n 9 || die "Another installer operation is already running."

preflight_args=(preflight --os-id "${ID}" --euid "${EUID}" \
    --path /usr/local/x-ui --path /etc/x-ui --path /usr/bin/x-ui \
    --path /etc/systemd/system/x-ui.service --path /usr/lib/systemd/system/x-ui.service \
    --path /lib/systemd/system/x-ui.service --path "${ASSET_DIR}")
[[ "${service_present}" == false ]] || preflight_args+=(--service-present)

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl jq python3 tar
python3 "${HELPER}" "${preflight_args[@]}"
python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' \
    || die "Python 3.8 or newer is required; no 3x-ui files have been installed."

TMP_DIR="$(mktemp -d)"
STAGE_DIR="$(mktemp -d /usr/local/.x-ui-stage.XXXXXX)"
install -d -o root -g root -m 0700 /etc/x-ui
python3 "${HELPER}" prompt-credentials --output "${TMP_DIR}/egress-credentials.json"
python3 "${HELPER}" generate-panel-credentials --output /etc/x-ui/install-result.env
# The generated values use only shell-safe alphanumeric characters.
# shellcheck disable=SC1091
source /etc/x-ui/install-result.env
[[ -n "${XUI_USERNAME:-}" && -n "${XUI_PASSWORD:-}" ]] || die "Could not generate panel credentials."

printf 'Resolving the latest stable official Sanaei 3x-ui release...\n'
release_json="${TMP_DIR}/release.json"
curl --fail --silent --show-error --location --retry 3 \
    https://api.github.com/repos/MHSanaei/3x-ui/releases/latest -o "${release_json}"
release_tag="$(jq -er '.tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' "${release_json}")" \
    || die "The official release API returned an invalid stable version."

case "$(uname -m)" in
    x86_64) asset_arch="amd64"; xray_arch="amd64" ;;
    aarch64|arm64) asset_arch="arm64"; xray_arch="arm64" ;;
    i386|i486|i586|i686) asset_arch="386"; xray_arch="386" ;;
    armv5*|armv6*|armv7*)
        asset_arch="$(uname -m | sed -E 's/^(armv[567]).*/\1/')"
        xray_arch="${asset_arch}"
        ;;
    s390x) asset_arch="s390x"; xray_arch="s390x" ;;
    *) die "Unsupported CPU architecture: $(uname -m)." ;;
esac

archive_name="x-ui-linux-${asset_arch}.tar.gz"
release_asset="$(jq -er --arg name "${archive_name}" \
    '.assets[] | select(.name == $name) | .browser_download_url' "${release_json}")" \
    || die "Release ${release_tag} does not publish ${archive_name}."
expected_url="https://github.com/MHSanaei/3x-ui/releases/download/${release_tag}/${archive_name}"
[[ "${release_asset}" == "${expected_url}" ]] || die "Unexpected official release asset URL."
curl --fail --silent --show-error --location --retry 3 \
    "${expected_url}" -o "${TMP_DIR}/${archive_name}"
curl --fail --silent --show-error --location --retry 3 \
    "${expected_url}.sha256" -o "${TMP_DIR}/${archive_name}.sha256"
python3 "${HELPER}" verify-file \
    --file "${TMP_DIR}/${archive_name}" \
    --checksum "${TMP_DIR}/${archive_name}.sha256"

if ! tar -tzf "${TMP_DIR}/${archive_name}" >"${TMP_DIR}/archive-files.txt"; then
    die "The verified Sanaei archive is not a readable tar.gz."
fi
if grep -E '(^/|(^|/)\.\.(/|$))' "${TMP_DIR}/archive-files.txt" >/dev/null \
    || grep -Ev '^x-ui(/|$)' "${TMP_DIR}/archive-files.txt" >/dev/null; then
    die "The Sanaei archive contains an unexpected path; refusing to extract it."
fi
tar -xzf "${TMP_DIR}/${archive_name}" --no-same-owner -C "${STAGE_DIR}"
panel_stage="${STAGE_DIR}/x-ui"
for required in \
    "${panel_stage}/x-ui" \
    "${panel_stage}/x-ui.sh" \
    "${panel_stage}/bin/xray-linux-${xray_arch}" \
    "${panel_stage}/bin/geoip.dat" \
    "${panel_stage}/bin/geosite.dat" \
    "${panel_stage}/x-ui.service.debian"; do
    [[ -s "${required}" ]] || die "Official release archive is missing required file: ${required##*/}"
done
if [[ "${xray_arch}" == armv5 || "${xray_arch}" == armv6 || "${xray_arch}" == armv7 ]]; then
    mv -- "${panel_stage}/bin/xray-linux-${xray_arch}" "${panel_stage}/bin/xray-linux-arm32"
    xray_arch="arm32"
fi

python3 "${HELPER}" refresh-geodata --output-dir "${TMP_DIR}/geodata"
install -d -o root -g root -m 0755 "${ASSET_DIR}"
install -m 0644 "${TMP_DIR}/geodata/ads_geosite.dat" "${ASSET_DIR}/ads_geosite.dat"
install -m 0644 "${TMP_DIR}/geodata/telegram_geoip.dat" "${ASSET_DIR}/telegram_geoip.dat"

mv -- "${panel_stage}" /usr/local/x-ui
STAGE_DIR=""
chmod 0755 /usr/local/x-ui/x-ui /usr/local/x-ui/x-ui.sh "/usr/local/x-ui/bin/xray-linux-${xray_arch}"
install -m 0644 /usr/local/x-ui/bin/geoip.dat "${ASSET_DIR}/geoip.dat"
install -m 0644 /usr/local/x-ui/bin/geosite.dat "${ASSET_DIR}/geosite.dat"
for binary in /usr/local/x-ui/bin/mtg-linux-*; do
    [[ -f "${binary}" ]] && chmod 0755 "${binary}"
done
install -o root -g root -m 0755 /usr/local/x-ui/x-ui.sh /usr/bin/x-ui
install -o root -g root -m 0644 /usr/local/x-ui/x-ui.service.debian /etc/systemd/system/x-ui.service
SERVICE_INSTALLED=1
install -d -o root -g root -m 0755 /etc/systemd/system/x-ui.service.d
cat > /etc/systemd/system/x-ui.service.d/20-egress-assets.conf <<'EOF'
[Service]
Environment="XRAY_LOCATION_ASSET=/opt/xui-egress"
EOF
chmod 0644 /etc/systemd/system/x-ui.service.d/20-egress-assets.conf
systemctl daemon-reload
systemctl enable x-ui

if ! systemctl start x-ui; then
    die "3x-ui failed to start for first-run database initialization."
fi
for _ in $(seq 1 60); do
    [[ -s "${DB}" ]] && break
    sleep 1
done
[[ -s "${DB}" ]] || die "3x-ui did not create its database at ${DB}."
systemctl is-active --quiet x-ui || die "3x-ui stopped during first-run initialization."
backup_dir="/etc/x-ui/backups"
install -d -o root -g root -m 0700 "${backup_dir}"
initial_stamp="$(date -u +%Y%m%dT%H%M%SZ)"
initial_template_backup="${backup_dir}/xrayTemplateConfig-initial-${initial_stamp}.json"
BACKUP_DB="$(python3 "${HELPER}" backup-db --db "${DB}" \
    --backup-dir "${backup_dir}" --template-output "${initial_template_backup}" | sed -n 's/^Database backup: //p')"
[[ -s "${BACKUP_DB}" && -s "${initial_template_backup}" ]] || die "Could not back up the initial database before changing panel credentials."
if ! /usr/local/x-ui/x-ui setting -username "${XUI_USERNAME}" -password "${XUI_PASSWORD}" >/dev/null 2>&1; then
    die "Could not set the generated panel login credentials."
fi
systemctl stop x-ui
systemctl is-active --quiet x-ui && die "3x-ui could not be stopped safely before configuration."

install -d -o root -g root -m 0700 "${backup_dir}"
stamp="$(date -u +%Y%m%dT%H%M%SZ)-policy"
template_backup="${backup_dir}/xrayTemplateConfig-${stamp}.json"
BACKUP_DB="$(python3 "${HELPER}" backup-db --db "${DB}" \
    --backup-dir "${backup_dir}" --template-output "${template_backup}" | sed -n 's/^Database backup: //p')"
[[ -s "${BACKUP_DB}" && -s "${template_backup}" ]] || die "Could not create the required database and template backup."
python3 "${HELPER}" prepare-template --db "${DB}" \
    --credentials "${TMP_DIR}/egress-credentials.json" \
    --output "${TMP_DIR}/xray-candidate.json"

XRAY="/usr/local/x-ui/bin/xray-linux-${xray_arch}"
if ! XRAY_LOCATION_ASSET="${ASSET_DIR}" "${XRAY}" run -test -c "${TMP_DIR}/xray-candidate.json"; then
    die "Xray rejected the candidate configuration; the database was not changed."
fi
python3 "${HELPER}" apply-template --db "${DB}" --candidate "${TMP_DIR}/xray-candidate.json"
APPLIED=1
install -o root -g root -m 0600 "${TMP_DIR}/egress-credentials.json" /etc/x-ui/egress-credentials.json
systemctl start x-ui || die "3x-ui failed to start with the new configuration."
systemctl is-active --quiet x-ui || die "3x-ui is not active after installation."

for _ in $(seq 1 30); do
    [[ -s /usr/local/x-ui/bin/config.json ]] && break
    sleep 1
done
[[ -s /usr/local/x-ui/bin/config.json ]] || die "3x-ui did not generate its runtime Xray configuration."
if ! XRAY_LOCATION_ASSET="${ASSET_DIR}" "${XRAY}" run -test -c /usr/local/x-ui/bin/config.json; then
    die "Xray rejected the generated runtime configuration; the installer will restore its backup."
fi

SUCCESS=1
printf '\nInstallation completed: Sanaei 3x-ui %s\n' "${release_tag}"
printf 'Panel login details are saved root-only in /etc/x-ui/install-result.env.\n'
printf 'SOCKS credentials are saved root-only in /etc/x-ui/egress-credentials.json.\n'
printf 'Database and template backups: %s\n' "${backup_dir}"
printf 'Future inbound sniffing is not inherited automatically; see README.md.\n'
