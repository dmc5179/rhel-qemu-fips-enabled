#!/usr/bin/env bash
# Purpose: Prepare a FIPS-enabled RHEL 9 or RHEL 10 VM (made with prepare-fips-builder.sh) to run
#          RHEL image builder. Run it ON the VM, as root, after registering with RHSM.
#
# Tools follow each release's documentation:
#   RHEL 9:  osbuild-composer + composer-cli (Composing a customized RHEL system image, ch. 2 and 8)
#   RHEL 10: image-builder CLI ("Enable FIPS mode with RHEL image builder"); RHEL 10 image builder
#            requires the host to run in FIPS mode
#
# Usage: sudo ./setup-image-builder-host.sh [--add-user USER]

set -euo pipefail

ADD_USER=""
MIN_FREE_GB=20

usage() {
  cat <<EOF
Usage: sudo $0 [--add-user USER]

  --add-user USER   RHEL 9: add USER to the weldr group so it can run composer-cli without sudo
  -h, --help        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --add-user) ADD_USER="$2"; shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "[ERROR] Unknown option: $1"; usage; exit 1 ;;
  esac
done

# 1. Pre-flight checks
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

if [[ "$(cat /proc/sys/crypto/fips_enabled)" != "1" ]]; then
  echo "[ERROR] FIPS mode is not enabled (/proc/sys/crypto/fips_enabled != 1)"; exit 1
fi
grep -qw 'fips=1' /proc/cmdline || { echo "[ERROR] fips=1 is not on the kernel command line"; exit 1; }
echo "==> FIPS mode enabled"

if ! subscription-manager status >/dev/null 2>&1 && ! subscription-manager identity >/dev/null 2>&1; then
  echo "[ERROR] Not registered. Run: subscription-manager register"; exit 1
fi
ENABLED_REPOS="$(dnf -q repolist --enabled 2>/dev/null | awk 'NR>1{print $1}')"
for repo in "rhel-${MAJOR}-for-x86_64-baseos-rpms" "rhel-${MAJOR}-for-x86_64-appstream-rpms"; do
  grep -qx "${repo}" <<<"${ENABLED_REPOS}" || { echo "[ERROR] Repository ${repo} is not enabled"; exit 1; }
done
echo "==> Registered; BaseOS and AppStream enabled"

FREE_GB="$(df --output=avail -BG /var | tail -1 | tr -dc '0-9')"
if [[ "${FREE_GB}" -lt "${MIN_FREE_GB}" ]]; then
  echo "[ERROR] Only ${FREE_GB} GB free in /var; image builder needs at least ${MIN_FREE_GB} GB"; exit 1
fi
echo "==> ${FREE_GB} GB free in /var"

# 2. Install and enable image builder
if [[ "${MAJOR}" == 9 ]]; then
  dnf -y install osbuild-composer composer-cli
  systemctl enable --now osbuild-composer.socket
  if [[ -n "${ADD_USER}" ]]; then
    usermod -aG weldr "${ADD_USER}"
    echo "==> Added ${ADD_USER} to the weldr group (log in again to use it)"
  fi
else
  dnf -y install image-builder
  [[ -z "${ADD_USER}" ]] || echo "[WARNING] --add-user only applies to RHEL 9 (composer-cli); ignored"
fi

# 3. Verify
echo "==> Verifying"
if [[ "${MAJOR}" == 9 ]]; then
  rpm -q osbuild-composer weldr-client osbuild   # composer-cli is provided by weldr-client
  composer-cli status show
  # Capture first: with pipefail, "cmd | grep -q" can fail when grep exits early and cmd gets SIGPIPE
  TYPES="$(composer-cli compose types)"
  grep -qx 'ami' <<<"${TYPES}" || { echo "[ERROR] composer-cli does not offer the ami image type"; exit 1; }
else
  rpm -q image-builder osbuild
  image-builder version
  # The subcommand is "list" in newer releases and "list-images" in older ones
  TYPES="$(image-builder list 2>/dev/null || image-builder list-images 2>/dev/null || true)"
  grep -qE "^rhel-${VERSION_ID}[[:space:]]+type:ami([[:space:]]|$)" <<<"${TYPES}" || \
    { echo "[ERROR] image-builder does not list an ami image type for rhel-${VERSION_ID}"; exit 1; }
fi
echo "==> Image builder ready on RHEL ${VERSION_ID}; ami image type available"
