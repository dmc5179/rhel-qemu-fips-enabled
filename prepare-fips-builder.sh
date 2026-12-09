#!/usr/bin/env bash
# Purpose: Turn a Red Hat RHEL 9 or RHEL 10 KVM guest image (rhel-X.Y-x86_64-kvm.qcow2) into an
#          image-builder VM disk that is in FIPS mode from its very first boot, and optionally
#          define (not start) a libvirt VM for it on qemu:///system so it shows up in virt-manager.
#
# The image is edited offline with guestfish; the RHEL guest never boots during preparation.
# guestfish is used instead of virt-customize because virt-customize also writes a machine ID and a
# random seed generated on the (non-FIPS) build workstation. The KVM images ship with an empty
# /etc/machine-id, and this script keeps it that way, so the VM creates its own at first boot.
#
# What it changes (the offline equivalent of installing with fips=1):
#   - kernel arguments: fips=1, plus boot=UUID=<uuid> when /boot is a separate partition
#     (grubby updates the BLS entries, /etc/kernel/cmdline and /etc/default/grub)
#   - crypto policy: FIPS (update-crypto-policies --no-reload --set FIPS)
#   - /etc/dracut.conf.d/40-fips.conf so future kernels keep the FIPS dracut module
#     (the shipped initramfs already contains it: generic, non-hostonly dracut)
#   - RHEL 9 only: /etc/system-fips (read by fips-mode-setup --check)
#   - cloud-init NoCloud seed in /var/lib/cloud/seed/nocloud: hostname and an SSH key for cloud-user
#   - SELinux relabel of the changed trees
#
# Usage: ./prepare-fips-builder.sh --source ~/Downloads/rhel-9.9-x86_64-kvm.qcow2 \
#          --name rhel-9.9-fips-builder [--ssh-key ~/.ssh/id_rsa.pub] [--disk-size 60G] [--define]

set -euo pipefail

SOURCE=""
NAME=""
SSH_KEY="${HOME}/.ssh/id_rsa.pub"
DISK_SIZE="60G"
POOL="default"
DEFINE=0
MEMORY=4096
VCPUS=2

usage() {
  cat <<EOF
Usage: $0 --source FILE --name NAME [options]

  --source FILE     Red Hat KVM guest image (rhel-9.x or rhel-10.x x86_64 kvm qcow2). Not modified.
  --name NAME       VM and disk name, e.g. rhel-9.9-fips-builder
  --ssh-key FILE    Public key for cloud-user (RSA or ECDSA; FIPS sshd refuses ed25519).
                    Default: ~/.ssh/id_rsa.pub
  --disk-size SIZE  Virtual disk size (cloud-init grows the root at first boot). Default: 60G
  --pool NAME       qemu:///system storage pool for the disk. Default: default
  --define          Also define (not start) the VM on qemu:///system
  -h, --help        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source)    SOURCE="$2"; shift 2 ;;
    --name)      NAME="$2"; shift 2 ;;
    --ssh-key)   SSH_KEY="$2"; shift 2 ;;
    --disk-size) DISK_SIZE="$2"; shift 2 ;;
    --pool)      POOL="$2"; shift 2 ;;
    --define)    DEFINE=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "[ERROR] Unknown option: $1"; usage; exit 1 ;;
  esac
done

# 1. Check inputs
[[ -n "${SOURCE}" && -n "${NAME}" ]] || { usage; exit 1; }
[[ -f "${SOURCE}" ]] || { echo "[ERROR] ${SOURCE} not found"; exit 1; }
[[ -f "${SSH_KEY}" ]] || { echo "[ERROR] SSH public key ${SSH_KEY} not found"; exit 1; }
for tool in guestfish qemu-img virsh ssh-keygen; do
  command -v "${tool}" >/dev/null || { echo "[ERROR] ${tool} not installed"; exit 1; }
done
KEY_TYPE="$(ssh-keygen -lf "${SSH_KEY}" | awk '{print $NF}')"
case "${KEY_TYPE}" in
  "(RSA)"|"(ECDSA)") ;;
  *) echo "[ERROR] ${SSH_KEY} is ${KEY_TYPE}; FIPS sshd accepts only RSA or ECDSA keys"; exit 1 ;;
esac

POOL_DIR="$(virsh -c qemu:///system pool-dumpxml "${POOL}" | sed -n 's:.*<path>\(.*\)</path>.*:\1:p')"
[[ -d "${POOL_DIR}" && -w "${POOL_DIR}" ]] || { echo "[ERROR] Pool ${POOL} path '${POOL_DIR}' is not a writable directory"; exit 1; }
DISK="${POOL_DIR}/${NAME}.qcow2"
[[ ! -e "${DISK}" ]] || { echo "[ERROR] ${DISK} already exists; remove it first"; exit 1; }
if [[ "${DEFINE}" -eq 1 ]] && virsh -c qemu:///system dominfo "${NAME}" >/dev/null 2>&1; then
  echo "[ERROR] VM ${NAME} is already defined on qemu:///system"; exit 1
fi

# 2. Copy the image (the source stays untouched) and grow the virtual disk
echo "==> Copying ${SOURCE} -> ${DISK}"
cp --sparse=always "${SOURCE}" "${DISK}"
qemu-img resize -q "${DISK}" "${DISK_SIZE}"

# 3. Inspect: RHEL major version, separate /boot and its UUID
VERSION_ID="$(guestfish --ro -a "${DISK}" -i cat /etc/os-release | sed -n 's/^VERSION_ID="\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p')"
MAJOR="${VERSION_ID%%.*}"
case "${MAJOR}" in
  9|10) ;;
  *) echo "[ERROR] Expected RHEL 9 or 10, found major version '${MAJOR}'"; rm -f "${DISK}"; exit 1 ;;
esac
BOOT_DEV="$(guestfish --ro -a "${DISK}" -i mountpoints | awk -F': ' '$2=="/boot"{print $1}')"
FIPS_ARGS="fips=1"
if [[ -n "${BOOT_DEV}" ]]; then
  BOOT_UUID="$(guestfish --ro -a "${DISK}" run : vfs-uuid "${BOOT_DEV}")"
  FIPS_ARGS="fips=1 boot=UUID=${BOOT_UUID}"
fi
echo "==> RHEL ${VERSION_ID}; separate /boot: ${BOOT_DEV:-no}; kernel args to add: ${FIPS_ARGS}"

# 4. Edit offline
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
printf 'instance-id: %s\nlocal-hostname: %s\n' "${NAME}" "${NAME}" > "${WORK}/meta-data"
{
  echo "#cloud-config"
  echo "ssh_authorized_keys:"
  echo "  - $(cat "${SSH_KEY}")"
} > "${WORK}/user-data"

echo "==> Configuring FIPS and the cloud-init seed (guest does not boot)"
guestfish --rw -a "${DISK}" -i <<EOF
command "grubby --update-kernel=ALL --args='${FIPS_ARGS}'"
command "update-crypto-policies --no-reload --set FIPS"
write /etc/dracut.conf.d/40-fips.conf "# turn on fips module\nadd_dracutmodules+=\" fips \"\n"
mkdir-p /var/lib/cloud/seed/nocloud
upload ${WORK}/meta-data /var/lib/cloud/seed/nocloud/meta-data
upload ${WORK}/user-data /var/lib/cloud/seed/nocloud/user-data
EOF
if [[ "${MAJOR}" == 9 ]]; then
  guestfish --rw -a "${DISK}" -i <<'EOF'
write /etc/system-fips "# FIPS module installation complete\n"
EOF
fi
guestfish --rw -a "${DISK}" -i <<'EOF'
selinux-relabel /etc/selinux/targeted/contexts/files/file_contexts /etc
selinux-relabel /etc/selinux/targeted/contexts/files/file_contexts /var/lib/cloud
selinux-relabel /etc/selinux/targeted/contexts/files/file_contexts /boot
EOF

# 5. Verify offline
echo "==> Verifying"
VERIFY="$(guestfish --ro -a "${DISK}" -i <<'EOF'
sh "grep -h '^options' /boot/loader/entries/*.conf"
cat /etc/kernel/cmdline
cat /etc/crypto-policies/config
sh "wc -c < /etc/machine-id"
sh "test -e /var/lib/systemd/random-seed && echo random-seed-present || echo random-seed-absent"
sh "ls -Z /etc/dracut.conf.d/40-fips.conf /var/lib/cloud/seed/nocloud/user-data"
EOF
)"
echo "${VERIFY}"
FAIL=0
[[ "$(grep -c '^options .*fips=1' <<<"${VERIFY}")" -ge 1 ]] || { echo "[ERROR] fips=1 missing from boot entries"; FAIL=1; }
grep -qx 'FIPS' <<<"${VERIFY}" || { echo "[ERROR] crypto policy is not FIPS"; FAIL=1; }
grep -qx '0' <<<"${VERIFY}" || { echo "[ERROR] /etc/machine-id is not empty"; FAIL=1; }
grep -q 'random-seed-absent' <<<"${VERIFY}" || { echo "[ERROR] a random seed was written"; FAIL=1; }
[[ "${FAIL}" -eq 0 ]] || exit 1
virsh -c qemu:///system pool-refresh "${POOL}" >/dev/null

# 6. Optionally define (not start) the VM on qemu:///system
if [[ "${DEFINE}" -eq 1 ]]; then
  echo "==> Defining VM ${NAME} on qemu:///system (not started)"
  virt-install --connect qemu:///system --print-xml --import --name "${NAME}" \
    --memory "${MEMORY}" --vcpus "${VCPUS}" --osinfo "rhel${MAJOR}-unknown" --boot uefi \
    --disk "path=${DISK},bus=virtio" --network network=default --graphics spice \
    --serial pty --noautoconsole > "${WORK}/${NAME}.xml"
  virsh -c qemu:///system define "${WORK}/${NAME}.xml"
fi

echo "==> Done: ${DISK} (never booted)"
