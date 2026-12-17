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
EXISTING_INSTALL=0
APPLIED=0
FILES_APPLIED=0
PANEL_SETTINGS_APPLIED=0
SERVICE_WAS_ACTIVE=0
BACKUP_DB=""
BACKUP_DIR=""
TMP_DIR=""
STAGE_DIR=""
MANAGED_PATHS=(
    "${ASSET_DIR}/ads_geosite.dat"
    "${ASSET_DIR}/telegram_geoip.dat"
    "${ASSET_DIR}/geoip.dat"
    "${ASSET_DIR}/geosite.dat"
    "/etc/systemd/system/x-ui.service.d/20-egress-assets.conf"
    "/etc/x-ui/egress-credentials.json"
)

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

backup_managed_files() {
    local index path
    install -d -o root -g root -m 0700 "${BACKUP_DIR}"
    : >"${BACKUP_DIR}/manifest.txt"
    for index in "${!MANAGED_PATHS[@]}"; do
        path="${MANAGED_PATHS[$index]}"
        printf '%s\t%s\n' "${index}" "${path}" >>"${BACKUP_DIR}/manifest.txt"
        if [[ -L "${path}" ]]; then
            die "Managed path is a symbolic link; refusing to replace it: ${path}"
        elif [[ -e "${path}" ]]; then
            [[ -f "${path}" ]] || die "Managed path is not a regular file; refusing to replace it: ${path}"
            cp -p -- "${path}" "${BACKUP_DIR}/managed-${index}"
        else
            : >"${BACKUP_DIR}/absent-${index}"
        fi
    done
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
    if (( status != 0 && SUCCESS == 0 && EXISTING_INSTALL == 1 && FILES_APPLIED == 1 )); then
        systemctl stop "${SERVICE}" >/dev/null 2>&1 || true
        if ! systemctl is-active --quiet "${SERVICE}"; then
            service_stopped=1
        fi
        if (( service_stopped == 1 )); then
            if (( APPLIED == 1 )) && [[ -n "${BACKUP_DB}" && -f "${BACKUP_DB}" ]]; then
                rm -f -- "${DB}-wal" "${DB}-shm"
                install -o root -g root -m 0600 "${BACKUP_DB}" "${DB}"
            fi
            for index in "${!MANAGED_PATHS[@]}"; do
                path="${MANAGED_PATHS[$index]}"
                saved="${BACKUP_DIR}/managed-${index}"
                missing="${BACKUP_DIR}/absent-${index}"
                if [[ -f "${saved}" ]]; then
                    install -o root -g root -m "$(stat -c '%a' "${saved}")" "${saved}" "${path}"
                elif [[ -f "${missing}" ]]; then
                    rm -f -- "${path}"
                fi
            done
            systemctl daemon-reload >/dev/null 2>&1 || true
            if (( SERVICE_WAS_ACTIVE == 1 )); then
                systemctl start "${SERVICE}" >/dev/null 2>&1 || true
            fi
            printf 'The existing installation was restored from its backups; inspect systemctl status x-ui.\n' >&2
        else
            printf 'Could not stop x-ui safely; no rollback files were restored. Manual inspection is required.\n' >&2
        fi
    elif (( status != 0 && SUCCESS == 0 && SERVICE_INSTALLED == 1 )); then
        systemctl stop "${SERVICE}" >/dev/null 2>&1 || true
        if ! systemctl is-active --quiet "${SERVICE}"; then
            service_stopped=1
        fi
        if (( (APPLIED == 1 || PANEL_SETTINGS_APPLIED == 1) && service_stopped == 1 )) \
            && [[ -n "${BACKUP_DB}" && -f "${BACKUP_DB}" ]]; then
            rm -f -- "${DB}-wal" "${DB}-shm"
            install -o root -g root -m 0600 "${BACKUP_DB}" "${DB}"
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
command -v flock >/dev/null || die "flock is required."
exec 9>/run/lock/orhan-sanaei-egress.lock
flock -n 9 || die "Another installer operation is already running."

case "$(uname -m)" in
    x86_64) asset_arch="amd64"; xray_arch="amd64" ;;
    aarch64|arm64) asset_arch="arm64"; xray_arch="arm64" ;;
    i386|i486|i586|i686) asset_arch="386"; xray_arch="386" ;;
    armv5*|armv6*|armv7*)
        asset_arch="$(uname -m | sed -E 's/^(armv[567]).*/\1/')"
        xray_arch="${asset_arch}"
        installed_xray_arch="arm32"
        ;;
    s390x) asset_arch="s390x"; xray_arch="s390x"; installed_xray_arch="s390x" ;;
    *) die "Unsupported CPU architecture: $(uname -m)." ;;
esac
if [[ -z "${installed_xray_arch:-}" ]]; then
    installed_xray_arch="${xray_arch}"
fi

service_present=false
if systemctl cat "${SERVICE}" >/dev/null 2>&1 || systemctl is-active --quiet "${SERVICE}"; then
    service_present=true
fi
for path in /usr/local/x-ui /etc/x-ui /usr/bin/x-ui \
    /etc/systemd/system/x-ui.service /usr/lib/systemd/system/x-ui.service \
    /lib/systemd/system/x-ui.service "${ASSET_DIR}"; do
    if [[ -e "${path}" || -L "${path}" ]]; then
        EXISTING_INSTALL=1
    fi
done
[[ "${service_present}" == false ]] || EXISTING_INSTALL=1

if (( EXISTING_INSTALL == 1 )); then
    [[ -d /etc/x-ui && ! -L /etc/x-ui && ! -L /usr/local/x-ui ]] \
        || die "Existing installation paths are not regular directories; refusing to continue."
    [[ ! -L "${ASSET_DIR}" && ! -L /etc/systemd/system/x-ui.service.d ]] \
        || die "Existing asset or service-drop-in directory is a symbolic link; refusing to continue."
    unit_file="$(systemctl show -p FragmentPath --value "${SERVICE}" 2>/dev/null || true)"
    [[ -n "${unit_file}" && -f "${unit_file}" ]] \
        || die "Existing x-ui service unit could not be verified; refusing to continue."
    dropin="/etc/systemd/system/x-ui.service.d/20-egress-assets.conf"
    if [[ -e "${dropin}" && ! -L "${dropin}" ]] \
        && ! grep -Fxq 'Environment="XRAY_LOCATION_ASSET=/opt/xui-egress"' "${dropin}"; then
        die "Existing egress drop-in contains unrelated settings; refusing to overwrite it."
    fi
    XRAY="/usr/local/x-ui/bin/xray-linux-${installed_xray_arch}"
    command -v python3 >/dev/null || die "Python 3 is required to validate the existing installation; no files were changed."
    python3 "${HELPER}" validate-existing --root /usr/local/x-ui --db "${DB}" \
        --service-unit "${unit_file}" --xray-name "xray-linux-${installed_xray_arch}" \
        || die "Existing 3x-ui database is not compatible with this installer."
    if systemctl is-active --quiet "${SERVICE}"; then
        SERVICE_WAS_ACTIVE=1
    fi
    printf 'Compatible existing Sanaei installation detected; panel installation and update will be skipped.\n'
else
    preflight_args=(preflight --os-id "${ID}" --euid "${EUID}" \
        --path /usr/local/x-ui --path /etc/x-ui --path /usr/bin/x-ui \
        --path /etc/systemd/system/x-ui.service --path /usr/lib/systemd/system/x-ui.service \
        --path /lib/systemd/system/x-ui.service --path "${ASSET_DIR}")
fi

if (( EXISTING_INSTALL == 1 )); then
    for required in python3 curl jq; do
        command -v "${required}" >/dev/null || die "${required} is required to safely configure an existing installation; install it and rerun."
    done
else
    command -v apt-get >/dev/null || die "apt-get is required."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl jq python3 tar
    python3 "${HELPER}" "${preflight_args[@]}"
    python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' \
        || die "Python 3.8 or newer is required; no 3x-ui files have been installed."
fi

TMP_DIR="$(mktemp -d)"
install -d -o root -g root -m 0700 /etc/x-ui
python3 "${HELPER}" prompt-credentials --output "${TMP_DIR}/egress-credentials.json"

if (( EXISTING_INSTALL == 0 )); then
    STAGE_DIR="$(mktemp -d /usr/local/.x-ui-stage.XXXXXX)"
    python3 "${HELPER}" generate-panel-credentials --output "${TMP_DIR}/install-result.env"
    # The generated values use only shell-safe alphanumeric characters.
    # shellcheck disable=SC1091
    source "${TMP_DIR}/install-result.env"
    [[ -n "${XUI_USERNAME:-}" && -n "${XUI_PASSWORD:-}" ]] || die "Could not generate panel credentials."

    printf 'Resolving the latest stable official Sanaei 3x-ui release...\n'
    release_json="${TMP_DIR}/release.json"
    curl --fail --silent --show-error --location --retry 3 \
        https://api.github.com/repos/MHSanaei/3x-ui/releases/latest -o "${release_json}"
    release_tag="$(jq -er '.tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' "${release_json}")" \
        || die "The official release API returned an invalid stable version."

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
    XRAY="/usr/local/x-ui/bin/xray-linux-${xray_arch}"
    python3 "${HELPER}" refresh-geodata --output-dir "${TMP_DIR}/geodata"
    cp -p "${panel_stage}/bin/geoip.dat" "${TMP_DIR}/geodata/geoip.dat"
    cp -p "${panel_stage}/bin/geosite.dat" "${TMP_DIR}/geodata/geosite.dat"

    mv -- "${panel_stage}" /usr/local/x-ui
    STAGE_DIR=""
    chmod 0755 /usr/local/x-ui/x-ui /usr/local/x-ui/x-ui.sh "${XRAY}"
    for binary in /usr/local/x-ui/bin/mtg-linux-*; do
        [[ -f "${binary}" ]] && chmod 0755 "${binary}"
    done
    install -o root -g root -m 0755 /usr/local/x-ui/x-ui.sh /usr/bin/x-ui
    install -o root -g root -m 0644 /usr/local/x-ui/x-ui.service.debian /etc/systemd/system/x-ui.service
    SERVICE_INSTALLED=1
    install -d -o root -g root -m 0755 /etc/systemd/system/x-ui.service.d
    systemctl daemon-reload
    systemctl enable x-ui
    systemctl start x-ui || die "3x-ui failed to start for first-run database initialization."
    for _ in $(seq 1 60); do
        [[ -s "${DB}" ]] && break
        sleep 1
    done
    [[ -s "${DB}" ]] || die "3x-ui did not create its database at ${DB}."
    systemctl is-active --quiet x-ui || die "3x-ui stopped during first-run initialization."
    BACKUP_DIR="/etc/x-ui/backups"
    install -d -o root -g root -m 0700 "${BACKUP_DIR}"
    initial_template_backup="${BACKUP_DIR}/xrayTemplateConfig-initial-$(date -u +%Y%m%dT%H%M%S%N).json"
    BACKUP_DB="$(python3 "${HELPER}" backup-db --db "${DB}" \
        --backup-dir "${BACKUP_DIR}" --template-output "${initial_template_backup}" | sed -n 's/^Database backup: //p')"
    [[ -s "${BACKUP_DB}" && -s "${initial_template_backup}" ]] || die "Could not back up the initial database before changing panel credentials."
    install -o root -g root -m 0600 "${TMP_DIR}/install-result.env" /etc/x-ui/install-result.env
    if ! /usr/local/x-ui/x-ui setting -username "${XUI_USERNAME}" -password "${XUI_PASSWORD}" >/dev/null 2>&1; then
        die "Could not set the generated panel login credentials."
    fi
    PANEL_SETTINGS_APPLIED=1
    systemctl stop x-ui || die "Could not stop x-ui before applying egress settings."
    systemctl is-active --quiet x-ui && die "3x-ui could not be stopped safely before configuration."
else
    python3 "${HELPER}" refresh-geodata --output-dir "${TMP_DIR}/geodata"
    cp -p /usr/local/x-ui/bin/geoip.dat "${TMP_DIR}/geodata/geoip.dat"
    cp -p /usr/local/x-ui/bin/geosite.dat "${TMP_DIR}/geodata/geosite.dat"
    install -d -o root -g root -m 0700 /etc/x-ui/backups
    BACKUP_DIR="$(mktemp -d /etc/x-ui/backups/egress-XXXXXX)"
    backup_managed_files
fi

python3 "${HELPER}" prepare-template --db "${DB}" \
    --credentials "${TMP_DIR}/egress-credentials.json" \
    --output "${TMP_DIR}/xray-candidate.json"
if ! XRAY_LOCATION_ASSET="${TMP_DIR}/geodata" "${XRAY}" run -test -c "${TMP_DIR}/xray-candidate.json"; then
    die "Xray rejected the candidate configuration; the database and managed files were not changed."
fi

if (( EXISTING_INSTALL == 1 )); then
    install -d -o root -g root -m 0700 /etc/x-ui/backups
    template_backup="/etc/x-ui/backups/xrayTemplateConfig-$(date -u +%Y%m%dT%H%M%S%N).json"
    BACKUP_DB="$(python3 "${HELPER}" backup-db --db "${DB}" \
        --backup-dir /etc/x-ui/backups --template-output "${template_backup}" | sed -n 's/^Database backup: //p')"
    [[ -s "${BACKUP_DB}" && -s "${template_backup}" ]] || die "Could not create the required database and template backup."
    if (( SERVICE_WAS_ACTIVE == 1 )); then
        systemctl stop "${SERVICE}" || die "Could not stop x-ui before applying egress settings."
        systemctl is-active --quiet "${SERVICE}" && die "Could not stop x-ui safely; no settings were changed."
    fi
fi

if (( EXISTING_INSTALL == 1 )); then
    FILES_APPLIED=1
fi
install -d -o root -g root -m 0755 "${ASSET_DIR}"
install -o root -g root -m 0644 "${TMP_DIR}/geodata/ads_geosite.dat" "${ASSET_DIR}/ads_geosite.dat"
install -o root -g root -m 0644 "${TMP_DIR}/geodata/telegram_geoip.dat" "${ASSET_DIR}/telegram_geoip.dat"
install -o root -g root -m 0644 "${TMP_DIR}/geodata/geoip.dat" "${ASSET_DIR}/geoip.dat"
install -o root -g root -m 0644 "${TMP_DIR}/geodata/geosite.dat" "${ASSET_DIR}/geosite.dat"
dropin="/etc/systemd/system/x-ui.service.d/20-egress-assets.conf"
if [[ ! -e "${dropin}" ]]; then
    install -d -o root -g root -m 0755 "$(dirname -- "${dropin}")"
    cat >"${dropin}" <<'EOF'
[Service]
Environment="XRAY_LOCATION_ASSET=/opt/xui-egress"
EOF
    chmod 0644 "${dropin}"
    systemctl daemon-reload
fi

python3 "${HELPER}" apply-template --db "${DB}" --candidate "${TMP_DIR}/xray-candidate.json"
APPLIED=1
install -o root -g root -m 0600 "${TMP_DIR}/egress-credentials.json" /etc/x-ui/egress-credentials.json

if (( EXISTING_INSTALL == 0 || SERVICE_WAS_ACTIVE == 1 )); then
    systemctl start x-ui || die "3x-ui failed to start with the new configuration."
    systemctl is-active --quiet x-ui || die "3x-ui is not active after applying settings."
    for _ in $(seq 1 30); do
        [[ -s /usr/local/x-ui/bin/config.json ]] && break
        sleep 1
    done
    [[ -s /usr/local/x-ui/bin/config.json ]] || die "3x-ui did not generate its runtime Xray configuration."
    if ! XRAY_LOCATION_ASSET="${ASSET_DIR}" "${XRAY}" run -test -c /usr/local/x-ui/bin/config.json; then
        die "Xray rejected the generated runtime configuration; the installer will restore its backup."
    fi
fi

SUCCESS=1
if (( EXISTING_INSTALL == 1 )); then
    printf '\nEgress settings applied to the existing Sanaei installation; no panel installer was run.\n'
    if (( SERVICE_WAS_ACTIVE == 0 )); then
        printf 'The x-ui service was inactive and remains stopped.\n'
    fi
else
    printf '\nInstallation completed: Sanaei 3x-ui %s\n' "${release_tag}"
    printf 'Panel login details are saved root-only in /etc/x-ui/install-result.env.\n'
fi
printf 'Proxy credentials are saved root-only in /etc/x-ui/egress-credentials.json.\n'
printf 'Database and template backups: /etc/x-ui/backups\n'
if (( EXISTING_INSTALL == 1 )); then
    printf 'Previous managed files and their manifest: %s\n' "${BACKUP_DIR}"
fi
printf 'Future inbound sniffing is not inherited automatically; see README.md.\n'
