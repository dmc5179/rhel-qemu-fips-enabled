#!/usr/bin/env bash
# Purpose: One-time, idempotent AWS account setup for importing the FIPS AMI disk image with EC2
#          VM Import. Creates (or updates):
#            - an S3 bucket for the intermediate upload: public access blocked, default SSE-S3
#              encryption, objects under fips-ami-imports/ expire after 7 days
#            - the VM Import service role (default name 'vmimport') with the AWS VM Import trust
#              policy and an inline policy scoped to this bucket only (buckets already listed in
#              an existing policy are kept; resources are merged, never dropped)
#          Run on the workstation (Fedora, AWS CLI v2, credentials exported in the environment).
#
# Usage: ./setup-aws-import.sh --bucket BUCKET [--region REGION] [--role-name NAME]

set -euo pipefail

S3_PREFIX="fips-ami-imports/"
LIFECYCLE_RULE_ID="expire-fips-ami-imports"
LIFECYCLE_DAYS=7
ROLE_POLICY_NAME="vmimport-bucket-access"

BUCKET=""
REGION="${AWS_DEFAULT_REGION:-}"
ROLE_NAME="vmimport"

usage() {
  cat <<EOF
Usage: $0 --bucket BUCKET [options]

  --bucket NAME      S3 bucket for the intermediate image upload (required)
  --region REGION    AWS region. Default: \$AWS_DEFAULT_REGION
  --role-name NAME   VM Import service role. Default: vmimport
  -h, --help         Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bucket)     BUCKET="$2"; shift 2 ;;
    --region)     REGION="$2"; shift 2 ;;
    --role-name)  ROLE_NAME="$2"; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "[ERROR] Unknown option: $1"; usage; exit 1 ;;
  esac
done

[[ -n "${BUCKET}" ]] || { echo "[ERROR] --bucket is required"; usage; exit 1; }
[[ -n "${REGION}" ]] || { echo "[ERROR] No region: pass --region or export AWS_DEFAULT_REGION"; exit 1; }
[[ "${BUCKET}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || \
  { echo "[ERROR] '${BUCKET}' is not a valid S3 bucket name"; exit 1; }

# IAM policy documents come back URL-encoded from some AWS CLI versions and decoded from others;
# normalize whatever get-role-policy returned into a JSON object
normalize_policy_doc() {
  local doc="$1"
  doc="${doc#\"}"
  doc="${doc%\"}"
  if [[ "${doc}" == '%'* ]]; then
    doc="$(printf '%b' "${doc//%/\\x}")"
  fi
  printf '%s' "${doc}"
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# 1. Pre-flight: aws CLI, jq, credentials
command -v aws >/dev/null 2>&1 || { echo "[ERROR] aws CLI is required. Run: sudo dnf install -y awscli2"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "[ERROR] jq is required. Run: sudo dnf install -y jq"; exit 1; }
CALLER_ARN="$(aws sts get-caller-identity --region "${REGION}" --output json | jq -r '.Arn // empty')"
[[ -n "${CALLER_ARN}" ]] || { echo "[ERROR] aws sts get-caller-identity failed: are credentials exported?"; exit 1; }
echo "==> AWS credentials OK (${CALLER_ARN})"

# 2. S3 bucket (create if missing; us-east-1 takes no LocationConstraint)
if aws s3api head-bucket --bucket "${BUCKET}" --region "${REGION}" >/dev/null 2>&1; then
  echo "==> S3 bucket '${BUCKET}': already present"
else
  echo "==> S3 bucket '${BUCKET}': creating in ${REGION}"
  if [[ "${REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}"
  else
    aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}" \
      --create-bucket-configuration "LocationConstraint=${REGION}"
  fi
fi

# 3. Block all public access (all four flags true)
PAB_JSON="$(aws s3api get-public-access-block --bucket "${BUCKET}" --region "${REGION}" --output json 2>/dev/null || true)"
PAB_OK="false"
if [[ -n "${PAB_JSON}" ]]; then
  PAB_OK="$(jq -r 'if .PublicAccessBlockConfiguration.BlockPublicAcls == true
                      and .PublicAccessBlockConfiguration.IgnorePublicAcls == true
                      and .PublicAccessBlockConfiguration.BlockPublicPolicy == true
                      and .PublicAccessBlockConfiguration.RestrictPublicBuckets == true
                   then "true" else "false" end' <<<"${PAB_JSON}" 2>/dev/null || echo false)"
fi
if [[ "${PAB_OK}" == "true" ]]; then
  echo "==> Public access block on '${BUCKET}': already present (all four flags true)"
else
  aws s3api put-public-access-block --bucket "${BUCKET}" --region "${REGION}" \
    --public-access-block-configuration \
    'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
  echo "==> Public access block on '${BUCKET}': applied (all four flags true)"
fi

# 4. Default SSE-S3 encryption for new objects
SSE_JSON="$(aws s3api get-bucket-encryption --bucket "${BUCKET}" --region "${REGION}" --output json 2>/dev/null || true)"
SSE_OK="false"
if [[ -n "${SSE_JSON}" ]]; then
  SSE_OK="$(jq -r 'if .ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm == "AES256"
                   then "true" else "false" end' <<<"${SSE_JSON}" 2>/dev/null || echo false)"
fi
if [[ "${SSE_OK}" == "true" ]]; then
  echo "==> Default encryption on '${BUCKET}': already SSE-S3 (AES256)"
else
  jq -n '{Rules: [{ApplyServerSideEncryptionByDefault: {SSEAlgorithm: "AES256"}, BucketKeyEnabled: false}]}' \
    > "${WORK}/sse.json"
  aws s3api put-bucket-encryption --bucket "${BUCKET}" --region "${REGION}" \
    --server-side-encryption-configuration "file://${WORK}/sse.json"
  echo "==> Default encryption on '${BUCKET}': set to SSE-S3 (AES256)"
fi

# 5. Lifecycle rule: expire fips-ami-imports/ objects after 7 days (keep any pre-existing rules)
LC_JSON="$(aws s3api get-bucket-lifecycle-configuration --bucket "${BUCKET}" --region "${REGION}" --output json 2>/dev/null || true)"
LC_MATCH="false"
if [[ -n "${LC_JSON}" ]]; then
  LC_MATCH="$(jq -r --arg id "${LIFECYCLE_RULE_ID}" --arg prefix "${S3_PREFIX}" --argjson days "${LIFECYCLE_DAYS}" \
    'if ([.Rules[]? | select(.ID == $id and .Status == "Enabled" and .Filter.Prefix == $prefix
          and .Expiration.Days == $days)] | length) > 0
     then "true" else "false" end' <<<"${LC_JSON}" 2>/dev/null || echo false)"
fi
if [[ "${LC_MATCH}" == "true" ]]; then
  echo "==> Lifecycle rule '${LIFECYCLE_RULE_ID}' on '${BUCKET}': already present (expire ${S3_PREFIX} after ${LIFECYCLE_DAYS} days)"
else
  if [[ -n "${LC_JSON}" ]]; then
    # Merge: drop only our own rule, keep every pre-existing rule, then re-add ours
    jq -c --arg id "${LIFECYCLE_RULE_ID}" --arg prefix "${S3_PREFIX}" --argjson days "${LIFECYCLE_DAYS}" \
      '{Rules: ([.Rules[]? | select(.ID != $id)]
                + [{"ID": $id, "Filter": {"Prefix": $prefix}, "Status": "Enabled",
                    "Expiration": {"Days": $days}}])}' \
      <<<"${LC_JSON}" > "${WORK}/lifecycle.json"
  else
    jq -n --arg id "${LIFECYCLE_RULE_ID}" --arg prefix "${S3_PREFIX}" --argjson days "${LIFECYCLE_DAYS}" \
      '{Rules: [{"ID": $id, "Filter": {"Prefix": $prefix}, "Status": "Enabled",
                 "Expiration": {"Days": $days}}]}' \
      > "${WORK}/lifecycle.json"
  fi
  aws s3api put-bucket-lifecycle-configuration --bucket "${BUCKET}" --region "${REGION}" \
    --lifecycle-configuration "file://${WORK}/lifecycle.json"
  echo "==> Lifecycle rule '${LIFECYCLE_RULE_ID}' on '${BUCKET}': set (expire ${S3_PREFIX} after ${LIFECYCLE_DAYS} days)"
fi

# 6. VM Import service role with the AWS VM Import trust policy (vmie.amazonaws.com, external ID
#    "vmimport"); written to a temp file with jq
TRUST_FILE="${WORK}/trust-policy.json"
jq -n '{Version: "2012-10-17",
        Statement: [{Effect: "Allow",
                     Principal: {Service: "vmie.amazonaws.com"},
                     Action: "sts:AssumeRole",
                     Condition: {StringEquals: {"sts:Externalid": "vmimport"}}}]}' \
  > "${TRUST_FILE}"
if aws iam get-role --role-name "${ROLE_NAME}" --query 'Role.RoleName' --output text >/dev/null 2>&1; then
  echo "==> IAM role '${ROLE_NAME}': already present"
  TRUST_CURRENT_RAW="$(aws iam get-role --role-name "${ROLE_NAME}" --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null || true)"
  if [[ -n "${TRUST_CURRENT_RAW}" ]]; then
    TRUST_CURRENT="$(normalize_policy_doc "${TRUST_CURRENT_RAW}")"
    HAS_VMIE="$(jq -r '[.Statement[]?
                          | select((.Principal | if type == "object" then (.Service // "") else (. // "") end)
                                   == "vmie.amazonaws.com")] | length > 0' \
                       <<<"${TRUST_CURRENT}" 2>/dev/null || echo false)"
    if [[ "${HAS_VMIE}" != "true" ]]; then
      echo "[WARNING] Role '${ROLE_NAME}' exists but its trust policy does not list vmie.amazonaws.com; import-snapshot will fail until the trust policy is fixed."
    fi
  fi
else
  aws iam create-role --role-name "${ROLE_NAME}" \
    --assume-role-policy-document "file://${TRUST_FILE}" \
    --description "EC2 VM Import/Export role for FIPS AMI imports"
  echo "==> IAM role '${ROLE_NAME}': created with the VM Import trust policy"
  # IAM is eventually consistent: give the new role a moment before attaching its policy
  sleep 3
fi

# 7. Inline role policy scoped to THIS bucket only; if a policy already exists, merge resources so
#    buckets already listed are never dropped
ROLE_POLICY_FILE="${WORK}/role-policy.json"
CURRENT_DOC=""
if CURRENT_RAW="$(aws iam get-role-policy --role-name "${ROLE_NAME}" --policy-name "${ROLE_POLICY_NAME}" --output json 2>/dev/null)"; then
  CURRENT_DOC="$(jq -r '.PolicyDocument // empty' <<<"${CURRENT_RAW}")"
  [[ -n "${CURRENT_DOC}" ]] && CURRENT_DOC="$(normalize_policy_doc "${CURRENT_DOC}")"
fi
if [[ -n "${CURRENT_DOC}" ]]; then
  printf '%s' "${CURRENT_DOC}" > "${WORK}/old-policy.json"
else
  printf 'null' > "${WORK}/old-policy.json"
fi
jq -n --arg bucket "${BUCKET}" --rawfile old "${WORK}/old-policy.json" '
  def flat($x): if ($x | type) == "array" then $x else [$x] end;
  (($old | fromjson?) // null) as $old
  | ([$old.Statement[]?
       | select(flat(.Action // []) | any(startswith("s3:")))
       | flat(.Resource // [])]
     | add // []) as $s3_res
  | ([$old.Statement[]?
       | select(flat(.Action // []) | any(startswith("ec2:")))
       | flat(.Action // [])]
     | add // []) as $ec2_acts
  | (($s3_res + ["arn:aws:s3:::\($bucket)", "arn:aws:s3:::\($bucket)/*"]) | unique) as $s3_res2
  | (($ec2_acts + ["ec2:ModifySnapshotAttribute", "ec2:CopySnapshot", "ec2:RegisterImage",
                   "ec2:Describe*"]) | unique) as $ec2_acts2
  | {Version: "2012-10-17",
      Statement: [
        {Effect: "Allow",
         Action: ["s3:GetBucketLocation", "s3:GetObject", "s3:ListBucket"],
         Resource: $s3_res2},
        {Effect: "Allow",
         Action: $ec2_acts2,
         Resource: ["*"]}
      ]}' > "${ROLE_POLICY_FILE}"
jq -e . "${ROLE_POLICY_FILE}" >/dev/null || { echo "[ERROR] Merged role policy is not valid JSON"; exit 1; }
aws iam put-role-policy --role-name "${ROLE_NAME}" --policy-name "${ROLE_POLICY_NAME}" \
  --policy-document "file://${ROLE_POLICY_FILE}"
if [[ -n "${CURRENT_DOC}" ]]; then
  echo "==> Inline policy '${ROLE_POLICY_NAME}' on '${ROLE_NAME}': updated (resources merged, existing buckets kept)"
else
  echo "==> Inline policy '${ROLE_POLICY_NAME}' on '${ROLE_NAME}': created"
fi
echo "==> Effective inline policy:"
cat "${ROLE_POLICY_FILE}"

echo "==> Setup complete: bucket '${BUCKET}' and role '${ROLE_NAME}' ready for import-ami.sh"
