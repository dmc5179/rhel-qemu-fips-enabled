#!/usr/bin/env bash
# Purpose: Import one raw disk image built by build-fips-ami.sh into AWS as a private AMI:
#          S3 upload -> ec2 import-snapshot (VM Import) -> poll until completed ->
#          ec2 register-image (x86_64, hvm, UEFI-preferred, ENA, IMDSv2, gp3) -> tags ->
#          wait for the AMI to become "available" -> summary. The S3 object is deleted again
#          unless --keep-s3 is given. The AMI stays private: launch permissions are not modified.
#
# Run on the workstation (Fedora, AWS CLI v2, credentials exported in the environment).
# Prerequisite: the account has the VM Import role (run setup-aws-import.sh once).
#
# Usage: ./import-ami.sh --image FILE --name AMI_NAME --bucket BUCKET [options]

set -euo pipefail

IMAGE=""
AMI_NAME=""
BUCKET=""
REGION="${AWS_DEFAULT_REGION:-}"
DESCRIPTION="FIPS-enabled RHEL AMI built with image builder (imported from a raw disk image)"
S3_PREFIX="fips-ami-imports"
POLL_SECONDS=30
TIMEOUT_MINUTES=120        # import-snapshot task
WAIT_TIMEOUT_MINUTES=30    # AMI -> available
KEEP_S3=0
TAG_PAIRS=()

usage() {
  cat <<EOF
Usage: $0 --image FILE --name AMI_NAME --bucket BUCKET [options]

  --image FILE            Raw disk image from build-fips-ami.sh (required)
  --name AMI_NAME         Name for the AMI and the S3 object (required)
  --bucket NAME           S3 bucket for the intermediate upload (required;
                          run setup-aws-import.sh once to prepare it)
  --region REGION         AWS region. Default: \$AWS_DEFAULT_REGION
  --description TEXT      Import task description
  --tag KEY=VALUE         Extra tag for the AMI and the snapshot (repeatable);
                          Name=AMI_NAME and fips=true are always added
  --timeout MINUTES       Give up waiting for the snapshot import after this
                          many minutes. Default: 120
  --wait-timeout MINUTES  Give up waiting for the AMI to become available after
                          this many minutes. Default: 30
  --keep-s3               Keep s3://BUCKET/fips-ami-imports/AMI_NAME.raw
                          (default: delete it once the snapshot completes)
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image)        IMAGE="$2"; shift 2 ;;
    --name)         AMI_NAME="$2"; shift 2 ;;
    --bucket)       BUCKET="$2"; shift 2 ;;
    --region)       REGION="$2"; shift 2 ;;
    --description)  DESCRIPTION="$2"; shift 2 ;;
    --tag)          TAG_PAIRS+=("$2"); shift 2 ;;
    --timeout)      TIMEOUT_MINUTES="$2"; shift 2 ;;
    --wait-timeout) WAIT_TIMEOUT_MINUTES="$2"; shift 2 ;;
    --keep-s3)      KEEP_S3=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "[ERROR] Unknown option: $1"; usage; exit 1 ;;
  esac
done

[[ -n "${IMAGE}" ]]    || { echo "[ERROR] --image is required"; usage; exit 1; }
[[ -n "${AMI_NAME}" ]] || { echo "[ERROR] --name is required"; usage; exit 1; }
[[ -n "${BUCKET}" ]]   || { echo "[ERROR] --bucket is required"; usage; exit 1; }
[[ -n "${REGION}" ]]   || { echo "[ERROR] No region: pass --region or export AWS_DEFAULT_REGION"; exit 1; }
[[ "${TIMEOUT_MINUTES}" =~ ^[0-9]+$ && "${TIMEOUT_MINUTES}" -gt 0 ]] || \
  { echo "[ERROR] --timeout must be a positive number of minutes, got '${TIMEOUT_MINUTES}'"; exit 1; }
[[ "${WAIT_TIMEOUT_MINUTES}" =~ ^[0-9]+$ && "${WAIT_TIMEOUT_MINUTES}" -gt 0 ]] || \
  { echo "[ERROR] --wait-timeout must be a positive number of minutes, got '${WAIT_TIMEOUT_MINUTES}'"; exit 1; }
for _t in "${TAG_PAIRS[@]}"; do
  [[ "${_t}" == *=* && -n "${_t%%=*}" ]] || { echo "[ERROR] --tag entry '${_t}' is not KEY=VALUE"; exit 1; }
done

S3_KEY="${S3_PREFIX}/${AMI_NAME}.raw"

# 1. Pre-flight: aws CLI and jq, credentials, image, format (raw), AMI name not already used
command -v aws >/dev/null 2>&1 || { echo "[ERROR] aws CLI is required. Run: sudo dnf install -y awscli2"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "[ERROR] jq is required. Run: sudo dnf install -y jq"; exit 1; }
[[ -f "${IMAGE}" ]] || { echo "[ERROR] Image ${IMAGE} not found"; exit 1; }

CALLER_JSON="$(aws sts get-caller-identity --region "${REGION}" --output json)"
CALLER_ARN="$(jq -r '.Arn // empty' <<<"${CALLER_JSON}")"
[[ -n "${CALLER_ARN}" ]] || { echo "[ERROR] aws sts get-caller-identity returned no Arn: are credentials exported?"; exit 1; }
echo "==> AWS credentials OK (${CALLER_ARN})"

if command -v qemu-img >/dev/null 2>&1; then
  QINFO="$(qemu-img info --output=json "${IMAGE}")"
  # Top-level keys only: qemu 8+ also nests per-layer details under "children"
  FMT="$(jq -r '.format // empty' <<<"${QINFO}")"
  [[ "${FMT}" == "raw" ]] || { echo "[ERROR] ${IMAGE} is not a raw disk image (qemu-img format: ${FMT:-unknown})"; exit 1; }
  echo "==> ${IMAGE} is a raw disk image ($(jq -r '.["virtual-size"]' <<<"${QINFO}") bytes virtual)"
else
  echo "[WARNING] qemu-img not installed; skipping the raw-format check"
fi

EXISTING_JSON="$(aws ec2 describe-images --region "${REGION}" --owners self \
  --filters "Name=name,Values=${AMI_NAME}" --output json)"
EXISTING_COUNT="$(jq -r '.Images | length' <<<"${EXISTING_JSON}")"
if [[ "${EXISTING_COUNT}" != "0" ]]; then
  echo "[ERROR] An AMI named '${AMI_NAME}' already exists in ${REGION} ($(jq -r '.Images | map(.ImageId) | join(", ")' <<<"${EXISTING_JSON}"))."
  echo "        Pick another --name or deregister the old AMI first."
  exit 1
fi
echo "==> AMI name '${AMI_NAME}' is free in ${REGION}"

# 2. Upload the image to s3://BUCKET/fips-ami-imports/AMI_NAME.raw
echo "==> Uploading ${IMAGE} to s3://${BUCKET}/${S3_KEY}"
aws s3 cp "${IMAGE}" "s3://${BUCKET}/${S3_KEY}" --region "${REGION}"

# 3. Start the VM Import snapshot task (role vmimport reads the object from S3)
echo "==> Starting ec2 import-snapshot (VM Import)"
TASK_ID="$(aws ec2 import-snapshot --region "${REGION}" \
  --description "${DESCRIPTION}" \
  --disk-container "Format=RAW,UserBucket={S3Bucket=${BUCKET},S3Key=${S3_KEY}}" \
  --role-name vmimport \
  --query 'ImportTaskId' --output text)"
[[ -n "${TASK_ID}" && "${TASK_ID}" != "None" ]] || { echo "[ERROR] import-snapshot returned no ImportTaskId"; exit 1; }
echo "==> Import task ${TASK_ID} started"

# 4. Poll the import task every 30 s until completed (fail on deleted/error; --timeout bounds it)
IMPORT_START="$(date +%s)"
DEADLINE=$(( IMPORT_START + TIMEOUT_MINUTES * 60 ))
echo "==> Waiting for the snapshot import (timeout: ${TIMEOUT_MINUTES} minutes)"
while :; do
  DETAIL="$(aws ec2 describe-import-snapshot-tasks --region "${REGION}" \
    --import-task-ids "${TASK_ID}" --output json)"
  STATUS="$(jq -r '.ImportSnapshotTasks[0].SnapshotTaskDetail.Status // "unknown"' <<<"${DETAIL}")"
  case "${STATUS}" in
    completed)
      SNAPSHOT_ID="$(jq -r '.ImportSnapshotTasks[0].SnapshotTaskDetail.SnapshotId // empty' <<<"${DETAIL}")"
      [[ -n "${SNAPSHOT_ID}" ]] || { echo "[ERROR] Import completed but returned no SnapshotId"; exit 1; }
      echo "==> Import ${TASK_ID} completed: snapshot ${SNAPSHOT_ID}"
      break
      ;;
    deleted|deleting)
      MSG="$(jq -r '.ImportSnapshotTasks[0].SnapshotTaskDetail.StatusMessage // "unknown"' <<<"${DETAIL}")"
      echo "[ERROR] Snapshot import ${TASK_ID} ${STATUS}: ${MSG}"
      exit 1
      ;;
  esac
  if [[ "$(date +%s)" -ge "${DEADLINE}" ]]; then
    echo "[ERROR] Timed out after ${TIMEOUT_MINUTES} minutes waiting for import ${TASK_ID} (last status: ${STATUS})"
    echo "        Check it later with: aws ec2 describe-import-snapshot-tasks --region ${REGION} --import-task-ids ${TASK_ID}"
    exit 1
  fi
  PROGRESS="$(jq -r '.ImportSnapshotTasks[0].SnapshotTaskDetail.Progress // ""' <<<"${DETAIL}")"
  MSG="$(jq -r '.ImportSnapshotTasks[0].SnapshotTaskDetail.StatusMessage // ""' <<<"${DETAIL}")"
  echo "==> Import status: ${STATUS} ${PROGRESS} ${MSG} (elapsed $(( $(date +%s) - IMPORT_START )) s); next check in ${POLL_SECONDS} s"
  sleep "${POLL_SECONDS}"
done

# 5. Remove the intermediate S3 object (unless --keep-s3)
if [[ "${KEEP_S3}" == "1" ]]; then
  echo "==> Keeping s3://${BUCKET}/${S3_KEY} (--keep-s3)"
else
  echo "==> Removing s3://${BUCKET}/${S3_KEY}"
  aws s3 rm "s3://${BUCKET}/${S3_KEY}" --region "${REGION}"
fi

# 6. Register the AMI: private, x86_64, hvm, UEFI-preferred boot mode, ENA, IMDSv2, gp3 root at
#    /dev/xvda. No launch permissions are set or modified, so the AMI stays private.
echo "==> Registering AMI '${AMI_NAME}' from snapshot ${SNAPSHOT_ID}"
AMI_ID="$(aws ec2 register-image --region "${REGION}" \
  --name "${AMI_NAME}" \
  --architecture x86_64 \
  --virtualization-type hvm \
  --ena-support \
  --boot-mode uefi-preferred \
  --imds-support v2.0 \
  --root-device-name /dev/xvda \
  --block-device-mappings "DeviceName=/dev/xvda,Ebs={SnapshotId=${SNAPSHOT_ID},VolumeType=gp3,DeleteOnTermination=true}" \
  --query 'ImageId' --output text)"
[[ -n "${AMI_ID}" && "${AMI_ID}" != "None" ]] || { echo "[ERROR] register-image returned no ImageId"; exit 1; }

# 7. Tag the AMI and the snapshot: Name=AMI_NAME, fips=true, plus any --tag entries
TAG_ARGS=()
for _t in "Name=${AMI_NAME}" "fips=true" "${TAG_PAIRS[@]}"; do
  TAG_ARGS+=("Key=${_t%%=*},Value=${_t#*=}")
done
aws ec2 create-tags --region "${REGION}" --resources "${SNAPSHOT_ID}" "${AMI_ID}" --tags "${TAG_ARGS[@]}"
echo "==> Tagged ${SNAPSHOT_ID} and ${AMI_ID}"

# 8. Wait until the AMI state is "available". Custom loop: the AWS waiter gives up after ~10
#    minutes and this can legitimately take longer.
WAIT_START="$(date +%s)"
WAIT_DEADLINE=$(( WAIT_START + WAIT_TIMEOUT_MINUTES * 60 ))
echo "==> Waiting for ${AMI_ID} to become available (timeout: ${WAIT_TIMEOUT_MINUTES} minutes)"
while :; do
  STATE="$(aws ec2 describe-images --region "${REGION}" --image-ids "${AMI_ID}" \
    --query 'Images[0].State' --output text 2>/dev/null || true)"
  if [[ "${STATE}" == "available" ]]; then
    echo "==> ${AMI_ID} is available (after $(( $(date +%s) - WAIT_START )) s)"
    break
  fi
  if [[ -z "${STATE}" || "${STATE}" == "None" ]]; then
    STATE="not-yet-visible"
  fi
  if [[ "${STATE}" != "pending" && "${STATE}" != "not-yet-visible" ]]; then
    echo "[ERROR] AMI ${AMI_ID} in ${REGION} ended in state '${STATE}'"
    exit 1
  fi
  if [[ "$(date +%s)" -ge "${WAIT_DEADLINE}" ]]; then
    echo "[ERROR] Timed out after ${WAIT_TIMEOUT_MINUTES} minutes waiting for ${AMI_ID} (last state: ${STATE})"
    echo "        Check it later with: aws ec2 describe-images --region ${REGION} --image-ids ${AMI_ID}"
    exit 1
  fi
  echo "==> AMI state: ${STATE} (elapsed $(( $(date +%s) - WAIT_START )) s); next check in ${POLL_SECONDS} s"
  sleep "${POLL_SECONDS}"
done

# 9. Summary
echo "=========================================================="
echo "AMI available: ${AMI_ID} (${AMI_NAME}) in ${REGION}"
echo "Snapshot:      ${SNAPSHOT_ID}"
echo "The AMI is private to this account (launch permissions untouched)."
echo "Launch a test instance yourself with your EC2 key pair, then verify FIPS from first boot:"
echo "  ./verify-fips-instance.sh --host HOST --key ~/.ssh/id_rsa"
echo "=========================================================="
