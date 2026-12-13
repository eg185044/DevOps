#!/usr/bin/env bash
# Run Terraform for ./terraform without installing it: uses the official
# hashicorp/terraform image when no local `terraform` binary exists.
#
#   AWS_PROFILE=glikerez-eu-north-1 ./scripts/tf.sh plan -out=tfplan
#   AWS_PROFILE=glikerez-eu-north-1 ./scripts/tf.sh apply tfplan
#
# AWS credentials: short-lived keys are exported from your CLI session
# (`aws login` / SSO) with `aws configure export-credentials` and passed to
# the container as environment variables - nothing is written to disk.
set -euo pipefail
cd "$(dirname "$0")/../terraform"

TF_IMAGE="${TF_IMAGE:-hashicorp/terraform:1.13.5}"
export AWS_PROFILE="${AWS_PROFILE:-glikerez-eu-north-1}"

if command -v terraform >/dev/null 2>&1; then
  exec terraform "$@"
fi

CREDS="$(aws configure export-credentials --profile "$AWS_PROFILE" --format env-no-export 2>/dev/null || true)"
if [ -z "$CREDS" ]; then
  echo "No AWS credentials for profile '$AWS_PROFILE'. Run: aws login --profile $AWS_PROFILE" >&2
  exit 1
fi
ENV_ARGS=()
while IFS= read -r line; do
  [ -n "$line" ] && ENV_ARGS+=(-e "$line")
done <<< "$CREDS"

DIR="$(pwd -W 2>/dev/null || pwd)"   # Windows path under Git Bash
TTY_ARGS=(); [ -t 0 ] && TTY_ARGS=(-it)
MSYS_NO_PATHCONV=1 exec docker run --rm "${TTY_ARGS[@]}" "${ENV_ARGS[@]}" \
  -e TF_IN_AUTOMATION=1 -v "${DIR}:/tf" -w /tf "$TF_IMAGE" "$@"
