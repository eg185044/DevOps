# Pinned to major version 5.x of the AWS provider (and Terraform >= 1.5) so
# `terraform init` always resolves to a provider generation this config was
# actually tested against, instead of picking up a future breaking release.
terraform {
  required_version = ">= 1.5.0"

  # State is a local file. With no extra flags it is ./terraform.tfstate
  # (laptop runs via scripts/tf.sh). The Jenkinsfile moves it out of the
  # throw-away build workspace into JENKINS_HOME so it survives every build:
  #   terraform init -backend-config="path=/var/jenkins_home/tf-state/cv-platform/terraform.tfstate"
  # Use ONE of the two places per environment - they are separate states.
  backend "local" {}

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    # Reads the EKS OIDC issuer's TLS certificate for the IRSA identity provider.
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

# default_tags applies Project/Owner/Managed to every AWS resource this
# provider touches automatically - the merge(local.common_tags, ...) calls in
# main.tf only need to add resource-specific Name/Role tags on top of these.
provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project = var.project_name
      Owner   = var.owner
      Managed = "Terraform"
    }
  }
}
