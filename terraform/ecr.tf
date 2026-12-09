# ---------------------------------------------------------------------------
# ECR: where ci-Jenkinsfile's kaniko step pushes images and where EKS pulls
# them from. Names match the pipeline exactly:
#   ${ECR_REGISTRY}/${ECR_REPO_PREFIX}-<svc>        (application images)
#   ${ECR_REGISTRY}/${ECR_REPO_PREFIX}-<svc>-cache  (kaniko layer cache)
# ECR does not auto-create repositories on push, so both sets must exist.
# ---------------------------------------------------------------------------
locals {
  ecr_services = var.enable_eks ? toset(["backend", "frontend", "worker"]) : toset([])
  ecr_registry = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
}

data "aws_caller_identity" "current" {}

# IMMUTABLE tags: CI tags every image <git-sha>-b<build>, so a tag must never
# be silently re-pointed at different bits after Trivy scanned it.
# force_delete lets `terraform destroy` remove repos that still hold images -
# acceptable for this disposable course environment.
resource "aws_ecr_repository" "app" {
  for_each             = local.ecr_services
  name                 = "${var.project_name}-${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-${each.key}" })
}

# kaniko overwrites cache entries, so these must be MUTABLE.
resource "aws_ecr_repository" "cache" {
  for_each             = local.ecr_services
  name                 = "${var.project_name}-${each.key}-cache"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  tags = merge(local.common_tags, { Name = "${var.project_name}-${each.key}-cache" })
}

# Keep storage (and cost) bounded: last 30 app images, cache layers expire
# after 14 days.
resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 30 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 }
      action       = { type = "expire" }
    }]
  })
}

resource "aws_ecr_lifecycle_policy" "cache" {
  for_each   = aws_ecr_repository.cache
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Expire cache layers after 14 days"
      selection    = { tagStatus = "any", countType = "sinceImagePushed", countUnit = "days", countNumber = 14 }
      action       = { type = "expire" }
    }]
  })
}
