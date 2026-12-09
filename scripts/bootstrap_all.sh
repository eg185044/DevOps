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
#   export AWS_PROFILE=cv-platform          # after `aws login`
#   ./scripts/bootstrap_all.sh              # asks before terraform apply
#   AUTO_APPROVE=1 ./scripts/bootstrap_all.sh
#
# Prerequisites (all gitignored, never committed):
#   terraform/terraform.tfvars                      (from terraform.tfvars.example)
#   ansible/.vault_pass                             (vault password, chmod 600)
#   ansible/group_vars/secrets-vault.yml            (ansible-vault encrypted)
#   ~/.ssh/<key_name>.pem                           (override with SSH_KEY=...)
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root

KEY="${SSH_KEY:-$HOME/.ssh/erezg01.pem}"
REMOTE_DIR=aws-devops-cv-platform
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)

for f in terraform/terraform.tfvars ansible/.vault_pass ansible/group_vars/secrets-vault.yml "$KEY"; do
  [ -f "$f" ] || { echo "Missing prerequisite: $f (see the header of this script)" >&2; exit 1; }
done
head -1 ansible/group_vars/secrets-vault.yml | grep -q '^\$ANSIBLE_VAULT' || {
  echo "ansible/group_vars/secrets-vault.yml is not encrypted. Run: (cd ansible && ansible-vault encrypt group_vars/secrets-vault.yml)" >&2
  exit 1
}

echo "==> 1/6  Terraform"
./scripts/tf.sh init -input=false
./scripts/tf.sh validate
if [ "${AUTO_APPROVE:-0}" = "1" ]; then
  ./scripts/tf.sh apply -input=false -auto-approve
else
  ./scripts/tf.sh apply -input=false
fi
out() { ./scripts/tf.sh output -raw "$1" | tr -d '\r'; }

echo "==> 2/6  Ansible inventory from Terraform outputs"
out ansible_inventory > ansible/inventory.ini
CTRL="$(out ansible_controller_public_ip)"
URL="$(out website_url_nlb)"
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
  . | ssh "${SSH_OPTS[@]}" "ubuntu@$CTRL" \
  "rm -rf ~/$REMOTE_DIR && mkdir -p ~/$REMOTE_DIR && tar -xzf - -C ~/$REMOTE_DIR && chmod 600 ~/$REMOTE_DIR/ansible/.vault_pass"
scp "${SSH_OPTS[@]}" -q "$KEY" "ubuntu@$CTRL:~/.ssh/$(basename "$KEY")"
ssh "${SSH_OPTS[@]}" "ubuntu@$CTRL" "chmod 600 ~/.ssh/$(basename "$KEY")"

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
