variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-north-1"
}

variable "project_name" {
  description = "Project name prefix"
  type        = string
  default     = "erez-cv-devops"
}

variable "owner" {
  description = "Owner tag"
  type        = string
  default     = "Erez Glik"
}

variable "ami_id" {
  description = "Optional Ubuntu AMI ID. If empty, latest Ubuntu 22.04 LTS is used."
  type        = string
  default     = ""
}

variable "instance_type" {
  description = "EC2 instance type for all Linux servers"
  type        = string
  default     = "t3.micro"
}

variable "key_name" {
  description = "Existing AWS EC2 key pair name"
  type        = string
  default     = "glikerez-eu-north-1"
}

# Optional: the PUBLIC half of your SSH key (e.g. `cat ~/.ssh/glikerez-eu-north-1.pub`).
# When set, Terraform registers it as EC2 key pair var.key_name itself, so a
# brand-new account/region needs no manual console step. Leave empty to use a
# key pair that already exists in the region. A public key is not a secret.
variable "ssh_public_key" {
  description = "Public SSH key to register as key pair var.key_name (empty = use an existing key pair)"
  type        = string
  default     = ""
}

# No default on purpose: everyone's "my laptop's IP" is different, and a
# fallback value here would tempt someone into leaving it as 0.0.0.0/0.
# Forcing it to come from terraform.tfvars (gitignored) makes the SSH source
# an explicit, per-deployer choice instead of a baked-in default.
variable "allowed_ssh_cidr" {
  description = "Your public IP CIDR for SSH, for example 1.2.3.4/32"
  type        = string
}

variable "db_name" {
  description = "RDS database name"
  type        = string
  default     = "erezcv"
}

variable "db_username" {
  description = "RDS database username"
  type        = string
  default     = "erezadmin"
}

# sensitive = true keeps this out of `terraform plan`/`apply` console output
# and logs. It still has no default, so it must come from terraform.tfvars
# (gitignored) or -var/TF_VAR_db_password at apply time - never hardcoded here.
variable "db_password" {
  description = "RDS database password. Keep this out of Git."
  type        = string
  sensitive   = true
}

variable "sns_email" {
  description = "Email address for SNS subscription"
  type        = string
}

# Keep this true for a real deployment/submission - the database is a
# required part of the assignment. It exists as a variable only so RDS
# (the slowest resource to create/destroy, several minutes each way) can be
# temporarily skipped while iterating on unrelated parts of the stack.
variable "create_rds" {
  description = "Create RDS PostgreSQL for the microservice demo"
  type        = bool
  default     = true
}

# ---------------------------------------------------------------------------
# Deployment shape. The project has two ways to run the app on AWS:
#   * EC2 stack (Project 1): 3 app servers + Ansible controller + NLB,
#     configured by ansible/site.yml.
#   * EKS (Project 2+): one Kubernetes cluster that the Helm chart, Jenkins
#     CI/CD and the observability stack deploy into (see eks.tf / ecr.tf).
# Both share the VPC, RDS, S3 and SNS. Turn off the one you don't need - each
# costs money while it exists.
# ---------------------------------------------------------------------------
variable "enable_ec2_stack" {
  description = "Create the EC2 app servers, Ansible controller and NLB (Ansible deployment path)"
  type        = bool
  default     = true
}

variable "enable_eks" {
  description = "Create the EKS cluster, ECR repositories and IRSA roles (Helm/Jenkins deployment path)"
  type        = bool
  default     = true
}

variable "eks_cluster_version" {
  description = "Kubernetes version for EKS"
  type        = string
  default     = "1.34"
}

variable "eks_node_instance_type" {
  description = "Instance type for the EKS managed node group"
  type        = string
  default     = "t3.medium"
}

variable "eks_node_desired_size" {
  description = "Desired number of EKS worker nodes"
  type        = number
  default     = 2
}

variable "eks_node_min_size" {
  description = "Minimum number of EKS worker nodes"
  type        = number
  default     = 1
}

variable "eks_node_max_size" {
  description = "Maximum number of EKS worker nodes"
  type        = number
  default     = 3
}

# Who may reach the EKS API server from the internet. Empty = fall back to
# var.allowed_ssh_cidr (your laptop) - never 0.0.0.0/0 by default. Jenkins
# runs INSIDE the cluster and uses the private endpoint, so it needs no entry.
variable "eks_public_access_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint (default: [allowed_ssh_cidr])"
  type        = list(string)
  default     = []
}

# Namespaces the cv-platform Helm release is deployed to; the IRSA trust
# policies below only accept ServiceAccounts from these namespaces.
variable "app_namespaces" {
  description = "Kubernetes namespaces the cv-platform chart is deployed into"
  type        = list(string)
  default     = ["devops-app", "devops-app-dev"]
}

variable "helm_release_name" {
  description = "Helm release name of the cv-platform chart (drives ServiceAccount names)"
  type        = string
  default     = "cv-platform"
}

# --- Office-hours schedule for the EC2 servers (schedule.tf) ---------------
variable "ec2_schedule_enabled" {
  description = "Start the 4 EC2 servers every morning and stop them every night (saves ~60% of the EC2 bill)."
  type        = bool
  default     = true
}

variable "schedule_timezone" {
  description = "IANA time zone for the start/stop schedule."
  type        = string
  default     = "Asia/Jerusalem"
}

variable "ec2_start_cron" {
  description = "EventBridge Scheduler expression for starting the servers (default 08:00 daily)."
  type        = string
  default     = "cron(0 8 * * ? *)"
}

variable "ec2_stop_cron" {
  description = "EventBridge Scheduler expression for stopping the servers (default 22:00 daily)."
  type        = string
  default     = "cron(0 22 * * ? *)"
}
