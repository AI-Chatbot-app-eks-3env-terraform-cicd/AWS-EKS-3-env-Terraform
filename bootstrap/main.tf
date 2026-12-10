# One-time bootstrap: remote state bucket + GitHub OIDC role for the pipeline.
# Applied locally ONCE with local state (the pipeline cannot create what it needs to run).

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Bootstrap was first applied with local state, then migrated here (terraform init -migrate-state).
  # The infra pipeline cannot read or write this key (its policy only allows envs/*).
  backend "s3" {
    bucket       = "newtechai-tfstate-522317846018-aps1"
    key          = "bootstrap/terraform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = var.project, ManagedBy = "terraform", Component = "bootstrap" }
  }
}

variable "region" {
  type    = string
  default = "ap-south-1"
}

variable "project" {
  type    = string
  default = "newtechai"
}

variable "state_bucket_name" {
  type    = string
  default = "newtechai-tfstate-522317846018-aps1"
}

variable "github_repo" {
  description = "Infra repo allowed to assume the pipeline role (owner/name)."
  type        = string
  default     = "AI-Chatbot-app-eks-3env-terraform-cicd/AWS-EKS-3-env-Terraform"
}

# ---------- State bucket (S3 native locking, no DynamoDB needed) ----------
resource "aws_s3_bucket" "state" {
  bucket = var.state_bucket_name
  lifecycle { prevent_destroy = true }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "tls_only" {
  bucket = aws_s3_bucket.state.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

# ---------- GitHub OIDC + pipeline role ----------
# The account already has a GitHub OIDC provider (only one per URL is allowed),
# so we reference it instead of creating a new one.
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repo}:*"]
    }
  }
}

resource "aws_iam_role" "pipeline" {
  name                 = "${var.project}-github-terraform"
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = 3600
}

# Scoped policy (see pipeline-policy.tf), not AdministratorAccess.
resource "aws_iam_role_policy_attachment" "pipeline" {
  role       = aws_iam_role.pipeline.name
  policy_arn = aws_iam_policy.pipeline.arn
}

# ---------- App repo CI role (least privilege) ----------
# Used by the app repo pipelines: push/copy images in ECR, and (option 1 only) run helm
# against the opt1-app namespace. Kubernetes permissions come from EKS access entries.
variable "github_app_repo" {
  type    = string
  default = "AI-Chatbot-app-eks-3env-terraform-cicd/Github-action-cicd-helm-3-env-aws-eks"
}

data "aws_caller_identity" "current" {}

data "aws_iam_policy_document" "app_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_app_repo}:*"]
    }
  }
}

data "aws_iam_policy_document" "app_ci" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid = "EcrPushPull"
    actions = [
      "ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload",
      "ecr:DescribeImages", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload",
      "ecr:PutImage", "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:${var.region}:${data.aws_caller_identity.current.account_id}:repository/${var.project}/*"]
  }
  statement {
    sid       = "EksDescribe"
    actions   = ["eks:DescribeCluster"]
    resources = ["arn:aws:eks:${var.region}:${data.aws_caller_identity.current.account_id}:cluster/${var.project}-*"]
  }
}

resource "aws_iam_role" "app_ci" {
  name                 = "${var.project}-github-app-ci"
  assume_role_policy   = data.aws_iam_policy_document.app_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "app_ci" {
  name   = "ecr-eks"
  role   = aws_iam_role.app_ci.id
  policy = data.aws_iam_policy_document.app_ci.json
}

# ---------- GitHub connection for the CodeBuild runners ----------
# Created as PENDING. Approve it once in the console:
# Developer Tools > Settings > Connections > newtechai-github > Update pending connection.
resource "aws_codeconnections_connection" "github" {
  name          = "${var.project}-github"
  provider_type = "GitHub"
}

output "github_connection_arn" { value = aws_codeconnections_connection.github.arn }

# ---------- AI chatbot repo CI role ----------
# Only pushes/copies images in the ai-chat ECR repos. No cluster access: Argo CD deploys.
variable "github_ai_repo" {
  type    = string
  default = "AI-Chatbot-app-eks-3env-terraform-cicd/Ai-app-chatbot-aws-eks-3-env"
}

data "aws_iam_policy_document" "ai_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_ai_repo}:*"]
    }
  }
}

data "aws_iam_policy_document" "ai_ci" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid = "EcrPushPullAiChat"
    actions = [
      "ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload",
      "ecr:DescribeImages", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload",
      "ecr:PutImage", "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:${var.region}:${data.aws_caller_identity.current.account_id}:repository/${var.project}/*/ai-chat"]
  }
}

resource "aws_iam_role" "ai_ci" {
  name                 = "${var.project}-github-ai-ci"
  assume_role_policy   = data.aws_iam_policy_document.ai_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "ai_ci" {
  name   = "ecr-ai-chat"
  role   = aws_iam_role.ai_ci.id
  policy = data.aws_iam_policy_document.ai_ci.json
}

output "ai_ci_role_arn" { value = aws_iam_role.ai_ci.arn }

output "state_bucket" { value = aws_s3_bucket.state.id }
output "pipeline_role_arn" { value = aws_iam_role.pipeline.arn }
output "app_ci_role_arn" { value = aws_iam_role.app_ci.arn }
