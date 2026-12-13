# Erez Glick AWS DevOps PWA_CV Platform.

## https://www.linkedin.com/in/erezglik/

### https://marstick.com/en/

One refined project made from **Erez Glick Project**.

The Main goal is to create a complete AWS DevOps flow :

```text
AWS -> IAM -> EC2 -> Terraform -> Ansible Controller -> Docker Runtime -> Microservices -> nginx Role -> CV Page
```

The final public page presents **Erez Glik's CV** through nginx on EC2 behind an AWS Network Load Balancer.

---

## Project walkthrough (all 5 missions, in order)

A rolling project - each mission builds directly on the last, nothing gets
rebuilt from scratch. This is the quick, scannable version; every bullet
links to the full detail.

- **Mission 1 - the application itself.** Three small services under
  `app/`: `frontend` (nginx, serves the CV page), `backend` (Flask API -
  CV data, health, DB, S3, SNS routes), `worker` (background jobs). See
  "The application itself" above.
- **Mission 2 - infrastructure as code (`terraform/` + `ansible/`).**
  Terraform creates the VPC/subnets/EC2/RDS/S3/SNS/NLB; Ansible installs
  Docker/nginx and deploys the 3 services onto those EC2 instances. Fully
  documented in `docs/baby-steps-runbook.md` and the "Baby steps" section
  below.
- **Mission 3 - Kubernetes (`k8s/`).** The same 3 services, containerized,
  running as Pods in a cluster instead of 3 separate EC2 instances -
  namespace, Deployments/Services/Ingress, ConfigMaps/Secrets, least-
  privilege RBAC/ServiceAccounts, NetworkPolicies, a full Helm chart, and
  ArgoCD GitOps. Full detail: **[k8s/README.md](k8s/README.md)**.
- **Mission 4 - Jenkins CI/CD inside Kubernetes (`jenkins/` +
  `ci-Jenkinsfile` + `cd-Jenkinsfile`).** Jenkins itself runs as a Pod in
  the same cluster, installed entirely from code (official Helm chart +
  JCasC - no manual UI setup, ever). Separate CI (lint/test/build/scan/push,
  immutable tag, never deploys) and CD (takes that exact tag, deploys via
  Helm, verifies rollout, smoke-tests, prints rollback steps) pipelines,
  with jobs created as code via a Job DSL seed job. Full detail:
  **[jenkins/README.md](jenkins/README.md)**.
- **Mission 5 / Final Project - observability (`observability/`).**
  Prometheus + Grafana + Alertmanager (kube-prometheus-stack), deployed
  entirely from Helm values in Git, scraping the application, the cluster,
  and Jenkins. Three dashboards, six alerts with runbooks, an SLI/SLO for
  availability and latency, and a CD pipeline stage that checks the app is
  actually *healthy* (not just *Running*) before calling a deploy
  successful. Full detail: **[observability/README.md](observability/README.md)**.

**How the pieces run together, step by step:**

1. `terraform apply` (Path A) or a Kubernetes cluster + `helm install`
   (Path B) creates the infrastructure - see each mission's own README for
   the exact commands.
2. `ansible-playbook` (Path A) or `kubectl apply -f k8s/` / `helm upgrade
   --install` (Path B) gets the 3 application services running.
3. `./jenkins/scripts/install-jenkins.sh` installs Jenkins-as-code into the
   `jenkins` namespace, then `./jenkins/scripts/create-jobs.sh` creates the
   two pipeline jobs from `jenkins/jobs/seed.groovy`.
4. A `git push` (real deploy: via webhook; here: `pollSCM` fallback, see
   `jenkins/README.md`) triggers `ci-application`, which lints, tests,
   builds, scans, and pushes an image with an immutable tag - then
   auto-triggers `cd-application` for `dev`, which deploys that exact image
   via `helm upgrade --install` against `k8s/helm/cv-platform`.
5. `./observability/scripts/install-observability.sh` installs
   Prometheus/Grafana/Alertmanager into the `observability` namespace,
   which immediately starts scraping the already-running app, cluster, and
   Jenkins - no application changes needed for this step.
6. From here on, every `cd-application` run ends with a live health check
   against Prometheus (the "Post-Deploy Monitoring Gate") before the
   pipeline calls itself successful - a broken release fails the build and
   points at the relevant runbook, not just a green checkmark.
7. Verify everything with each layer's own `verify-*.sh` script
   (`k8s/README.md`, `jenkins/scripts/verify-jenkins.sh`,
   `observability/scripts/verify-observability.sh`), and tear down with
   each layer's own `uninstall-*.sh` / `terraform destroy` when done, so
   nothing keeps costing money.

## Architecture


```text
Windows 11 + VS Code
  |
  | Terraform
  v
AWS Cloud  (VPC 10.20.0.0/16)
  |
  |-- PUBLIC TIER (Internet-facing)
  |     |-- Internet Gateway
  |     |-- NAT Gateway (outbound for private tier)
  |     |-- Public Subnet A (10.20.1.0/24, eu-north-1a)
  |     |     |-- EC2 Ansible Controller  [Terraform + Ansible]
  |     |     |-- EC2 Frontend: nginx + CV page
  |     |-- Public Subnet B (10.20.2.0/24, eu-north-1b)
  |     |-- Network Load Balancer -> Frontend nginx (port 80)
  |
  |-- PRIVATE TIER (No direct internet access)
  |     |-- Private Subnet A (10.20.3.0/24, eu-north-1a)
  |     |     |-- EC2 Backend: Flask API in Docker (port 5000)
  |     |     |-- RDS PostgreSQL (port 5432)
  |     |-- Private Subnet B (10.20.4.0/24, eu-north-1b)
  |           |-- EC2 Worker: Python worker in Docker (port 5002)
  |           |-- RDS PostgreSQL (Multi-AZ standby)
  |
  |-- IAM role for EC2 access to S3 and SNS
  |-- S3 bucket (CV file storage)
  |-- SNS topic + email subscription (events)

Security group rules:
  Frontend SG  <- HTTP :80 from 0.0.0.0/0, SSH :22 from Ansible SG + your IP
  App SG       <- :5000/:5002 from Frontend SG, SSH :22 from Ansible SG only
  RDS SG       <- :5432 from App SG only
  Ansible SG   <- SSH :22 from your IP only
```

---

## What Terraform creates

Terraform creates the AWS infrastructure:

- VPC
- Public subnets (frontend, Ansible Controller, NLB)
- Private subnets (backend, worker, RDS)
- Internet Gateway
- NAT Gateway (outbound internet for private instances)
- Route tables (public and private)
- Security groups
- IAM role and instance profile
- Ansible Controller EC2
- Frontend EC2
- Backend EC2
- Worker EC2
- Network Load Balancer
- RDS PostgreSQL
- S3 bucket
- SNS topic and email subscription
- EC2 key pair (registered from `ssh_public_key`, or an existing one via `key_name`)
- Dynamic Ansible inventory output (`terraform output -raw ansible_inventory`)
- Optional, `enable_eks = true` (Kubernetes path, Missions 3-5): EKS cluster +
  node group, ECR repositories, IRSA roles for the app / Jenkins / EBS CSI

All EC2 instances require IMDSv2 (`http_tokens = "required"`) with hop limit 2,
because the services run in Docker containers and the docker bridge adds one
network hop between the app and the instance metadata service.

Two switches choose what gets built (each costs money while it exists):

| Variable | Builds | Used by |
|---|---|---|
| `enable_ec2_stack` (default `true`) | 4 EC2 + NLB | Ansible path (Projects 1-2) |
| `enable_eks` (default `true`) | EKS + ECR + IRSA | Helm / Jenkins / observability |

---

## What Ansible does

Ansible configures the servers:

- Installs common Linux packages
- Installs Docker runtime
- Deploys backend Docker microservice
- Deploys worker Docker microservice
- Installs nginx from the nginx role
- Copies the CV frontend page
- Configures nginx reverse proxy to backend
- Uses Ansible Vault for DB/app secrets

---

## Extended explanation - how everything fits together (plain English)

This section is the "explain it to a new teammate" version of this project -
read this first if the sections above feel like too much detail too fast.

### One-sentence summary

A personal CV (resume) website, built the way a real production app would be:
three small services, deployable to AWS two different ways, with an
automated build pipeline in front of it.

### The analogy

- **Terraform** = construction crew - builds the building itself (servers,
  network, load balancer).
- **Ansible** = the crew that installs equipment inside each room (installs
  Docker, nginx, deploys the apps onto the servers Terraform built).
- **Docker** = pre-packaged meal kits - the app code boxed up so it runs
  identically anywhere.
- **Kubernetes** = a newer, self-managing restaurant that runs those meal
  kits directly, without needing a separate building per kit.
- **Jenkins** = the automatic assembly line that builds and checks every
  meal kit before it is allowed to reach a restaurant.

### The application itself - just 3 small services (`app/`)

| Service    | What it is    | What it does                                              |
|------------|---------------|------------------------------------------------------------|
| `frontend` | nginx         | Serves the CV webpage - the only thing a visitor talks to  |
| `backend`  | Flask (Python)| API: CV data, health checks, DB, S3, SNS                   |
| `worker`   | Python        | Background/async jobs                                      |

`frontend` proxies `/api/*` to `backend` and `/worker/*` to `worker`. That is
the entire application - everything else in this repo exists to build,
configure, and run these three pieces.

### Two ways to deploy the same 3 services

**Path A - classic AWS (`terraform/` + `ansible/`)**, documented step-by-step
above and in `docs/baby-steps-runbook.md`: Terraform creates a VPC, subnets,
4 EC2 instances (Ansible controller + frontend + backend + worker), an NLB,
RDS, S3, and SNS. Ansible then SSHes in from the controller and installs
Docker/nginx and deploys the three services onto those EC2 instances.

**Path B - Kubernetes (`k8s/`)**: the same 3 services, containerized, running
as Pods in one cluster (EKS, or a free local `kind` cluster for practice -
see `docs/local-kind-runbook.md`) instead of on 3 separate EC2 instances
glued together by Ansible. Full detail in `k8s/README.md`, including
Deployments/Services, an Ingress as the only door open to the internet,
NetworkPolicies (deny-by-default firewall between Pods), least-privilege
RBAC/ServiceAccounts, Helm charts (`k8s/helm/`), and GitOps via ArgoCD
(`k8s/argocd/`) so the cluster stays in sync with Git automatically instead
of requiring manual `kubectl`/`helm` commands. RDS/S3/SNS stay outside the
cluster either way - Kubernetes only replaces the "3 EC2 instances" part,
not the AWS data services.

### CI/CD: Jenkins running inside Kubernetes (Mission 4)

Jenkins itself runs as a Pod inside the same EKS cluster as Path B,
installed entirely from code (Helm + JCasC - no manual UI setup). Two
separate pipelines, matching the CI/CD separation principle: `ci-Jenkinsfile`
(checkout, lint, unit tests, Docker build via kaniko, Trivy scan, push to
ECR with an immutable `<commit-sha>-b<build-number>` tag, never `latest`)
and `cd-Jenkinsfile` (takes that exact tag, `helm upgrade --install`s
`k8s/helm/cv-platform`, waits for rollout, runs a smoke test, prints
rollback instructions on failure). CI never deploys; CD never rebuilds an
image. Full details, architecture diagrams, and the security write-up
live in **[jenkins/README.md](jenkins/README.md)**.

### Observability: Prometheus, Grafana, Alertmanager (Mission 5 / Final Project)

Continues directly from Mission 4 - nothing about the app, images, K8s
deployment, or Jenkins pipelines was rebuilt. A dedicated `observability`
namespace runs the official `kube-prometheus-stack` Helm chart (Prometheus
Operator, Prometheus, Grafana, Alertmanager, kube-state-metrics,
node-exporter), scraping the application (custom `/metrics` in
backend/worker + an nginx-exporter sidecar on frontend), the Kubernetes
platform, and Jenkins (its own Prometheus plugin). Three Grafana dashboards
(Application Overview, Kubernetes / Cluster, Jenkins & Delivery) are
provisioned entirely from JSON files in Git - no manual import, ever - and
six PrometheusRule alerts (2 application, 2 Kubernetes, 1 Jenkins, 1
monitoring-of-the-monitoring) route to a safe in-cluster demo receiver.
`cd-Jenkinsfile` queries Prometheus directly after every deploy (the
"Post-Deploy Monitoring Gate" stage) to confirm the release is actually
*healthy*, not just *Running*, before calling it done. Full details,
architecture diagram, SLI/SLO definitions, and the security write-up live
in **[observability/README.md](observability/README.md)**.

### End-to-end flow, in order

1. Code lives in GitHub.
2. Jenkins (running in-cluster - see `jenkins/`) lints, tests, builds and
   scans it on every push (`ci-Jenkinsfile`), then `cd-Jenkinsfile` deploys
   the exact image that passed CI, and finally queries Prometheus to
   confirm the new release is healthy before declaring success.
3. Infrastructure gets created either the old way (Terraform + Ansible +
   EC2) or the new way (`kubectl`/Helm/ArgoCD + Kubernetes).
4. Either way, it is the same 3 containers, and the same external
   RDS/S3/SNS.
5. A visitor hits the Load Balancer (Path A) or Ingress (Path B) -> nginx
   frontend -> proxies to backend/worker -> CV renders, API calls work.
6. Prometheus scrapes the app, the cluster, and Jenkins continuously;
   Grafana visualizes it; Alertmanager pages a receiver the moment
   something breaks a defined SLO.
7. `terraform destroy` or `kubectl delete namespace devops-app` tears it
   down when finished, so nothing keeps costing money (each layer also has
   its own `uninstall-*.sh` - see the bullet walkthrough below).

---

## Folder structure

```text
terraform/                 AWS infrastructure as code (Path A)
ansible/                   Configuration management (Path A)
ansible/roles/nginx        nginx package role with handler/template
ansible/run-terraform.yml  Optional playbook to run terraform from ansible
app/frontend/public        CV website
app/backend                Flask backend Docker service
app/worker                 Worker Docker service
docs                       Runbook, architecture, mapping, checklist
scripts                    Windows and controller helper scripts
k8s                        Kubernetes deployment (Path B): manifests, Helm charts, ArgoCD GitOps
jenkins                    Jenkins-on-Kubernetes: Helm values, JCasC, RBAC, install/verify scripts
observability              Prometheus/Grafana/Alertmanager: Helm values, ServiceMonitors, alerts, dashboards, runbooks
ci-Jenkinsfile             CI pipeline: lint, test, build (kaniko), scan (Trivy), push to ECR
cd-Jenkinsfile             CD pipeline: helm upgrade to k8s/helm/cv-platform, rollout, smoke test, post-deploy monitoring gate
```

---

## Baby steps from Windows 11 + VS Code

### 1. Open project

```powershell
code .
```

### 2. Sign in to the AWS CLI

```powershell
aws login --region eu-north-1 --profile glikerez-eu-north-1
$env:AWS_PROFILE = "cv-platform"
```

Short-lived credentials from `aws login` (or IAM Identity Center / SSO) are
used instead of long-lived access keys - no AWS key is ever stored in a file.

### 3. Prepare your SSH key

Put your key here:

```powershell
mkdir $env:USERPROFILE\.ssh -Force
copy C:\path\to\erezg01.pem $env:USERPROFILE\.ssh\erezg01.pem
icacls $env:USERPROFILE\.ssh\erezg01.pem /inheritance:r
icacls $env:USERPROFILE\.ssh\erezg01.pem /grant:r "$env:USERNAME:R"
```

### 4. Create Terraform variables

```powershell
copy terraform\terraform.tfvars.example terraform\terraform.tfvars
notepad terraform\terraform.tfvars
```

Update (every variable is described in `terraform/variables.tf`):

| Variable | Example | Notes |
|---|---|---|
| `aws_region` | `eu-north-1` | |
| `key_name` | `erezg01` | EC2 key pair name; matches `~/.ssh/erezg01.pem` |
| `ssh_public_key` | output of `ssh-keygen -y -f ~/.ssh/erezg01.pem` | optional - Terraform registers the key pair for you |
| `allowed_ssh_cidr` | `1.2.3.4/32` | your IP (`curl https://checkip.amazonaws.com`); SSH + EKS API allow-list |
| `sns_email` | `you@example.com` | confirm the subscription e-mail AWS sends |
| `db_username` / `db_password` | | password is `sensitive`, never printed |
| `instance_type` | `t3.micro` | |
| `enable_ec2_stack` / `enable_eks` | `true` / `false` | see "What Terraform creates" |

### 5. Run Terraform

No local Terraform install? `./scripts/tf.sh <command>` (Git Bash) runs the
same commands in the official `hashicorp/terraform` Docker image with your
`aws login` credentials.

```powershell
terraform -chdir=terraform init
terraform -chdir=terraform plan -out=tfplan
terraform -chdir=terraform apply tfplan
terraform -chdir=terraform output
terraform -chdir=terraform output -raw ansible_inventory > ansible\inventory.ini
```

### 6. Copy the project to the Ansible Controller

```powershell
$controller = terraform -chdir=terraform output -raw ansible_controller_public_ip
.\scripts\copy-to-controller.ps1 -ControllerIp $controller -KeyPath "$env:USERPROFILE\.ssh\erezg01.pem" -CopyKey
```

`-CopyKey` installs the SSH key on the controller (`~/.ssh/erezg01.pem`, mode
600) over SSH: Ansible needs it to reach the private backend/worker servers.

### 7. SSH to the Ansible Controller

```powershell
ssh -i "$env:USERPROFILE\.ssh\erezg01.pem" ubuntu@$controller
```

### 8. Bootstrap controller

```bash
cd ~/aws-devops-cv-platform
bash scripts/controller_bootstrap.sh
```

### 9. Create and encrypt secrets vault

`ansible.cfg` reads the vault password from `ansible/.vault_pass`
(gitignored), so no `--ask-vault-pass` is needed afterwards.

```bash
cd ansible
echo 'choose-a-vault-password' > .vault_pass && chmod 600 .vault_pass
cp group_vars/secrets-vault.yml.example group_vars/secrets-vault.yml
nano group_vars/secrets-vault.yml        # vault_db_password = terraform.tfvars db_password
ansible-vault encrypt group_vars/secrets-vault.yml
```

### 10. Test connection

```bash
ansible all -m ping
```

### 11. Run nginx role only

```bash
ansible-playbook nginx-role-playbook.yml
```

### 12. Run full project

```bash
ansible-playbook -i inventory.ini site.yml
```

### 13. Open CV page

From Windows:

```powershell
terraform -chdir=terraform output -raw website_url_nlb
```

Open that URL in your browser.

---

## One command: the whole EC2 deployment (bonus)

`scripts/bootstrap_all.sh` runs every step above in order from your laptop -
Terraform apply, inventory from outputs, copy project + key to the controller,
`ansible-playbook site.yml` on the controller, then an HTTP smoke test through
the NLB:

```bash
export AWS_PROFILE=cv-platform
./scripts/bootstrap_all.sh          # asks for approval before terraform apply
```

---

## Run it from Jenkins - 4 steps

The root `Jenkinsfile` makes the local Jenkins (http://localhost:8080) the
control panel. `./jenkins/local/create-jobs.sh` (jobs as code) creates the
view **CV Platform** with one job per task - one click each, all running the
same Jenkinsfile from Git:

| Jenkins job | Task |
|---|---|
| `final_aws_devops_project` | CI - build, test, scan, smoke test (also has the `ACTION` menu below) |
| `1-create-ec2` | create with Terraform + Ansible |
| `2-remove-ec2` | delete with Terraform |
| `3-start-ec2` | start the 4 servers |
| `4-stop-ec2` | stop the 4 servers |

The same tasks as the `ACTION` parameter of `final_aws_devops_project`:

| ACTION | What happens |
|---|---|
| `ci` (default) | Terraform validate, Ansible syntax check, unit tests, build 3 images, Trivy, smoke test. No AWS needed |
| `1-create-ec2` | **PATH A:** Terraform plan -> you click **Proceed** -> apply (VPC, 4 Ubuntu 22.04 EC2s, NLB, RDS, S3, SNS, schedule) -> outputs -> Ansible on the controller -> SSH:22 -> frontend/backend/worker -> smoke test of the NLB URL |
| `2-remove-ec2` | Terraform destroy plan -> **Proceed** -> destroy everything step 1 created |
| `3-start-ec2` | Start all 4 EC2 servers now |
| `4-stop-ec2` | Stop all 4 EC2 servers now |
| `plan` | Terraform plan only (changes nothing) |

```text
PATH A (Imperative Push):
Git Repo --> Terraform Apply --> Output IPs --> Ansible Controller --SSH (22)--> EC2 Instances

PATH B (Declarative GitOps Pull):
Git Repo (k8s/helm/) <-- ArgoCD Sync (Pull) --> Kubernetes Cluster (Pods / Services / Ingress)
```

**08:00-22:00 schedule.** Step 1 also creates two Amazon EventBridge Scheduler
rules (`terraform/schedule.tf`): start the 4 servers at 08:00 and stop them at
22:00 (`Asia/Jerusalem`). They run inside AWS, so they work even when the
laptop and Jenkins are off and need no long-lived keys. Steps 3/4 do the same
on demand. After a restart the private IPs, Docker, nginx and the app
containers come back by themselves; the public IPs change, so use the NLB URL.
Change the times with `ec2_start_cron` / `ec2_stop_cron` / `schedule_timezone`,
or turn it off with `ec2_schedule_enabled = false`.

**One-time setup** - store the secrets as Jenkins credentials (from your disk
straight into Jenkins, never into Git):

```bash
aws login --region eu-north-1 --profile glikerez-eu-north-1
./scripts/jenkins-credentials.sh        # aws-credentials, cv-platform-tfvars, ec2-ssh-key,
                                        # ansible-vault-pass, ansible-secrets-vault
./scripts/jenkins-credentials.sh aws    # after every new `aws login` (the session expires)
```

Terraform state for Jenkins runs lives in the Jenkins volume
(`/var/jenkins_home/tf-state/cv-platform/terraform.tfstate`) so it survives
the per-build workspace cleanup. It is separate from laptop runs of
`scripts/tf.sh`: manage the environment from one place.

---

## Optional: run Terraform from Ansible

This matches the flow in your VS Code screenshot.

```bash
cd ansible
ansible-playbook run-terraform.yml -e terraform_action=plan
ansible-playbook run-terraform.yml -e terraform_action=apply
```

---

## Static inventory using your IPs

If you already have these three servers, use `ansible/inventory.ini.example`:

```text
51.85.75.88 = frontend
51.85.75.87 = backend
51.85.75.86 = worker
```

But if Terraform creates the servers, generate `inventory.ini` from Terraform output.

---

## Useful test URLs

```text
http://NLB_DNS_NAME/
http://NLB_DNS_NAME/health
http://NLB_DNS_NAME/api/health
http://NLB_DNS_NAME/api/db/init
http://NLB_DNS_NAME/api/db/events
http://NLB_DNS_NAME/api/s3/upload
http://NLB_DNS_NAME/api/sns/publish
```

---

## Destroy environment

```powershell
terraform -chdir=terraform destroy          # or: ./scripts/tf.sh destroy
```

If the Kubernetes path was used (`enable_eks = true`), run
`./scripts/eks-down.sh` instead: it first deletes the load balancer and EBS
volumes Kubernetes created (Terraform does not know about them and they
would block deleting the VPC), then runs `terraform destroy`.

---

## Terraform state

### This project (local state)

By default Terraform stores state in `terraform/terraform.tfstate` on your local machine. This is fine for a single-developer course project: it is simple, requires no extra infrastructure, and state is never shared. The file is excluded from Git via `.gitignore` to avoid leaking resource IDs and sensitive output values.

### Production recommendation (remote state)

In a team or production environment, local state causes conflicts when multiple engineers run Terraform simultaneously and is lost if the workstation is destroyed. The standard AWS pattern is an S3 backend with DynamoDB locking:

```hcl
# Add to terraform/providers.tf before running terraform init
terraform {
  backend "s3" {
    bucket         = "my-org-terraform-state"
    key            = "erez-cv-devops/terraform.tfstate"
    region         = "eu-north-1"
    encrypt        = true
    dynamodb_table = "terraform-state-lock"
  }
}
```

Create the S3 bucket and DynamoDB table once (manually or with a bootstrap Terraform module), then run `terraform init` to migrate existing local state to the remote backend. With this setup, state is encrypted at rest, versioned, and locked during operations so concurrent runs cannot corrupt it.

---

## Problems we hit and how we solved them

| Problem | Cause | Fix |
|---|---|---|
| `ansible-playbook` aborted with "Recursive loop detected in template" | `group_vars/all.yml` had `aws_region: "{{ aws_region \| default(...) }}"`; group_vars outrank inventory `[all:vars]`, so the variable referenced itself | Per-environment values now come only from the Terraform-generated inventory |
| Every Ansible run failed: "Could not load 'yaml' callback plugin" | The `yaml` stdout callback was removed from current Ansible | `stdout_callback = default` + `callback_result_format = yaml` |
| apt tasks failed on fresh EC2 ("Could not get lock") | `unattended-upgrades` holds the apt lock on first boot | `lock_timeout: 600` on every apt task |
| App in Docker could not get IAM role credentials for S3/SNS | IMDSv2 replies are dropped after 1 network hop; the docker bridge is a 2nd hop | `metadata_options { http_tokens = "required", http_put_response_hop_limit = 2 }` |
| Ansible on the controller could not SSH to backend/worker | The SSH key was never copied to the controller | `copy-to-controller.ps1 -CopyKey` / `bootstrap_all.sh` install it with mode 600 |
| Jenkins CI: Trivy flagged a fixed CVE in the frontend image | Sequential kaniko builds in ONE container leaked files between images (stale Alpine apk DB) | One fresh kaniko container per service |
| Jenkins CD: server-side dry-run failed | Deployer role lacked `endpoints` read (RBAC forbids granting what you don't hold); a finished migration Job was immutable | Added the permission; migration hook Job deleted on success |
| Jenkins CI: kaniko step "process apparently never started" | Root with ALL capabilities dropped cannot write the jnlp-owned workspace | Add back only CHOWN/DAC_OVERRIDE/FOWNER/SETUID/SETGID |

---

## Important security notes

Do not commit:

- `terraform.tfvars`
- `.pem` private keys
- `ansible/group_vars/secrets-vault.yml` unless encrypted
- `.vault_pass`

Use example files only in Git.
