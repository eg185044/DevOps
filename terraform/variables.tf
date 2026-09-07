variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-west-1"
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
  default     = "erezg01"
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
