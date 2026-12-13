#!/usr/bin/env bash
# Start / stop / show the project's 4 EC2 servers (ansible-controller,
# frontend, backend, worker). Jenkins steps 3/4 call this; it also works by hand:
#
#   AWS_PROFILE=glikerez-eu-north-1 ./scripts/ec2-power.sh start|stop|status
#
# Region and project name come from AWS_REGION / PROJECT_NAME, else from
# terraform/terraform.tfvars ($TFVARS). Servers are found by the tags
# Terraform puts on them, so no Terraform state is needed.
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root
ACTION="${1:?usage: $0 start|stop|status}"
TFVARS="${TFVARS:-terraform/terraform.tfvars}"
tfvar() { sed -n -E "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$TFVARS" 2>/dev/null | head -1; }
REGION="${AWS_REGION:-$(tfvar aws_region)}"; REGION="${REGION:-eu-north-1}"
PROJECT="${PROJECT_NAME:-$(tfvar project_name)}"; PROJECT="${PROJECT:-erez-cv-devops}"
FILTERS=("Name=tag:Project,Values=$PROJECT" "Name=tag:Managed,Values=Terraform"
         "Name=tag:Role,Values=ansible-controller,frontend,backend,worker")

ids() {  # ids <comma-separated states>
  aws ec2 describe-instances --region "$REGION" --filters "${FILTERS[@]}" \
    "Name=instance-state-name,Values=$1" --query 'Reservations[].Instances[].InstanceId' --output text
}
status() {
  aws ec2 describe-instances --region "$REGION" --filters "${FILTERS[@]}" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].[Tags[?Key==`Role`]|[0].Value,InstanceId,State.Name,PublicIpAddress]' \
    --output table
}

ALL="$(ids pending,running,stopping,stopped)"
[ -n "$ALL" ] || { echo "No $PROJECT EC2 servers in $REGION - run Jenkins step 1-create-ec2 first." >&2; exit 1; }

case "$ACTION" in
  start)
    STOPPING="$(ids stopping)"
    [ -z "$STOPPING" ] || { echo "Waiting for $STOPPING to finish stopping..."; aws ec2 wait instance-stopped --region "$REGION" --instance-ids $STOPPING; }
    echo "Starting: $ALL"
    aws ec2 start-instances --region "$REGION" --instance-ids $ALL >/dev/null
    aws ec2 wait instance-running --region "$REGION" --instance-ids $ALL
    ;;
  stop)
    UP="$(ids pending,running)"
    if [ -n "$UP" ]; then
      echo "Stopping: $UP"
      aws ec2 stop-instances --region "$REGION" --instance-ids $UP >/dev/null
    fi
    aws ec2 wait instance-stopped --region "$REGION" --instance-ids $ALL
    ;;
  status) ;;
  *) echo "usage: $0 start|stop|status" >&2; exit 1 ;;
esac
status
