# ---------------------------------------------------------------------------
# EKS: the Kubernetes cluster the Helm chart (k8s/helm/cv-platform), Jenkins
# (jenkins/) and the observability stack (observability/) are deployed into.
#
# Reuses the VPC from main.tf: worker nodes run in the PRIVATE subnets (out
# through the existing NAT gateway); internet-facing load balancers land in
# the PUBLIC subnets via the kubernetes.io/role/elb tags set in main.tf.
#
# Plain resources rather than the community EKS module, so every IAM
# permission and network decision is visible in this file.
# ---------------------------------------------------------------------------
locals {
  eks_count     = var.enable_eks ? 1 : 0
  eks_api_cidrs = length(var.eks_public_access_cidrs) > 0 ? var.eks_public_access_cidrs : [var.allowed_ssh_cidr]
}

# --- Control plane ---------------------------------------------------------
resource "aws_iam_role" "eks_cluster" {
  count = local.eks_count
  name  = "${var.project_name}-eks-cluster-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_cluster" {
  count      = local.eks_count
  role       = aws_iam_role.eks_cluster[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "main" {
  count    = local.eks_count
  name     = local.eks_cluster_name
  version  = var.eks_cluster_version
  role_arn = aws_iam_role.eks_cluster[0].arn

  vpc_config {
    subnet_ids = [
      aws_subnet.private_a.id, aws_subnet.private_b.id,
      aws_subnet.public_a.id, aws_subnet.public_b.id,
    ]
    # Private endpoint: nodes and in-cluster Jenkins talk to the API inside
    # the VPC. Public endpoint: only for kubectl/helm from your laptop, and
    # only from eks_public_access_cidrs (defaults to allowed_ssh_cidr).
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = local.eks_api_cidrs
  }

  # Access entries (API) for IAM principals; the identity that runs
  # `terraform apply` becomes cluster admin so kubectl works right away.
  access_config {
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = true
  }

  tags = merge(local.common_tags, { Name = local.eks_cluster_name })

  depends_on = [aws_iam_role_policy_attachment.eks_cluster]
}

# --- IRSA: OIDC identity provider -------------------------------------------
# Lets Kubernetes ServiceAccounts assume IAM roles (no static AWS keys in
# pods). Used by the app (S3/SNS), Jenkins CI (ECR push) and the EBS CSI driver.
data "tls_certificate" "eks_oidc" {
  count = local.eks_count
  url   = aws_eks_cluster.main[0].identity[0].oidc[0].issuer
}

resource "aws_iam_openid_connect_provider" "eks" {
  count           = local.eks_count
  url             = aws_eks_cluster.main[0].identity[0].oidc[0].issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.eks_oidc[0].certificates[0].sha1_fingerprint]
  tags            = local.common_tags
}

locals {
  oidc_issuer_host = var.enable_eks ? replace(aws_eks_cluster.main[0].identity[0].oidc[0].issuer, "https://", "") : ""
}

# Trust policy builder: "only these ServiceAccounts in this cluster may
# assume the role". One document per role (see irsa_subjects below).
data "aws_iam_policy_document" "irsa_trust" {
  for_each = var.enable_eks ? local.irsa_subjects : {}

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.eks[0].arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer_host}:sub"
      values   = each.value
    }
  }
}

locals {
  # role key => allowed "system:serviceaccount:<ns>:<sa>" subjects.
  # ServiceAccount names follow the chart's fullname rule
  # (<release>-backend-sa etc., see k8s/helm/cv-platform/templates/rbac.yaml).
  irsa_subjects = {
    backend = [for ns in var.app_namespaces : "system:serviceaccount:${ns}:${var.helm_release_name}-backend-sa"]
    worker  = [for ns in var.app_namespaces : "system:serviceaccount:${ns}:${var.helm_release_name}-worker-sa"]
    ci      = ["system:serviceaccount:jenkins:jenkins-ci-agent"]
    ebs_csi = ["system:serviceaccount:kube-system:ebs-csi-controller-sa"]
  }
}

# --- Worker nodes ------------------------------------------------------------
resource "aws_iam_role" "eks_nodes" {
  count = local.eks_count
  name  = "${var.project_name}-eks-node-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Node role: join the cluster, run the VPC CNI, and PULL (read-only) from ECR.
# Pushing to ECR is NOT granted here - only the Jenkins CI ServiceAccount
# gets that, via IRSA (aws_iam_role.ci_ecr_push below).
resource "aws_iam_role_policy_attachment" "eks_nodes" {
  for_each = var.enable_eks ? toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
  ]) : toset([])
  role       = aws_iam_role.eks_nodes[0].name
  policy_arn = each.value
}

resource "aws_eks_node_group" "main" {
  count           = local.eks_count
  cluster_name    = aws_eks_cluster.main[0].name
  node_group_name = "${var.project_name}-nodes"
  node_role_arn   = aws_iam_role.eks_nodes[0].arn
  subnet_ids      = [aws_subnet.private_a.id, aws_subnet.private_b.id]
  instance_types  = [var.eks_node_instance_type]
  ami_type        = "AL2023_x86_64_STANDARD"
  capacity_type   = "ON_DEMAND"
  disk_size       = 30

  scaling_config {
    desired_size = var.eks_node_desired_size
    min_size     = var.eks_node_min_size
    max_size     = var.eks_node_max_size
  }

  update_config {
    max_unavailable = 1
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-eks-node" })

  # Let the cluster autoscaler / manual `kubectl scale` change the count
  # without Terraform fighting it on the next apply.
  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }

  depends_on = [aws_iam_role_policy_attachment.eks_nodes]
}

# --- Add-ons -----------------------------------------------------------------
# Versions are left to EKS's default for the cluster version.
resource "aws_eks_addon" "core" {
  for_each                    = var.enable_eks ? toset(["vpc-cni", "kube-proxy", "coredns"]) : toset([])
  cluster_name                = aws_eks_cluster.main[0].name
  addon_name                  = each.value
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  # coredns needs nodes to become ACTIVE.
  depends_on = [aws_eks_node_group.main]
}

# EBS CSI driver: provisions the gp3 PersistentVolumes used by Redis, Jenkins
# and Prometheus/Grafana (storageClassName: gp3 throughout the repo). The
# gp3 StorageClass itself is created by scripts/eks-bootstrap.sh.
resource "aws_iam_role" "ebs_csi" {
  count              = local.eks_count
  name               = "${var.project_name}-ebs-csi-irsa"
  assume_role_policy = data.aws_iam_policy_document.irsa_trust["ebs_csi"].json
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  count      = local.eks_count
  role       = aws_iam_role.ebs_csi[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi" {
  count                       = local.eks_count
  cluster_name                = aws_eks_cluster.main[0].name
  addon_name                  = "aws-ebs-csi-driver"
  service_account_role_arn    = aws_iam_role.ebs_csi[0].arn
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
  depends_on                  = [aws_eks_node_group.main, aws_iam_role_policy_attachment.ebs_csi]
}

# --- Application IRSA roles ----------------------------------------------------
# Names match k8s/helm/cv-platform/values.yaml serviceAccounts.*IrsaRoleArn.
# Same least-privilege S3/SNS scope the EC2 role (main.tf) grants: the exact
# bucket and topic, only the calls app/backend/app.py and app/worker/worker.py make.
resource "aws_iam_role" "app" {
  for_each           = var.enable_eks ? toset(["backend", "worker"]) : toset([])
  name               = "${var.project_name}-${each.key}-irsa"
  assume_role_policy = data.aws_iam_policy_document.irsa_trust[each.key].json
}

resource "aws_iam_role_policy" "app" {
  for_each = aws_iam_role.app
  name     = "${var.project_name}-${each.key}-s3-sns"
  role     = each.value.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.cv.arn, "${aws_s3_bucket.cv.arn}/*"]
      },
      {
        Effect   = "Allow"
        Action   = ["sns:Publish"]
        Resource = [aws_sns_topic.events.arn]
      }
    ]
  })
}

# --- Jenkins CI IRSA role (kaniko push + Trivy pull) --------------------------
# Bound to the jenkins/jenkins-ci-agent ServiceAccount
# (jenkins/rbac/ci-agent-serviceaccount.yaml); pass its ARN to
# jenkins/scripts/install-jenkins.sh as CI_IAM_ROLE_ARN.
resource "aws_iam_role" "ci_ecr_push" {
  count              = local.eks_count
  name               = "${var.project_name}-jenkins-ci-ecr-push"
  assume_role_policy = data.aws_iam_policy_document.irsa_trust["ci"].json
}

resource "aws_iam_role_policy" "ci_ecr_push" {
  count = local.eks_count
  name  = "${var.project_name}-ecr-push"
  role  = aws_iam_role.ci_ecr_push[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # GetAuthorizationToken cannot be scoped to a repository.
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:PutImage",
          "ecr:DescribeRepositories",
          "ecr:DescribeImages",
          "ecr:ListImages",
        ]
        Resource = concat(
          [for r in aws_ecr_repository.app : r.arn],
          [for r in aws_ecr_repository.cache : r.arn],
        )
      }
    ]
  })
}

# --- Database access from the cluster ------------------------------------------
# Handled inside aws_security_group.rds (main.tf) as a dynamic ingress block:
# that SG declares its rules inline, and mixing inline rules with separate
# aws_security_group_rule resources makes Terraform remove one or the other.
