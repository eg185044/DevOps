# Applied to every resource below so cost and ownership can be traced back
# to this project in the AWS console/billing without hunting through code.
locals {
  common_tags = {
    Project = var.project_name
    Owner   = var.owner
    Managed = "Terraform"
  }

  ec2_count = var.enable_ec2_stack ? 1 : 0
  # Key pair the instances use: the one Terraform registers from
  # var.ssh_public_key, or an existing one named var.key_name.
  key_name = var.enable_ec2_stack && var.ssh_public_key != "" ? aws_key_pair.main[0].key_name : var.key_name
  ami_id   = var.ami_id != "" ? var.ami_id : try(data.aws_ami.ubuntu[0].id, "")

  # Subnet tags the Kubernetes cloud provider / AWS Load Balancer Controller
  # use to decide where internet-facing (public) and internal (private) load
  # balancers go. Harmless when EKS is disabled.
  eks_cluster_name = "${var.project_name}-eks"
  public_elb_tags  = var.enable_eks ? { "kubernetes.io/role/elb" = "1", "kubernetes.io/cluster/${local.eks_cluster_name}" = "shared" } : {}
  private_elb_tags = var.enable_eks ? { "kubernetes.io/role/internal-elb" = "1", "kubernetes.io/cluster/${local.eks_cluster_name}" = "shared" } : {}
}

# Looks up the latest Ubuntu 22.04 AMI at apply time instead of hardcoding an
# AMI ID, which is region-specific and goes stale as Canonical ships updates.
# count = 0 (skipped entirely) when var.ami_id is set, so a pinned AMI always
# wins over the dynamic lookup - see aws_instance.* below for the ternary
# that picks between the two.
data "aws_ami" "ubuntu" {
  count       = var.enable_ec2_stack && var.ami_id == "" ? 1 : 0
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# S3 bucket names are globally unique across ALL AWS accounts, not just this
# one, so a random suffix is appended to avoid collisions with other
# students/projects that also picked "erez-cv-devops" (or any fixed name).
resource "random_id" "suffix" {
  byte_length = 4
}

# Dedicated VPC (rather than the account default VPC) so this project's
# network is fully isolated and disposable - `terraform destroy` leaves
# nothing behind and nothing here can collide with other work in the account.
resource "aws_vpc" "main" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.common_tags, { Name = "${var.project_name}-vpc" })
}

# Required so anything in a public subnet (the frontend server, the NLB, the
# Ansible controller) can reach and be reached from the internet.
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = merge(local.common_tags, { Name = "${var.project_name}-igw" })
}

# Two public subnets across two AZs purely so the Network Load Balancer
# (which requires >= 2 AZs) can attach; only the frontend instance actually
# runs in a2 (public_a) today.
resource "aws_subnet" "public_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.20.1.0/24"
  availability_zone       = "${var.aws_region}a"
  map_public_ip_on_launch = true
  tags                    = merge(local.common_tags, local.public_elb_tags, { Name = "${var.project_name}-public-a" })
}

resource "aws_subnet" "public_b" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.20.2.0/24"
  availability_zone       = "${var.aws_region}b"
  map_public_ip_on_launch = true
  tags                    = merge(local.common_tags, local.public_elb_tags, { Name = "${var.project_name}-public-b" })
}

# Sends all outbound traffic from the public subnets straight to the
# internet gateway (no NAT needed - these subnets are already internet-facing).
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-public-rt" })
}

resource "aws_route_table_association" "public_a" {
  subnet_id      = aws_subnet.public_a.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "public_b" {
  subnet_id      = aws_subnet.public_b.id
  route_table_id = aws_route_table.public.id
}

# Backend, worker and the RDS database all live in private subnets - none of
# them need a public IP or a direct route from the internet, so keeping them
# private shrinks the attack surface (the assignment's brief only requires the
# nginx-fronted service to be externally reachable; everything else is
# reached only through it).
resource "aws_subnet" "private_a" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.20.3.0/24"
  availability_zone = "${var.aws_region}a"
  tags              = merge(local.common_tags, local.private_elb_tags, { Name = "${var.project_name}-private-a" })
}

resource "aws_subnet" "private_b" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.20.4.0/24"
  availability_zone = "${var.aws_region}b"
  tags              = merge(local.common_tags, local.private_elb_tags, { Name = "${var.project_name}-private-b" })
}

# Private subnets still need OUTBOUND internet access (apt/docker package
# installs, hitting the S3/SNS APIs) even though nothing may connect INTO
# them from outside. A NAT gateway gives them that one-way path; it lives in
# a public subnet because that's the only place it can reach the IGW.
resource "aws_eip" "nat" {
  domain     = "vpc"
  depends_on = [aws_internet_gateway.main]
  tags       = merge(local.common_tags, { Name = "${var.project_name}-nat-eip" })
}

resource "aws_nat_gateway" "main" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public_a.id
  depends_on    = [aws_internet_gateway.main]
  tags          = merge(local.common_tags, { Name = "${var.project_name}-nat-gw" })
}

# Private subnets route outbound traffic through the NAT gateway instead of
# straight to the IGW - this is what makes them "private": nothing can
# initiate a connection to these instances from the internet, only out.
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-private-rt" })
}

resource "aws_route_table_association" "private_a" {
  subnet_id      = aws_subnet.private_a.id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "private_b" {
  subnet_id      = aws_subnet.private_b.id
  route_table_id = aws_route_table.private.id
}

# The Ansible controller is the single SSH entry point into the whole
# environment: your laptop only ever talks to this box, and this box then
# reaches frontend/backend/worker over their private IPs (see the SGs below,
# which each trust this SG by reference rather than by a wider CIDR). SSH
# here is restricted to var.allowed_ssh_cidr (your IP), never 0.0.0.0/0.
resource "aws_security_group" "ansible" {
  name        = "${var.project_name}-ansible-sg"
  description = "Ansible controller SSH"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "SSH from your laptop"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.allowed_ssh_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-ansible-sg" })
}

# This is the ONLY security group in the project that opens a port to
# 0.0.0.0/0, and only port 80 - it is exactly the one service the assignment
# requires to be reachable from the public internet (nginx). SSH is not
# opened to the world: it trusts the ansible SG by reference (normal
# configuration path), plus a direct-CIDR fallback restricted to
# var.allowed_ssh_cidr for manual debugging if the controller is unreachable.
resource "aws_security_group" "frontend" {
  name        = "${var.project_name}-frontend-sg"
  description = "Frontend nginx SG"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "HTTP from internet and NLB"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description     = "SSH from ansible controller"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.ansible.id]
  }

  ingress {
    description = "Emergency SSH from your laptop"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.allowed_ssh_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-frontend-sg" })
}

# Backend and worker have no public IP and take traffic only from nginx on
# the frontend SG - never directly from the internet or the load balancer.
# This mirrors the assignment's networking diagram: browser -> nginx -> app.
resource "aws_security_group" "app" {
  name        = "${var.project_name}-app-sg"
  description = "Backend and worker SG"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "Backend API from frontend"
    from_port       = 5000
    to_port         = 5000
    protocol        = "tcp"
    security_groups = [aws_security_group.frontend.id]
  }

  ingress {
    description     = "Worker health from frontend"
    from_port       = 5002
    to_port         = 5002
    protocol        = "tcp"
    security_groups = [aws_security_group.frontend.id]
  }

  ingress {
    description     = "SSH from ansible controller"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.ansible.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-app-sg" })
}

# Locks the database down to exactly "the app servers, on the Postgres port,
# nothing else" - not even the Ansible controller can reach it directly.
# This is the minimal-access requirement from the assignment applied to RDS.
resource "aws_security_group" "rds" {
  count       = var.create_rds ? 1 : 0
  name        = "${var.project_name}-rds-sg"
  description = "RDS PostgreSQL SG"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "PostgreSQL from backend and worker"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.app.id]
  }

  # EKS pods (backend/worker) - managed node groups use the cluster security
  # group, so trusting it on 5432 admits exactly the cluster's nodes/pods.
  dynamic "ingress" {
    for_each = var.enable_eks ? [aws_eks_cluster.main[0].vpc_config[0].cluster_security_group_id] : []
    content {
      description     = "PostgreSQL from EKS pods"
      from_port       = 5432
      to_port         = 5432
      protocol        = "tcp"
      security_groups = [ingress.value]
    }
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-rds-sg" })
}

# EC2 instance role/profile: the app talks to S3 and SNS using temporary
# credentials handed to the instance by AWS, rather than long-lived access
# keys baked into .env files or committed to Git.
resource "aws_iam_role" "ec2_role" {
  name = "${var.project_name}-ec2-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_instance_profile" "ec2_profile" {
  name = "${var.project_name}-ec2-profile"
  role = aws_iam_role.ec2_role.name
}

# force_destroy lets `terraform destroy` remove the bucket even if the app
# has written objects into it - acceptable here since this is disposable
# course-project data, not something that needs a manual-empty safety net.
resource "aws_s3_bucket" "cv" {
  bucket        = "${var.project_name}-cv-${random_id.suffix.hex}"
  force_destroy = true
  tags          = merge(local.common_tags, { Name = "${var.project_name}-cv-bucket" })
}

# Blocks every path to public access (ACLs, bucket policy) - the backend
# reaches objects only via authenticated SDK calls using the IAM role above,
# so the bucket itself never needs to be public.
resource "aws_s3_bucket_public_access_block" "cv" {
  bucket                  = aws_s3_bucket.cv.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_sns_topic" "events" {
  name = "${var.project_name}-events"
  tags = local.common_tags
}

# AWS requires the subscriber to click a confirmation link sent to
# var.sns_email before the subscription is "Confirmed" - Terraform creates
# the subscription but can't click that link for you, so check your inbox
# after the first apply or SNS publishes will silently have no recipient.
resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.events.arn
  protocol  = "email"
  endpoint  = var.sns_email
}

# Least-privilege on purpose: this policy names the exact bucket and exact
# topic created above (never "*"), and only the S3/SNS actions the backend
# code actually calls (app/backend/app.py's /s3/upload and /sns/publish) -
# nothing broader is granted just because it might be convenient later.
resource "aws_iam_role_policy" "ec2_policy" {
  name = "${var.project_name}-ec2-policy"
  role = aws_iam_role.ec2_role.id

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

# This is the project's database infrastructure (assignment requirement:
# "use RDS, choose MySQL/PostgreSQL, create table(s), do at least one write
# and one read"). Engine = PostgreSQL 15 per the Mission 2 spec, which
# mandates Postgres specifically. Confined to the two private subnets so it
# is never reachable from a public IP - only from aws_security_group.rds
# above (backend/worker). var.create_rds exists purely so the DB can be
# skipped on cheap iterative applies while testing other resources; it
# defaults to true and must stay true for a real submission/demo.
resource "aws_db_subnet_group" "main" {
  count      = var.create_rds ? 1 : 0
  name       = "${var.project_name}-db-subnet-group"
  subnet_ids = [aws_subnet.private_a.id, aws_subnet.private_b.id]
  tags       = local.common_tags
}

# publicly_accessible = false: even with a correct SG, RDS would otherwise
# still hand out a publicly-routable endpoint. skip_final_snapshot + no
# deletion_protection are intentional for a disposable course environment -
# `terraform destroy` should not require a manual snapshot step or manual
# console click to remove protection first.
resource "aws_db_instance" "postgres" {
  count                  = var.create_rds ? 1 : 0
  identifier             = "${var.project_name}-postgres"
  allocated_storage      = 20
  max_allocated_storage  = 50
  engine                 = "postgres"
  engine_version         = "15"
  instance_class         = "db.t3.micro"
  db_name                = var.db_name
  username               = var.db_username
  password               = var.db_password
  db_subnet_group_name   = aws_db_subnet_group.main[0].name
  vpc_security_group_ids = [aws_security_group.rds[0].id]
  publicly_accessible    = false
  skip_final_snapshot    = true
  deletion_protection    = false
  tags                   = merge(local.common_tags, { Name = "${var.project_name}-postgres" })
}

# SSH access mechanism (assignment: "key pair or another documented access
# method"). Registered from var.ssh_public_key when provided; otherwise the
# instances reference an existing key pair called var.key_name.
resource "aws_key_pair" "main" {
  count      = var.enable_ec2_stack && var.ssh_public_key != "" ? 1 : 0
  key_name   = var.key_name
  public_key = var.ssh_public_key
  tags       = merge(local.common_tags, { Name = var.key_name })
}

# The three application servers required by the assignment, one role each,
# each on its own EC2 instance. Only frontend sits in a public subnet -
# backend/worker are private and reached only through nginx (see the SGs
# above). All three carry the ec2_profile IAM role so the app can call
# S3/SNS without static credentials.
resource "aws_instance" "frontend" {
  count                  = local.ec2_count
  ami                    = local.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public_a.id
  vpc_security_group_ids = [aws_security_group.frontend.id]
  key_name               = local.key_name

  # IMDSv2 only (no unauthenticated v1 metadata calls). Hop limit 2 because the
  # services run in Docker containers: the extra network hop through the
  # docker bridge would drop IMDS replies at the default limit of 1, and the
  # app could not fetch the instance-role credentials it uses for S3/SNS.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }
  iam_instance_profile = aws_iam_instance_profile.ec2_profile.name

  tags = merge(local.common_tags, { Name = "${var.project_name}-frontend-nginx", Role = "frontend" })
}

resource "aws_instance" "backend" {
  count                  = local.ec2_count
  ami                    = local.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.private_a.id
  vpc_security_group_ids = [aws_security_group.app.id]
  key_name               = local.key_name

  # IMDSv2 only (no unauthenticated v1 metadata calls). Hop limit 2 because the
  # services run in Docker containers: the extra network hop through the
  # docker bridge would drop IMDS replies at the default limit of 1, and the
  # app could not fetch the instance-role credentials it uses for S3/SNS.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }
  iam_instance_profile = aws_iam_instance_profile.ec2_profile.name

  tags = merge(local.common_tags, { Name = "${var.project_name}-backend-api", Role = "backend" })
}

resource "aws_instance" "worker" {
  count                  = local.ec2_count
  ami                    = local.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.private_b.id
  vpc_security_group_ids = [aws_security_group.app.id]
  key_name               = local.key_name

  # IMDSv2 only (no unauthenticated v1 metadata calls). Hop limit 2 because the
  # services run in Docker containers: the extra network hop through the
  # docker bridge would drop IMDS replies at the default limit of 1, and the
  # app could not fetch the instance-role credentials it uses for S3/SNS.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }
  iam_instance_profile = aws_iam_instance_profile.ec2_profile.name

  tags = merge(local.common_tags, { Name = "${var.project_name}-worker", Role = "worker" })
}

# Bootstraps itself via user_data (Docker + Ansible) instead of being
# configured by Ansible, since this IS the Ansible controller - it has to be
# ready to run playbooks against the other three before Ansible exists on
# it. Everything after this point (nginx, backend/worker containers, env
# files) is Ansible's job, not Terraform's - see ansible/site.yml.
resource "aws_instance" "ansible" {
  count                  = local.ec2_count
  ami                    = local.ami_id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public_a.id
  vpc_security_group_ids = [aws_security_group.ansible.id]
  key_name               = local.key_name

  # IMDSv2 only (no unauthenticated v1 metadata calls). Hop limit 2 because the
  # services run in Docker containers: the extra network hop through the
  # docker bridge would drop IMDS replies at the default limit of 1, and the
  # app could not fetch the instance-role credentials it uses for S3/SNS.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }
  iam_instance_profile = aws_iam_instance_profile.ec2_profile.name

  user_data = <<-EOF
    #!/bin/bash
    set -eux
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y software-properties-common git unzip curl python3-pip python3-venv docker.io
    add-apt-repository --yes --update ppa:ansible/ansible || true
    apt-get install -y ansible || pip3 install --break-system-packages ansible || pip3 install ansible
    systemctl enable --now docker
    usermod -aG docker ubuntu || true
  EOF

  tags = merge(local.common_tags, { Name = "${var.project_name}-ansible-controller", Role = "ansible-controller" })
}

# Fronts the nginx instance so the exposed URL doesn't depend on one
# instance's public IP (which would change on stop/start). A Network Load
# Balancer is used rather than an ALB since there's a single TCP target and
# no need for HTTP-layer routing.
resource "aws_lb" "frontend_nlb" {
  count              = local.ec2_count
  name               = substr("${var.project_name}-nlb", 0, 32)
  internal           = false
  load_balancer_type = "network"
  subnets            = [aws_subnet.public_a.id, aws_subnet.public_b.id]

  tags = merge(local.common_tags, { Name = "${var.project_name}-nlb" })
}

resource "aws_lb_target_group" "frontend_http" {
  count       = local.ec2_count
  name        = substr("${var.project_name}-tg-80", 0, 32)
  port        = 80
  protocol    = "TCP"
  vpc_id      = aws_vpc.main.id
  target_type = "instance"

  health_check {
    enabled  = true
    protocol = "TCP"
    port     = "80"
  }

  tags = merge(local.common_tags, { Name = "${var.project_name}-frontend-tg" })
}

resource "aws_lb_target_group_attachment" "frontend" {
  count            = local.ec2_count
  target_group_arn = aws_lb_target_group.frontend_http[0].arn
  target_id        = aws_instance.frontend[0].id
  port             = 80
}

resource "aws_lb_listener" "http" {
  count             = local.ec2_count
  load_balancer_arn = aws_lb.frontend_nlb[0].arn
  port              = 80
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.frontend_http[0].arn
  }
}

# The EC2 stack became optional (count = local.ec2_count). These tell
# Terraform that an existing un-indexed resource IS index [0] now, so a
# state created before the change is migrated in place - not destroyed and
# re-created.
moved {
  from = aws_instance.frontend
  to   = aws_instance.frontend[0]
}
moved {
  from = aws_instance.backend
  to   = aws_instance.backend[0]
}
moved {
  from = aws_instance.worker
  to   = aws_instance.worker[0]
}
moved {
  from = aws_instance.ansible
  to   = aws_instance.ansible[0]
}
moved {
  from = aws_lb.frontend_nlb
  to   = aws_lb.frontend_nlb[0]
}
moved {
  from = aws_lb_target_group.frontend_http
  to   = aws_lb_target_group.frontend_http[0]
}
moved {
  from = aws_lb_target_group_attachment.frontend
  to   = aws_lb_target_group_attachment.frontend[0]
}
moved {
  from = aws_lb_listener.http
  to   = aws_lb_listener.http[0]
}
