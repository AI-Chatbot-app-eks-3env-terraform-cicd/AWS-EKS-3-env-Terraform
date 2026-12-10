# CodeBuild-hosted GitHub Actions runners inside this VPC.
# Jobs with `runs-on: codebuild-<project>-${{ github.run_id }}-${{ github.run_attempt }}`
# run here, so they can reach the private EKS API. Each job gets a fresh container.
#
# The runner role itself has almost no AWS rights (logs, VPC ENIs, the GitHub connection).
# Workflows still assume their own role via GitHub OIDC, exactly like on GitHub-hosted runners.

locals {
  # The same connection can be addressed as codeconnections or codestar-connections.
  connection_arns = distinct([
    var.github_connection_arn,
    replace(var.github_connection_arn, ":codestar-connections:", ":codeconnections:"),
    replace(var.github_connection_arn, ":codeconnections:", ":codestar-connections:"),
  ])
  runner_names = { for k, _ in var.runner_repos : k => "${local.cluster_name}-${k}-runner" }
}

resource "aws_security_group" "runner" {
  name        = "${local.cluster_name}-runner"
  description = "CodeBuild GitHub Actions runners"
  vpc_id      = module.vpc.vpc_id

  egress {
    description = "Outbound to GitHub, AWS APIs, EKS API"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.cluster_name}-runner" }
}

data "aws_iam_policy_document" "runner_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "runner" {
  name                 = "${local.cluster_name}-runner"
  assume_role_policy   = data.aws_iam_policy_document.runner_trust.json
  permissions_boundary = var.iam_permissions_boundary_arn
}

data "aws_iam_policy_document" "runner" {
  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [for n in values(local.runner_names) : "arn:aws:logs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/codebuild/${n}:*"]
  }
  statement {
    sid = "VpcEni"
    actions = [
      "ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface", "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeDhcpOptions", "ec2:DescribeSubnets", "ec2:DescribeSecurityGroups", "ec2:DescribeVpcs",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "VpcEniPermission"
    actions   = ["ec2:CreateNetworkInterfacePermission"]
    resources = ["arn:aws:ec2:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:network-interface/*"]
    condition {
      test     = "ArnEquals"
      variable = "ec2:Subnet"
      values   = [for id in module.vpc.private_subnets : "arn:aws:ec2:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:subnet/${id}"]
    }
    condition {
      test     = "StringEquals"
      variable = "ec2:AuthorizedService"
      values   = ["codebuild.amazonaws.com"]
    }
  }
  statement {
    sid = "GithubConnection"
    actions = [
      "codeconnections:GetConnection", "codeconnections:GetConnectionToken", "codeconnections:UseConnection",
      "codestar-connections:GetConnection", "codestar-connections:GetConnectionToken", "codestar-connections:UseConnection",
    ]
    resources = local.connection_arns
  }
}

resource "aws_iam_role_policy" "runner" {
  name   = "runner"
  role   = aws_iam_role.runner.id
  policy = data.aws_iam_policy_document.runner.json
}

resource "aws_cloudwatch_log_group" "runner" {
  for_each          = local.runner_names
  name              = "/aws/codebuild/${each.value}"
  retention_in_days = var.log_retention_days
}

resource "aws_codebuild_project" "runner" {
  for_each      = var.runner_repos
  name          = local.runner_names[each.key]
  description   = "GitHub Actions runner (${each.key}) in ${local.cluster_name} VPC"
  service_role  = aws_iam_role.runner.arn
  build_timeout = 60

  artifacts { type = "NO_ARTIFACTS" }

  environment {
    compute_type    = var.runner_compute_type
    image           = "aws/codebuild/amazonlinux-x86_64-standard:5.0"
    type            = "LINUX_CONTAINER"
    privileged_mode = false
  }

  source {
    type     = "GITHUB"
    location = each.value
    auth {
      type     = "CODECONNECTIONS"
      resource = var.github_connection_arn
    }
  }

  vpc_config {
    vpc_id             = module.vpc.vpc_id
    subnets            = module.vpc.private_subnets
    security_group_ids = [aws_security_group.runner.id]
  }

  logs_config {
    cloudwatch_logs { group_name = aws_cloudwatch_log_group.runner[each.key].name }
  }

  depends_on = [aws_iam_role_policy.runner]
}

# Only jobs started by the allowed GitHub users are picked up. The repos are public,
# so this stops a fork PR from running code inside the VPC.
resource "aws_codebuild_webhook" "runner" {
  for_each     = var.runner_repos
  project_name = aws_codebuild_project.runner[each.key].name
  build_type   = "BUILD"

  filter_group {
    filter {
      type    = "EVENT"
      pattern = "WORKFLOW_JOB_QUEUED"
    }
    filter {
      type    = "ACTOR_ACCOUNT_ID"
      pattern = "^(${join("|", var.runner_allowed_github_user_ids)})$"
    }
  }
}
