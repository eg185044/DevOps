# Office-hours schedule for the 4 EC2 servers (Jenkins steps 3/4 do the same
# thing on demand). Amazon EventBridge Scheduler calls EC2 StartInstances at
# 08:00 and StopInstances at 22:00 in var.schedule_timezone.
#
# Why AWS and not a Jenkins cron: it runs even when the laptop (and the local
# Jenkins) is off, and it needs no long-lived AWS keys - the scheduler assumes
# the small IAM role below, which can only start/stop these 4 instances.
#
# Safe across stop/start: private IPs stay the same, Docker and nginx are
# enabled at boot and the app containers use --restart unless-stopped. Public
# IPs DO change - use the NLB URL (website_url_nlb), which does not.
locals {
  ec2_schedule_on = var.enable_ec2_stack && var.ec2_schedule_enabled
  scheduled_instances = var.enable_ec2_stack ? [
    aws_instance.ansible[0], aws_instance.frontend[0], aws_instance.backend[0], aws_instance.worker[0],
  ] : []
}

data "aws_iam_policy_document" "scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "ec2_scheduler" {
  count              = local.ec2_schedule_on ? 1 : 0
  name               = "${var.project_name}-ec2-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume.json
}

resource "aws_iam_role_policy" "ec2_scheduler" {
  count = local.ec2_schedule_on ? 1 : 0
  name  = "start-stop-project-instances"
  role  = aws_iam_role.ec2_scheduler[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["ec2:StartInstances", "ec2:StopInstances"]
      Resource = [for i in local.scheduled_instances : i.arn]
    }]
  })
}

resource "aws_scheduler_schedule" "ec2" {
  for_each = local.ec2_schedule_on ? {
    start = { cron = var.ec2_start_cron, api = "startInstances" }
    stop  = { cron = var.ec2_stop_cron, api = "stopInstances" }
  } : {}

  name                         = "${var.project_name}-ec2-${each.key}"
  description                  = "${each.key} the 4 ${var.project_name} EC2 servers"
  schedule_expression          = each.value.cron
  schedule_expression_timezone = var.schedule_timezone

  flexible_time_window {
    mode = "OFF"
  }

  target {
    # Universal target: calls the EC2 API directly, no Lambda needed.
    arn      = "arn:aws:scheduler:::aws-sdk:ec2:${each.value.api}"
    role_arn = aws_iam_role.ec2_scheduler[0].arn
    input    = jsonencode({ InstanceIds = [for i in local.scheduled_instances : i.id] })
  }
}
