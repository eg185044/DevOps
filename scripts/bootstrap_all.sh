#!/usr/bin/env bash
# ONE command for the whole EC2 deployment (Projects 1-2), in order:
#
#   1. Terraform  - create VPC, EC2 x4, NLB, RDS, S3, SNS, IAM, SGs
#   2. Inventory  - render ansible/inventory.ini from `terraform output`
#   3. Controller - wait for the Ansible Controller to finish cloud-init
#   4. Ship       - copy the project + SSH key to the controller (over SSH)
#   5. Ansible    - run site.yml ON the controller (backend/worker/RDS live in
#                   private subnets, reachable only from inside the VPC)
#   6. Smoke test - curl the public NLB URL
#
# Run from your laptop (Git Bash on Windows, Linux or macOS):
#   export AWS_PROFILE=glikerez-eu-north-1          # after `aws login`
#   ./scripts/bootstrap_all.sh              # asks before terraform apply
#   AUTO_APPROVE=1 ./scripts/bootstrap_all.sh
#
# Prerequisites (all gitignored, never committed):
#   terraform/terraform.tfvars                      (from terraform.tfvars.example)
#   ansible/.vault_pass                             (vault password, chmod 600)
#   ansible/group_vars/secrets-vault.yml            (ansible-vault encrypted)
#   ~/.ssh/<key_name>.pem                           (override with SSH_KEY=...)
#
# Used by the Jenkinsfile (DEPLOY=ansible) with:
#   SKIP_TERRAFORM=1      Jenkins already ran plan/apply in its own stages
#   TF_OUTPUT_DIR=<dir>   one file per `terraform output` (no Terraform needed here)
#   SSH_EXTRA_OPTS="..."  extra ssh/scp options (e.g. a per-build known_hosts)
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root

KEY="${SSH_KEY:-$HOME/.ssh/glikerez-eu-north-1}"
REMOTE_DIR=aws-devops-cv-platform
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
# shellcheck disable=SC2206  # word-splitting of extra options is intended
[ -n "${SSH_EXTRA_OPTS:-}" ] && SSH_OPTS+=(${SSH_EXTRA_OPTS})
SKIP_TERRAFORM="${SKIP_TERRAFORM:-0}"

PREREQS=(ansible/.vault_pass ansible/group_vars/secrets-vault.yml "$KEY")
[ "$SKIP_TERRAFORM" = 1 ] || PREREQS+=(terraform/terraform.tfvars)
for f in "${PREREQS[@]}"; do
  [ -f "$f" ] || { echo "Missing prerequisite: $f (see the header of this script)" >&2; exit 1; }
done
head -1 ansible/group_vars/secrets-vault.yml | grep -q '^\$ANSIBLE_VAULT' || {
  echo "ansible/group_vars/secrets-vault.yml is not encrypted. Run: (cd ansible && ansible-vault encrypt group_vars/secrets-vault.yml)" >&2
  exit 1
}

if [ "$SKIP_TERRAFORM" = 1 ]; then
  echo "==> 1/6  Terraform skipped (SKIP_TERRAFORM=1)"
else
  echo "==> 1/6  Terraform"
  ./scripts/tf.sh init -input=false
  ./scripts/tf.sh validate
  if [ "${AUTO_APPROVE:-0}" = "1" ]; then
    ./scripts/tf.sh apply -input=false -auto-approve
  else
    ./scripts/tf.sh apply -input=false
  fi
fi
out() {
  if [ -n "${TF_OUTPUT_DIR:-}" ]; then cat "$TF_OUTPUT_DIR/$1"
  else ./scripts/tf.sh output -raw "$1" | tr -d '\r'; fi
}

echo "==> 2/6  Ansible inventory from Terraform outputs"
out ansible_inventory > ansible/inventory.ini
CTRL="$(out ansible_controller_public_ip)"
URL="$(out website_url_nlb)"
[ -n "$CTRL" ] || { echo "No Ansible controller in the Terraform outputs (enable_ec2_stack = false?)" >&2; exit 1; }
# The inventory points Ansible at ~/.ssh/<key_name>.pem on the controller,
# so the key is copied under that name whatever the local file is called.
KEY_NAME="$(grep -o 'ansible_ssh_private_key_file=[^ ]*' ansible/inventory.ini | head -1 | sed 's#.*/##')"
KEY_NAME="${KEY_NAME:-$(basename "$KEY")}"
echo "    controller=$CTRL  url=$URL"

echo "==> 3/6  Waiting for the controller (SSH + cloud-init installs Ansible)"
for _ in $(seq 1 60); do
  ssh "${SSH_OPTS[@]}" "ubuntu@$CTRL" true 2>/dev/null && break
  sleep 5
done
ssh "${SSH_OPTS[@]}" "ubuntu@$CTRL" "cloud-init status --wait >/dev/null; ansible --version | head -1"

echo "==> 4/6  Copying project + SSH key to the controller"
tar -czf - \
  --exclude .git --exclude terraform/.terraform \
  --exclude 'terraform/*.tfstate' --exclude 'terraform/*.tfstate.*' \
  --exclude terraform/tfplan --exclude terraform/terraform.tfvars \
  --exclude .tfout --exclude .known_hosts \
  . | ssh "${SSH_OPTS[@]}" "ubuntu@$CTRL" \
  "rm -rf ~/$REMOTE_DIR && mkdir -p ~/$REMOTE_DIR && tar -xzf - -C ~/$REMOTE_DIR && chmod 600 ~/$REMOTE_DIR/ansible/.vault_pass"
scp "${SSH_OPTS[@]}" -q "$KEY" "ubuntu@$CTRL:~/.ssh/$KEY_NAME"
ssh "${SSH_OPTS[@]}" "ubuntu@$CTRL" "chmod 600 ~/.ssh/$KEY_NAME"

echo "==> 5/6  Ansible (on the controller)"
ssh "${SSH_OPTS[@]}" "ubuntu@$CTRL" \
  "cd ~/$REMOTE_DIR/ansible && ansible all -m ping && ansible-playbook -i inventory.ini site.yml"

echo "==> 6/6  Smoke test through the public NLB"
for path in /health /api/health; do
  for _ in $(seq 1 30); do
    curl -fsS --max-time 5 "$URL$path" >/dev/null 2>&1 && break
    sleep 10   # new NLB targets take a minute or two to turn healthy
  done
  printf '    %-12s ' "$path"; curl -fsS --max-time 5 "$URL$path" || echo "FAILED"
done
echo
echo "Done. Open $URL"
echo "Tear down with: ./scripts/tf.sh destroy"
