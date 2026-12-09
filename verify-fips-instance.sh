#!/usr/bin/env bash
# Purpose: Verify over SSH that an instance launched from the imported FIPS AMI is in FIPS mode
#          FROM ITS FIRST BOOT: exactly one boot in the journal, fips=1 on the kernel command
#          line, fips_enabled=1, the FIPS crypto policy, "fips mode: enabled" in the kernel log,
#          the OpenSSL FIPS provider active, MD5 refused, no failed units, cloud-init done,
#          SELinux enforcing. Exits 1 if any check fails.
#
# Run on the workstation. The test instance itself is launched by the user (EC2 console or CLI)
# from the AMI made by import-ami.sh, with an EC2 key pair whose private key is passed via --key.
#
# Usage: ./verify-fips-instance.sh --host HOST --key FILE [--user USER]

set -euo pipefail

HOST=""
SSH_USER="ec2-user"
KEY=""
SSH_CONNECT_TIMEOUT=15

usage() {
  cat <<EOF
Usage: $0 --host HOST --key FILE [options]

  --host HOST     Instance hostname or IP address (required)
  --key FILE      SSH private key matching the EC2 key pair (required)
  --user USER     SSH user. Default: ec2-user (AMIs built by image builder may use
                  ec2-user or cloud-user; override with this option)
  -h, --help      Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host)  HOST="$2"; shift 2 ;;
    --key)   KEY="$2"; shift 2 ;;
    --user)  SSH_USER="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ERROR] Unknown option: $1"; usage; exit 1 ;;
  esac
done

[[ -n "${HOST}" ]] || { echo "[ERROR] --host is required"; usage; exit 1; }
[[ -n "${KEY}" ]]  || { echo "[ERROR] --key is required"; usage; exit 1; }
[[ -f "${KEY}" ]]  || { echo "[ERROR] SSH key ${KEY} not found"; exit 1; }

KNOWN_HOSTS="${XDG_RUNTIME_DIR:-/tmp}/rhel-qemu-fips-aws-known-hosts"
touch "${KNOWN_HOSTS}"
chmod 600 "${KNOWN_HOSTS}"

SSH_OPTS=(-i "${KEY}"
  -o BatchMode=yes
  -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new
  -o UserKnownHostsFile="${KNOWN_HOSTS}"
  -o ConnectTimeout="${SSH_CONNECT_TIMEOUT}")

# Remote check script: emits one line per check, parsed locally:
#   RESULT|name|0_or_1|detail   PASS when 0, FAIL when 1
#   SKIP|name|reason            not counted either way
#   INFO|text                   informational output
REMOTE_SCRIPT="$(mktemp)"
trap 'rm -f "${REMOTE_SCRIPT}"' EXIT
cat > "${REMOTE_SCRIPT}" <<'REMOTE_CHECKS'
emit_result() { printf 'RESULT|%s|%s|%s\n' "$1" "$2" "$3"; }
emit_skip()   { printf 'SKIP|%s|-|%s\n' "$1" "$2"; }
emit_info()   { printf 'INFO|%s\n' "$1"; }
oneline()     { tr '\n' ' ' <<<"$1"; }

# OS identity (PRETTY_NAME and kernel version are reported, not checked)
# shellcheck disable=SC1091
. /etc/os-release 2>/dev/null || true
emit_info "os: ${PRETTY_NAME:-unknown}"
emit_info "kernel: $(uname -r)"
MAJOR="${VERSION_ID%%.*}"

# 1. fips=1 on the kernel command line (set before first boot, not by a later reboot)
CMDLINE="$(cat /proc/cmdline 2>/dev/null || true)"
if grep -qw 'fips=1' <<<"${CMDLINE}"; then
  emit_result cmdline_fips 0 "kernel cmdline contains fips=1"
else
  emit_result cmdline_fips 1 "kernel cmdline lacks fips=1: ${CMDLINE}"
fi

# 2. /proc/sys/crypto/fips_enabled == 1
FIPS_ENABLED="$(cat /proc/sys/crypto/fips_enabled 2>/dev/null || echo missing)"
if [[ "${FIPS_ENABLED}" == "1" ]]; then
  emit_result fips_enabled 0 "/proc/sys/crypto/fips_enabled = 1"
else
  emit_result fips_enabled 1 "/proc/sys/crypto/fips_enabled = ${FIPS_ENABLED} (expected 1)"
fi

# 3. system-wide crypto policy is FIPS
POLICY="$(update-crypto-policies --show 2>/dev/null || echo unavailable)"
if [[ "${POLICY}" == "FIPS" ]]; then
  emit_result crypto_policy 0 "update-crypto-policies --show: FIPS"
else
  emit_result crypto_policy 1 "update-crypto-policies --show: ${POLICY} (expected FIPS)"
fi

# 4. fips-mode-setup --check on RHEL 9; the tool is absent on RHEL 10, where it is skipped
if [[ "${MAJOR}" == "9" ]]; then
  if command -v fips-mode-setup >/dev/null 2>&1; then
    FMS_OUT="$(fips-mode-setup --check 2>&1 || true)"
    if [[ "${FMS_OUT}" == *"FIPS mode is enabled."* ]]; then
      emit_result fips_mode_setup 0 "$(oneline "${FMS_OUT}")"
    else
      emit_result fips_mode_setup 1 "$(oneline "${FMS_OUT}")"
    fi
  else
    emit_result fips_mode_setup 1 "fips-mode-setup not found on RHEL 9"
  fi
else
  emit_skip fips_mode_setup "fips-mode-setup is absent on RHEL ${MAJOR} (expected)"
fi

# 5. exactly one boot: a fresh instance must still be in its first boot. RHEL's journalctl has
#    no --no-legend, so count only boot-entry lines (index + 32-hex boot ID); that also drops
#    the header line some versions print
BOOTS_RAW="$(sudo -n journalctl --list-boots --no-pager 2>&1 || true)"
BOOT_COUNT="$(awk '/^[[:space:]]*-?[0-9]+[[:space:]]+[0-9a-f]{32}([[:space:]]|$)/ {n++} END {print n+0}' <<<"${BOOTS_RAW}")"
if [[ "${BOOT_COUNT}" == "1" ]]; then
  emit_result single_boot 0 "journalctl --list-boots shows exactly 1 boot"
else
  emit_result single_boot 1 "journalctl --list-boots shows ${BOOT_COUNT} boots (expected 1): $(oneline "${BOOTS_RAW}")"
fi

# 6. the kernel log for this boot announces FIPS mode
KLOG="$(sudo -n journalctl -k -b --no-pager 2>&1 || true)"
if grep -q 'fips mode: enabled' <<<"${KLOG}"; then
  emit_result kernel_fips_log 0 "journalctl -k -b contains 'fips mode: enabled'"
else
  emit_result kernel_fips_log 1 "no 'fips mode: enabled' in journalctl -k -b (last lines: $(oneline "${KLOG: -200}"))"
fi

# 7. the OpenSSL FIPS provider is present and active
PROV_OUT="$(openssl list -providers 2>&1 || true)"
FIPS_STATUS="$(awk '$1 == "fips" {f=1; next} f && /status:/ {print $2; exit}' <<<"${PROV_OUT}")"
if [[ "${FIPS_STATUS}" == "active" ]]; then
  emit_result openssl_fips_provider 0 "openssl list -providers: fips provider active"
else
  emit_result openssl_fips_provider 1 "fips provider not active (providers: $(oneline "${PROV_OUT}"))"
fi

# 8. MD5 must be refused by OpenSSL in FIPS mode
if openssl md5 >/dev/null 2>&1 <<<"fips-selftest"; then
  emit_result openssl_md5_refused 1 "openssl md5 unexpectedly succeeded"
else
  emit_result openssl_md5_refused 0 "openssl md5 refused (as required in FIPS mode)"
fi

# 9. host key types: informational only (FIPS sshd refuses ed25519; RSA/ECDSA are fine)
HK_TYPES=""
for f in /etc/ssh/ssh_host_*_key.pub; do
  [[ -e "${f}" ]] || continue
  hk="$(basename "${f}")"
  hk="${hk#ssh_host_}"
  HK_TYPES="${HK_TYPES} ${hk%_key.pub}"
done
emit_info "host key types:${HK_TYPES:- none found}"

# 10. no failed systemd units
FAILED_RAW="$(systemctl --failed --no-legend --no-pager 2>&1 || true)"
FAILED_COUNT="$(awk 'NF {n++} END {print n+0}' <<<"${FAILED_RAW}")"
if [[ "${FAILED_COUNT}" == "0" ]]; then
  emit_result failed_units 0 "systemctl --failed: 0 units"
else
  emit_result failed_units 1 "systemctl --failed: ${FAILED_COUNT} unit(s): $(oneline "${FAILED_RAW}")"
fi

# 11. cloud-init finished
CI_OUT="$(cloud-init status 2>&1 || true)"
if [[ "${CI_OUT}" == *"done"* ]]; then
  emit_result cloud_init_done 0 "cloud-init status: $(oneline "${CI_OUT}")"
else
  emit_result cloud_init_done 1 "cloud-init status: $(oneline "${CI_OUT}") (expected done)"
fi

# 12. SELinux is enforcing
SE_OUT="$(getenforce 2>/dev/null || echo unavailable)"
if [[ "${SE_OUT}" == "Enforcing" ]]; then
  emit_result selinux_enforcing 0 "getenforce: Enforcing"
else
  emit_result selinux_enforcing 1 "getenforce: ${SE_OUT} (expected Enforcing)"
fi

exit 0
REMOTE_CHECKS

# 13. Run the checks in ONE ssh session and print the results
echo "==> Checking ${SSH_USER}@${HOST} (first-boot FIPS verification)"
REMOTE_OUT=""
if ! REMOTE_OUT="$(ssh "${SSH_OPTS[@]}" "${SSH_USER}@${HOST}" 'bash -s' < "${REMOTE_SCRIPT}")"; then
  echo "[ERROR] Could not run the checks over SSH on ${SSH_USER}@${HOST}"
  echo "        (wrong --user or --key? security group open on port 22? instance running?)"
  exit 1
fi

FAILED=0
PASSED=0
SKIPPED=0
while IFS='|' read -r KIND NAME STATUS DETAIL; do
  case "${KIND}" in
    RESULT)
      if [[ "${STATUS}" == "0" ]]; then
        printf '[PASS] %-22s %s\n' "${NAME}" "${DETAIL}"
        PASSED=$((PASSED + 1))
      else
        printf '[FAIL] %-22s %s\n' "${NAME}" "${DETAIL}"
        FAILED=$((FAILED + 1))
      fi
      ;;
    SKIP)
      printf '[SKIP] %-22s %s\n' "${NAME}" "${DETAIL}"
      SKIPPED=$((SKIPPED + 1))
      ;;
    INFO)
      printf '==> %s\n' "${NAME}"
      ;;
  esac
done <<<"${REMOTE_OUT}"

echo "==> ${PASSED} passed, ${FAILED} failed, ${SKIPPED} skipped"
if [[ "${FAILED}" -gt 0 ]]; then
  echo "[ERROR] ${FAILED} check(s) FAILED: the instance is not (fully) in FIPS mode"
  exit 1
fi
echo "==> All FIPS checks passed"
