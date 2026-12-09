# rhel-qemu-fips-enabled

Turn Red Hat's RHEL 9 and RHEL 10 KVM guest images (`rhel-X.Y-x86_64-kvm.qcow2`) into QEMU/libvirt
VMs that run in FIPS mode from their **first boot**: `fips=1` is on the kernel command line before
the guest ever starts.

The image is edited offline with `guestfish`; the guest never boots during preparation. Your
downloaded image is copied, not modified.

## What the script changes

| Change | RHEL 9 | RHEL 10 |
|---|---|---|
| Kernel arguments (BLS entries, `/etc/kernel/cmdline`, `/etc/default/grub`, via `grubby`) | `fips=1 boot=UUID=<boot partition>` (separate `/boot`) | `fips=1` |
| Crypto policy | `FIPS` | `FIPS` |
| `/etc/dracut.conf.d/40-fips.conf` (future kernels keep the FIPS dracut module; the shipped initramfs already has it) | yes | yes |
| `/etc/system-fips` (read by `fips-mode-setup --check`) | yes | n/a |
| cloud-init NoCloud seed: hostname, SSH key for `cloud-user` | yes | yes |
| SELinux relabel of the changed trees | yes | yes |

It uses `guestfish` rather than `virt-customize`, because `virt-customize` also writes a machine ID
and random seed generated on the (non-FIPS) workstation. The KVM images ship with an empty
`/etc/machine-id`; the script keeps it empty and checks that no random seed was written.

## Requirements

- Fedora or RHEL workstation with libvirt, `guestfs-tools` (guestfish), `qemu-img`, `virt-install`
- A writable `qemu:///system` storage pool (default: `default`)
- RHEL KVM guest images from the Red Hat Customer Portal
- An RSA or ECDSA SSH public key (FIPS sshd refuses ed25519)

## Usage

```bash
./prepare-fips-builder.sh --source ~/Downloads/rhel-9.9-x86_64-kvm.qcow2  --name rhel-9.9-fips  --define
./prepare-fips-builder.sh --source ~/Downloads/rhel-10.3-x86_64-kvm.qcow2 --name rhel-10.3-fips --define
```

`--define` registers the VM on `qemu:///system` (visible in virt-manager) without starting it.
Options: `--ssh-key FILE` (default `~/.ssh/id_rsa.pub`), `--disk-size` (default `60G`; cloud-init
grows the root at first boot), `--pool`. Log in as `cloud-user`.

## Verify after first boot

```bash
cat /proc/cmdline                      # contains fips=1
cat /proc/sys/crypto/fips_enabled      # 1
update-crypto-policies --show          # FIPS
fips-mode-setup --check                # RHEL 9: FIPS mode is enabled.
journalctl --list-boots                # one boot
openssl list -providers                # fips provider active
journalctl -b | grep -E 'fips-(boot|noboot)'
```

Tested with `rhel-9.9-x86_64-kvm.qcow2` and `rhel-10.3-x86_64-kvm.qcow2`: both booted with
`fips=1`, `fips_enabled=1`, the FIPS crypto policy, the OpenSSL FIPS provider active and MD5 refused.
