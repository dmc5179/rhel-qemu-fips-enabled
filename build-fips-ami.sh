#!/usr/bin/env bash
# Purpose: Build an AWS AMI disk image with FIPS mode enabled from its first boot, using RHEL image
#          builder, on the FIPS-enabled RHEL 9 or RHEL 10 build VM made by prepare-fips-builder.sh
#          and set up by setup-image-builder-host.sh. Run it ON the build VM, as root.
#
# The blueprint only sets customizations.fips = true, so the image gets fips=1 on its kernel
# command line and the FIPS crypto policy before it ever boots. The blueprint adds no users and no
# login credentials: the ami image type already includes cloud-init, and logins come from
# cloud-init and the EC2 key pair.
#
# Tooling follows each release's documentation:
#   RHEL 9:  composer-cli / osbuild-composer: push + depsolve the blueprint, start the compose,
#            poll it, then download the image plus the logs and metadata tarballs
#   RHEL 10: image-builder CLI: one build command with the blueprint and the output directory
#
# Usage: sudo ./build-fips-ami.sh [--blueprint FILE] [--output-dir DIR] [--timeout MINUTES]

set -euo pipefail

# image-builder (RHEL 10) refuses to run without $HOME ("error: $HOME is not defined"), which is
# unset when the script runs from systemd-run or cron
export HOME="${HOME:-/root}"

BLUEPRINT=""
OUTPUT_DIR="/var/tmp/fips-ami"
TIMEOUT_MINUTES="90"

usage() {
  cat <<EOF
Usage: sudo $0 [options]

  --blueprint FILE   Blueprint TOML with customizations.fips = true.
                     Default: blueprints/rhel<MAJOR>-fips-ami.toml next to this script
  --output-dir DIR   Directory for the image, logs and checksum. Default: /var/tmp/fips-ami
  --timeout MINUTES  Give up waiting for the compose after this many minutes. Default: 90
  -h, --help         Show this help
EOF
}

# Find the disk image: the newest .raw/.ami/.img file of at least 100 MB in the output directory
# or a subdirectory (composer-cli and image-builder name and place the file differently, and the
# name has not been confirmed on a real build yet). No "| head": avoids SIGPIPE under pipefail.
pick_image() {
  local out="$1" list newest
  list="$(find "${out}" -maxdepth 3 -type f \( -name '*.raw' -o -name '*.ami' -o -name '*.img' \) \
          -size +100M -printf '%T@ %p\n' 2>/dev/null | sort -rn || true)"
  [[ -n "${list}" ]] || return 1
  newest="${list%%$'\n'*}"
  printf '%s\n' "${newest#* }"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --blueprint)  BLUEPRINT="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --timeout)    TIMEOUT_MINUTES="$2"; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "[ERROR] Unknown option: $1"; usage; exit 1 ;;
  esac
done

[[ "${TIMEOUT_MINUTES}" =~ ^[0-9]+$ && "${TIMEOUT_MINUTES}" -gt 0 ]] || \
  { echo "[ERROR] --timeout must be a positive number of minutes, got '${TIMEOUT_MINUTES}'"; exit 1; }
[[ -n "${OUTPUT_DIR}" ]] || { echo "[ERROR] --output-dir must not be empty"; exit 1; }

# 1. Pre-flight: root, host release, FIPS mode, blueprint, image builder tooling
[[ "$(id -u)" -eq 0 ]] || { echo "[ERROR] Run as root (sudo)"; exit 1; }
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID}" == "rhel" ]] || { echo "[ERROR] Not RHEL (ID=${ID})"; exit 1; }
MAJOR="${VERSION_ID%%.*}"
case "${MAJOR}" in
  9|10) ;;
  *) echo "[ERROR] Expected RHEL 9 or 10, found ${VERSION_ID}"; exit 1 ;;
esac
echo "==> RHEL ${VERSION_ID}"

[[ "$(cat /proc/sys/crypto/fips_enabled)" == "1" ]] || \
  { echo "[ERROR] The build VM is not in FIPS mode (/proc/sys/crypto/fips_enabled != 1)"; exit 1; }
grep -qw 'fips=1' /proc/cmdline || { echo "[ERROR] fips=1 is not on the kernel command line"; exit 1; }
echo "==> Build VM is in FIPS mode"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${BLUEPRINT}" ]]; then
  BLUEPRINT="${SCRIPT_DIR}/blueprints/rhel${MAJOR}-fips-ami.toml"
fi
[[ -f "${BLUEPRINT}" ]] || { echo "[ERROR] Blueprint ${BLUEPRINT} not found"; exit 1; }
BLUEPRINT_TEXT="$(cat "${BLUEPRINT}")"
grep -qE '^[[:space:]]*fips[[:space:]]*=[[:space:]]*true' <<<"${BLUEPRINT_TEXT}" || \
  { echo "[ERROR] ${BLUEPRINT} does not set 'fips = true' in [customizations]"; exit 1; }
# Capture into a variable first: with pipefail, piping into "grep -q" can fail when grep exits
# early and the producer gets SIGPIPE
BLUEPRINT_NAME="$(sed -n '/^[[:space:]]*name[[:space:]]*=[[:space:]]*"/{s/^[^"]*"\([^"]*\)".*/\1/p;q}' <<<"${BLUEPRINT_TEXT}")"
[[ -n "${BLUEPRINT_NAME}" ]] || { echo "[ERROR] Could not read 'name' from ${BLUEPRINT}"; exit 1; }
echo "==> Blueprint ${BLUEPRINT_NAME} (${BLUEPRINT}) sets fips = true"

if [[ "${MAJOR}" == 9 ]]; then
  command -v composer-cli >/dev/null || \
    { echo "[ERROR] composer-cli is not installed (run setup-image-builder-host.sh)"; exit 1; }
  systemctl is-active --quiet osbuild-composer.socket || \
    { echo "[ERROR] osbuild-composer.socket is not active (run setup-image-builder-host.sh)"; exit 1; }
  echo "==> composer-cli present; osbuild-composer.socket active"
else
  command -v image-builder >/dev/null || \
    { echo "[ERROR] image-builder is not installed (run setup-image-builder-host.sh)"; exit 1; }
  echo "==> image-builder present"
fi

mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"

if [[ "${MAJOR}" == 9 ]]; then
  # 2. RHEL 9: push and depsolve the blueprint (composer-cli / osbuild-composer)
  composer-cli blueprints push "${BLUEPRINT}"
  echo "==> Pushed ${BLUEPRINT_NAME}; depsolving"
  composer-cli blueprints depsolve "${BLUEPRINT_NAME}"

  # 3. RHEL 9: start the ami compose and capture its UUID from the output
  START_OUTPUT="$(composer-cli compose start "${BLUEPRINT_NAME}" ami)"
  echo "${START_OUTPUT}"
  COMPOSE_UUID="$(grep -m1 -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' <<<"${START_OUTPUT}" || true)"
  [[ -n "${COMPOSE_UUID}" ]] || { echo "[ERROR] Could not find a compose UUID in the start output"; exit 1; }
  echo "==> Compose ${COMPOSE_UUID} started"

  # 4. RHEL 9: poll compose info every 30 s until FINISHED or FAILED
  #    (composer-cli v35 has no 'compose status UUID': it is an unknown command there, and it
  #    exits 0 even on errors, so exit codes cannot be used; parse the status word instead)
  BUILD_START="$(date +%s)"
  DEADLINE=$(( BUILD_START + TIMEOUT_MINUTES * 60 ))
  echo "==> Waiting for the compose (timeout: ${TIMEOUT_MINUTES} minutes)"
  while :; do
    INFO_LINE="$(composer-cli compose info "${COMPOSE_UUID}" 2>/dev/null || true)"
    COMPOSE_STATUS="$(grep -m1 -oE 'WAITING|RUNNING|FINISHED|FAILED' <<<"${INFO_LINE}" || true)"
    case "${COMPOSE_STATUS}" in
      FINISHED)
        echo "==> Compose ${COMPOSE_UUID} FINISHED"
        break
        ;;
      FAILED)
        echo "[ERROR] Compose ${COMPOSE_UUID} FAILED; compose log follows"
        composer-cli compose log "${COMPOSE_UUID}" || true
        exit 1
        ;;
    esac
    if [[ "$(date +%s)" -ge "${DEADLINE}" ]]; then
      echo "[ERROR] Timed out after ${TIMEOUT_MINUTES} minutes (last status: ${COMPOSE_STATUS:-unknown})"
      echo "        Check it later with: composer-cli compose info ${COMPOSE_UUID}"
      exit 1
    fi
    echo "==> Compose status: ${COMPOSE_STATUS:-unknown} (elapsed $(( $(date +%s) - BUILD_START )) s); next check in 30 s"
    sleep 30
  done

  # 5. RHEL 9: download the image, logs tarball and metadata tarball into the output directory
  echo "==> Downloading image, logs and metadata to ${OUTPUT_DIR}"
  (
    cd "${OUTPUT_DIR}"
    composer-cli compose image "${COMPOSE_UUID}"
    composer-cli compose logs "${COMPOSE_UUID}"
    composer-cli compose metadata "${COMPOSE_UUID}"
  )
else
  # 6. RHEL 10: build with the image-builder CLI. Flag names verified against
  #    'image-builder build --help' on RHEL 10.3:
  #      Usage: image-builder build <image-type> [flags]
  #      --blueprint string    filename of a blueprint to customize an image
  #      --output-dir string   Put output into the specified directory
  echo "==> Building the ami image with image-builder (this runs osbuild locally; takes a while)"
  image-builder build ami --blueprint "${BLUEPRINT}" --output-dir "${OUTPUT_DIR}"
fi

# 7. Report the image: path, size, sha256 (+ FILE.sha256), qemu-img info, next step
IMAGE_PATH="$(pick_image "${OUTPUT_DIR}")" || \
  { echo "[ERROR] No disk image (.raw/.ami/.img, >= 100 MB) found under ${OUTPUT_DIR}"; ls -lR "${OUTPUT_DIR}"; exit 1; }
echo "==> Image: ${IMAGE_PATH}"
echo "==> Size: $(du -h "${IMAGE_PATH}" | cut -f1) ($(stat -c '%s' "${IMAGE_PATH}") bytes)"
echo "==> SHA-256 (also written to ${IMAGE_PATH}.sha256):"
sha256sum "${IMAGE_PATH}" | tee "${IMAGE_PATH}.sha256"
if command -v qemu-img >/dev/null 2>&1; then
  echo "==> qemu-img info"
  qemu-img info "${IMAGE_PATH}"
fi
echo "==> Next step: copy the image to your workstation with scp, then import it to AWS:"
echo "    scp <build-vm>:${IMAGE_PATH} ."
