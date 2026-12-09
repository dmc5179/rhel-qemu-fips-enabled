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

## Image builder setup on the VM: setup-image-builder-host.sh

Run it ON the build VM, as root, after `subscription-manager register`:

```bash
sudo ./setup-image-builder-host.sh
sudo ./setup-image-builder-host.sh --add-user USER   # RHEL 9: let USER run composer-cli without sudo
```

It installs the image builder tooling for the release it runs on and verifies the prerequisites:

| | RHEL 9 | RHEL 10 |
|---|---|---|
| Installs | `osbuild-composer` + `composer-cli` (weldr-client) | `image-builder` CLI |
| Enables | `osbuild-composer.socket` | n/a |
| `--add-user USER` | adds USER to the `weldr` group | ignored, with a warning |

It also checks RHSM registration, the enabled BaseOS/AppStream repos, at least 20 GB free in
`/var`, FIPS mode on the build VM, and that the `ami` image type is offered.

## Build the FIPS AMI: build-fips-ami.sh

Run it ON the build VM, as root. It builds an AWS AMI disk image with FIPS mode enabled from first
boot, from `blueprints/rhel9-fips-ami.toml` / `blueprints/rhel10-fips-ami.toml`, which only set
`customizations.fips = true`. The blueprints add no users and no login credentials: the `ami`
image type already includes cloud-init, and logins come from cloud-init and the EC2 key pair.

```bash
sudo ./build-fips-ami.sh
sudo ./build-fips-ami.sh --blueprint blueprints/rhel9-fips-ami.toml --output-dir /var/tmp/fips-ami --timeout 120
```

Options: `--blueprint FILE` (default: `blueprints/rhel<MAJOR>-fips-ami.toml` next to the script),
`--output-dir DIR` (default: `/var/tmp/fips-ami`), `--timeout MINUTES` (default: 90).

- RHEL 9: pushes and depsolves the blueprint, starts `composer-cli compose start NAME ami`, polls
  `composer-cli compose info` every 30 s until FINISHED (FAILED prints `composer-cli compose log`
  and exits 1; `--timeout` bounds the wait), then downloads the image, the logs tarball and the
  metadata tarball into the output directory.
- RHEL 10: `image-builder build ami --blueprint FILE --output-dir DIR`.

Outputs, in the output directory: the raw disk image (the script finds the newest `.raw`/`.ami`/`.img` file of 100 MB or more and prints its path), its
`<image>.sha256` checksum, and on RHEL 9 also `<compose-UUID>-logs.tar` and
`<compose-UUID>-metadata.tar`.

Next step: copy the image to your workstation with `scp`, then import it to AWS — see
"Import to AWS and verify" below.

## Import to AWS and verify

Run these three scripts on the **workstation** (Fedora with AWS CLI v2; credentials come from the
normal AWS CLI chain and are never stored in this repo). The scripts never launch instances: you
launch the test instance yourself from the AMI, with your own EC2 key pair.

### 1. One-time account setup: setup-aws-import.sh

Idempotent: re-running it prints what already existed and only adds what is missing. It creates the
S3 bucket for the intermediate upload — all public access blocked, default SSE-S3 encryption, and a
lifecycle rule expiring objects under `fips-ami-imports/` after 7 days — and the EC2 VM Import
service role `vmimport` with the AWS VM Import trust policy and an inline policy scoped to this
bucket only (buckets already listed in an existing policy are kept, resources are merged).

```bash
./setup-aws-import.sh --bucket BUCKET
```

Options: `--bucket NAME` (required), `--region REGION` (default: `$AWS_DEFAULT_REGION`),
`--role-name NAME` (default: `vmimport`).

### 2. Import the raw image as a private AMI: import-ami.sh

Uploads the image to `s3://BUCKET/fips-ami-imports/NAME.raw`, starts `ec2 import-snapshot`, polls
the task every 30 s until the snapshot completes, registers a private AMI (x86_64, hvm,
UEFI-preferred boot mode, ENA, IMDSv2, gp3 root volume at `/dev/xvda`), tags the AMI and the
snapshot (`Name=NAME`, `fips=true`, plus any `--tag` entries), waits until the AMI state is
"available" (custom loop, not the ~10-minute AWS waiter), then deletes the S3 object again.

```bash
./import-ami.sh --image /path/to/rhel-9-fips-ami.raw --name rhel9-fips-ami --bucket BUCKET
```

Options: `--image FILE`, `--name AMI_NAME`, `--bucket NAME` (required), `--region REGION`
(default: `$AWS_DEFAULT_REGION`), `--description TEXT`, `--tag KEY=VALUE` (repeatable),
`--timeout MINUTES` (snapshot import, default 120), `--wait-timeout MINUTES` (AMI "available",
default 30), `--keep-s3` (default: delete the S3 object once the snapshot completes). The AMI stays
private to the account; launch permissions are not modified.

### 3. Verify a test instance: verify-fips-instance.sh

Launch an instance from the AMI yourself (EC2 console or CLI, with your EC2 key pair), then verify
over SSH that it is in FIPS mode from its first boot: exactly one boot in the journal, `fips=1` on
the kernel command line, `fips_enabled=1`, the FIPS crypto policy, `fips mode: enabled` in the
kernel log, the OpenSSL FIPS provider active, MD5 refused, no failed systemd units, cloud-init
done and SELinux enforcing. Prints PASS/FAIL per check and exits 1 if any check fails.

```bash
./verify-fips-instance.sh --host HOST --key ~/.ssh/id_rsa
```

Options: `--host HOST` (required), `--key FILE` (required), `--user USER` (default: `ec2-user`;
RHEL AMIs from image builder may use `ec2-user` or `cloud-user`).

## Test status

- 2026-12-09: `build-fips-ami.sh` built both images on the FIPS builder VMs (RHEL 9.9 with
  composer-cli, about 4 minutes; RHEL 10.3 with image-builder, about 3 minutes). Image builder wrote
  `fips=1` into each image's boot entry (RHEL 9 also `boot=LABEL=boot` for its separate `/boot`).
  `setup-aws-import.sh` and `import-ami.sh` created private, UEFI-preferred, ENA, IMDSv2-only gp3
  AMIs from both images in about 8 minutes each. EC2 instances launched from both AMIs (UEFI boot,
  NVMe, 100 GB root grown automatically) passed every `verify-fips-instance.sh` check on their
  first and only boot: `fips=1` on the kernel command line, `fips_enabled=1`, FIPS crypto policy,
  initramfs FIPS checks done, OpenSSL FIPS provider active, MD5 refused, ECDSA/RSA host keys only,
  0 failed units, cloud-init done, SELinux enforcing.
