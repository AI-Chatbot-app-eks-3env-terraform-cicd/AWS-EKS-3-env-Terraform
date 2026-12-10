# Scoped permissions for the infra pipeline role (replaces AdministratorAccess).
#
# Can do:
#   - Manage VPC/EC2, EKS, ECR, CloudWatch Logs (the services this repo uses).
#   - Create IAM roles/policies whose name starts with "<project>-", and ONLY with the
#     workload permission boundary attached. The boundary caps what those roles can ever
#     do, so the pipeline cannot create an admin role and escalate through it.
#   - Manage KMS keys tagged Project=<project>, and its own Terraform state objects.
# Cannot do:
#   - Change the bootstrap roles, the boundary, or its own policy.
#   - Create IAM users or access keys.
#
# EC2 is not tag-scoped (Terraform needs many ec2:* calls). Moving prod to its own AWS
# account removes that remaining blast radius.

locals {
  acct       = data.aws_caller_identity.current.account_id
  iam_prefix = "${var.project}-"
  # Bootstrap-owned names do NOT match "<project>-*" for policies, so the pipeline cannot edit them.
  boundary_name        = "bootstrap-${var.project}-workload-boundary"
  pipeline_policy_name = "bootstrap-${var.project}-github-terraform"
  boundary_arn         = "arn:aws:iam::${local.acct}:policy/${local.boundary_name}"
  bootstrap_roles = [
    "arn:aws:iam::${local.acct}:role/${var.project}-github-terraform",
    "arn:aws:iam::${local.acct}:role/${var.project}-github-app-ci",
    "arn:aws:iam::${local.acct}:role/${var.project}-github-ai-ci",
  ]
}

# ---------------- Boundary for every role the pipeline creates ----------------
# Covers EKS cluster role, node role, and the AWS Load Balancer Controller role.
data "aws_iam_policy_document" "boundary" {
  statement {
    sid = "WorkloadServices"
    actions = [
      "ec2:*", "elasticloadbalancing:*", "autoscaling:*", "eks-auth:AssumeRoleForPodIdentity",
      "eks:*", "ecr:*", "logs:*", "cloudwatch:*",
      "ssm:*", "ssmmessages:*", "ec2messages:*", "s3:GetEncryptionConfiguration",
      "kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey",
      "kms:CreateGrant", "kms:ListGrants", "kms:RevokeGrant",
      "acm:DescribeCertificate", "acm:ListCertificates", "acm:GetCertificate",
      "wafv2:*", "waf-regional:*", "shield:*",
      "cognito-idp:DescribeUserPoolClient",
      "tag:GetResources", "tag:TagResources",
      "sts:GetCallerIdentity",
      "codeconnections:GetConnection", "codeconnections:GetConnectionToken", "codeconnections:UseConnection",
      "codestar-connections:GetConnection", "codestar-connections:GetConnectionToken", "codestar-connections:UseConnection",
      "iam:GetRole", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfiles",
      "iam:GetServerCertificate", "iam:ListServerCertificates",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "LbcServiceLinkedRole"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["elasticloadbalancing.amazonaws.com"]
    }
  }
}

resource "aws_iam_policy" "boundary" {
  name        = local.boundary_name
  description = "Permission boundary for roles created by the infra pipeline"
  policy      = data.aws_iam_policy_document.boundary.json
}

# ---------------- Pipeline policy ----------------
data "aws_iam_policy_document" "pipeline" {
  statement {
    sid = "CoreServices"
    actions = [
      "ec2:*", "eks:*", "ecr:*", "logs:*",
      "elasticloadbalancing:Describe*", "autoscaling:Describe*",
      "tag:GetResources", "sts:GetCallerIdentity",
      "ssm:GetParameter", "ssm:GetParameters",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "IamRead"
    actions   = ["iam:Get*", "iam:List*"]
    resources = ["*"]
  }

  statement {
    sid       = "IamCreateRoleOnlyWithBoundary"
    actions   = ["iam:CreateRole", "iam:PutRolePermissionsBoundary"]
    resources = ["arn:aws:iam::${local.acct}:role/${local.iam_prefix}*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [local.boundary_arn]
    }
  }

  statement {
    sid = "IamManageProjectRoles"
    actions = [
      "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy", "iam:TagRole", "iam:UntagRole",
      "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
      "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:TagInstanceProfile",
      "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
    ]
    resources = [
      "arn:aws:iam::${local.acct}:role/${local.iam_prefix}*",
      "arn:aws:iam::${local.acct}:instance-profile/${local.iam_prefix}*",
    ]
  }

  statement {
    sid = "IamManageProjectPolicies"
    actions = [
      "iam:CreatePolicy", "iam:DeletePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicyVersion",
      "iam:TagPolicy", "iam:UntagPolicy",
    ]
    resources = ["arn:aws:iam::${local.acct}:policy/${local.iam_prefix}*"]
  }

  statement {
    sid       = "PassProjectRolesToAwsServices"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${local.acct}:role/${local.iam_prefix}*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["eks.amazonaws.com", "ec2.amazonaws.com", "pods.eks.amazonaws.com", "codebuild.amazonaws.com"]
    }
  }

  statement {
    sid = "EksOidcProviders"
    actions = [
      "iam:CreateOpenIDConnectProvider", "iam:DeleteOpenIDConnectProvider",
      "iam:TagOpenIDConnectProvider", "iam:UntagOpenIDConnectProvider",
      "iam:UpdateOpenIDConnectProviderThumbprint",
      "iam:AddClientIDToOpenIDConnectProvider", "iam:RemoveClientIDFromOpenIDConnectProvider",
    ]
    resources = ["arn:aws:iam::${local.acct}:oidc-provider/oidc.eks.${var.region}.amazonaws.com/*"]
  }

  statement {
    sid       = "ServiceLinkedRoles"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values = [
        "eks.amazonaws.com", "eks-nodegroup.amazonaws.com",
        "autoscaling.amazonaws.com", "elasticloadbalancing.amazonaws.com", "spot.amazonaws.com",
      ]
    }
  }

  statement {
    sid       = "KmsCreateTaggedKeys"
    actions   = ["kms:CreateKey", "kms:TagResource"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/Project"
      values   = [var.project]
    }
  }

  statement {
    sid       = "KmsRead"
    actions   = ["kms:List*", "kms:Describe*", "kms:Get*"]
    resources = ["*"]
  }

  statement {
    sid = "KmsManageProjectKeys"
    actions = [
      "kms:CreateAlias", "kms:DeleteAlias", "kms:UpdateAlias",
      "kms:CreateGrant", "kms:RevokeGrant", "kms:RetireGrant",
      "kms:EnableKey", "kms:DisableKey", "kms:EnableKeyRotation", "kms:DisableKeyRotation",
      "kms:PutKeyPolicy", "kms:UpdateKeyDescription", "kms:TagResource", "kms:UntagResource",
      "kms:ScheduleKeyDeletion", "kms:CancelKeyDeletion",
      "kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey*",
    ]
    resources = ["arn:aws:kms:${var.region}:${local.acct}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project]
    }
  }

  statement {
    sid       = "KmsProjectAliases"
    actions   = ["kms:CreateAlias", "kms:DeleteAlias", "kms:UpdateAlias"]
    resources = ["arn:aws:kms:${var.region}:${local.acct}:alias/eks/${var.project}-*"]
  }

  statement {
    sid       = "StateBucketList"
    actions   = ["s3:ListBucket", "s3:GetBucketVersioning", "s3:GetBucketLocation"]
    resources = ["arn:aws:s3:::${var.state_bucket_name}"]
  }

  statement {
    sid       = "StateObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${var.state_bucket_name}/envs/*"]
  }

  statement {
    sid       = "CodeBuildRunners"
    actions   = ["codebuild:*"]
    resources = ["arn:aws:codebuild:${var.region}:${local.acct}:project/${local.iam_prefix}*"]
  }

  statement {
    sid       = "CodeBuildList"
    actions   = ["codebuild:List*", "codebuild:BatchGetProjects", "codeconnections:ListConnections", "codestar-connections:ListConnections"]
    resources = ["*"]
  }

  statement {
    sid = "UseGithubConnection"
    actions = [
      "codeconnections:GetConnection", "codeconnections:UseConnection", "codeconnections:PassConnection",
      "codestar-connections:GetConnection", "codestar-connections:UseConnection", "codestar-connections:PassConnection",
    ]
    resources = [
      aws_codeconnections_connection.github.arn,
      replace(aws_codeconnections_connection.github.arn, ":codeconnections:", ":codestar-connections:"),
    ]
  }

  # Explicit denies win over every allow above.
  statement {
    sid       = "DenyChangingBootstrapRoles"
    effect    = "Deny"
    actions   = ["iam:*"]
    resources = local.bootstrap_roles
  }

  statement {
    sid       = "DenyChangingBoundaryAndOwnPolicy"
    effect    = "Deny"
    actions   = ["iam:CreatePolicyVersion", "iam:DeletePolicy", "iam:DeletePolicyVersion", "iam:SetDefaultPolicyVersion"]
    resources = [local.boundary_arn, "arn:aws:iam::${local.acct}:policy/${local.pipeline_policy_name}"]
  }

  statement {
    sid       = "DenyRemovingBoundary"
    effect    = "Deny"
    actions   = ["iam:DeleteRolePermissionsBoundary"]
    resources = ["*"]
  }

  statement {
    sid       = "DenyIamUsersAndKeys"
    effect    = "Deny"
    actions   = ["iam:CreateUser", "iam:CreateAccessKey", "iam:CreateLoginProfile", "iam:AttachUserPolicy", "iam:PutUserPolicy"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "pipeline" {
  name        = local.pipeline_policy_name
  description = "Scoped permissions for the infra Terraform pipeline"
  policy      = data.aws_iam_policy_document.pipeline.json
}

output "workload_boundary_arn" { value = aws_iam_policy.boundary.arn }
