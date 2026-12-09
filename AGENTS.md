# AGENTS.md

Guidance for AI coding agents (and humans) working in **rhel-qemu-fips-enabled**.

## Purpose

Produce package-mode (not image mode) RHEL 9 and RHEL 10 AWS AMIs that run in FIPS mode from their
**first boot**: `fips=1` is on the kernel command line before the instance ever starts. First use:
Satellite 6.20 FIPS testing (Satellite 6.20 doesn't support RHEL 9 or 10 image mode hosts).

**The requirement is strict:** if `fips=1` isn't present at first boot, the system counts as
unsupported, on RHEL 9 as well as RHEL 10, whatever the docs say about switching later. So EC2
user-data, `fips-mode-setup --enable`, `grubby` after boot, or cloning a switched instance never
qualify. EC2 can't pass kernel arguments at launch, so the AMI itself must carry `fips=1`.

## Flow

| Step | Script | Runs on |
|---|---|---|
| 1. Builder VM from Red Hat's `rhel-X.Y-x86_64-kvm.qcow2`, FIPS set offline before first boot | `prepare-fips-builder.sh` | workstation (libvirt `qemu:///system`) |
| 2. Install image builder | `setup-image-builder-host.sh` | builder VM, root, after `subscription-manager register` |
| 3. Build the AMI disk image (blueprint `fips = true`) | `build-fips-ami.sh` + `blueprints/` | builder VM, root |
| 4. Copy the raw image back (sparse: `ssh 'sudo tar -cSf - …' \| tar -xSf -`) | manual | workstation |
| 5. One-time bucket + `vmimport` role | `setup-aws-import.sh` | workstation |
| 6. Import as a private AMI | `import-ami.sh` | workstation |
| 7. Check an instance launched from it | `verify-fips-instance.sh` | workstation |

The builder VM's release decides the AMI's release (image builder builds its host's distro).

## Conventions and constraints

- **Tools per release follow Red Hat's docs:** RHEL 9 uses `osbuild-composer` + `composer-cli`
  (from the `weldr-client` package; `rpm -q composer-cli` fails). RHEL 10 uses the `image-builder`
  CLI, which requires the host to be in FIPS mode (non-FIPS fails at manifest creation unless
  `--ignore-warnings`, and keys made there are non-compliant).
- **Edit images with guestfish, not virt-customize.** virt-customize writes a machine ID and random
  seed generated on the non-FIPS workstation. The KVM images ship with an empty `/etc/machine-id`;
  keep it empty.
- **What FIPS-from-first-boot needs offline:** `grubby --update-kernel=ALL --args=fips=1` (plus
  `boot=UUID=<boot partition>` when `/boot` is separate, as on the RHEL 9 KVM image; RHEL 10's
  isn't), `update-crypto-policies --no-reload --set FIPS`, `/etc/dracut.conf.d/40-fips.conf`, and
  `/etc/system-fips` on RHEL 9 (`fips-mode-setup --check` reports "Inconsistent state" without it).
  The KVM images' initramfs already includes the FIPS dracut module (generic, non-hostonly).
- **Never pipe into `grep -q` or `head` under `set -o pipefail`.** The producer can get SIGPIPE and
  the check fails at random (hit with `composer-cli compose types | grep -qx ami`). Capture into a
  variable, then `grep -q <<<"$VAR"`.
- **composer-cli (v35) quirks:** there's no `compose status UUID` subcommand, and it exits 0 on
  errors, so parse `compose info UUID` output for WAITING/RUNNING/FINISHED/FAILED.
- **image-builder needs `$HOME`;** it's unset under systemd-run, so `build-fips-ami.sh` exports
  `HOME=/root` if missing.
- **Long builds run as a transient unit** so SSH drops don't kill them, and SELinux won't let
  systemd exec scripts from a home directory: copy to `/opt/fips-ami`, `restorecon`, then
  `systemd-run --unit fips-ami-build --collect --working-directory=/opt/fips-ami /bin/bash /opt/fips-ami/build-fips-ami.sh`.
- **Output file names differ:** composer-cli writes `<UUID>-image.raw` (fully allocated; run
  `fallocate --dig-holes` after copying), image-builder writes `rhel-X.Y-ami-x86_64.raw`.
  `build-fips-ami.sh` finds the newest large `.raw/.ami/.img` file.
- **composer-cli keeps its own copy** under `/var/lib/osbuild-composer` (about 10 GB per compose).
  Remove old composes with `composer-cli compose delete UUID` on the running VM.
- **FIPS sshd refuses ed25519 keys.** Use RSA or ECDSA for `cloud-user` (builder VMs) and EC2 key
  pairs. Image builder AMIs log in as `ec2-user`.
- **Verification** must show exactly one boot (`journalctl --list-boots`; RHEL's journalctl has no
  `--no-legend`), so don't reboot instances before checking. RHEL 10.3's OpenSSL FIPS provider calls
  itself "Red Hat Enterprise Linux 9"; that's tracked with RHEL engineering, not a problem here.
- **No release lock:** builds pull the newest packages for the major release (chosen on purpose).
- **No STIG in the blueprints:** RHEL-4649 (image builder STIG remediation + FIPS fails to boot with
  a separate `/boot`). STIG is applied to instances later.
- **Public repo:** never commit account IDs, bucket names, AMI/snapshot IDs, IP addresses, keys or
  credentials. `images/`, `*.raw`, `*.qcow2` are gitignored. AWS credentials stay on the workstation,
  never on builder VMs.
- **The user launches EC2 instances and starts or stops VMs**; agents don't, unless told to.
- Script style: `set -euo pipefail`, numbered step comments, `==>` progress, `[ERROR]`/`[WARNING]`,
  `usage()` with `-h`. Check with `bash -n` and `shellcheck *.sh`.
- No Claude attribution in commits or pull requests.

## Status

- 2026-12-09: RHEL 9.9 and RHEL 10.3 AMIs built, imported and verified on EC2 (all first-boot
  checks passed). See README "Test status".

## TODO

- [ ] `import-ami.sh`: optional `copy-image` to other regions and sharing with other accounts
- [ ] `build-fips-ami.sh` on RHEL 9: optionally `composer-cli compose delete` after download to free
      the composer copy
