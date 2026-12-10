data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs             = slice(data.aws_availability_zones.available.names, 0, var.az_count)
  private_subnets = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 8, 200 + i)]
  cluster_name    = "${var.project}-${var.env}"

  # Security groups allowed to reach the private EKS API on 443.
  api_client_sgs = merge(
    { runner = aws_security_group.runner.id },
    # keys depend only on a known bool, so for_each can be planned before apply
    { for k, on in { bastion = var.enable_bastion } : k => aws_security_group.bastion[0].id if on },
  )
}

# ---------------- VPC ----------------
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = local.cluster_name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets = local.private_subnets
  public_subnets  = local.public_subnets

  enable_nat_gateway     = true
  single_nat_gateway     = var.single_nat_gateway
  one_nat_gateway_per_az = !var.single_nat_gateway

  enable_dns_hostnames = true
  enable_dns_support   = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

# ---------------- EKS ----------------
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = local.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  endpoint_public_access       = var.endpoint_public_access
  endpoint_public_access_cidrs = var.api_public_access_cidrs
  endpoint_private_access      = true

  security_group_additional_rules = {
    for k, sg in local.api_client_sgs : "${k}_https" => {
      description              = "EKS API from ${k}"
      type                     = "ingress"
      protocol                 = "tcp"
      from_port                = 443
      to_port                  = 443
      source_security_group_id = sg
    }
  }

  enabled_log_types                      = var.cluster_log_types
  cloudwatch_log_group_retention_in_days = var.log_retention_days

  enable_irsa = true

  # Every role gets the workload boundary; names start with the project prefix.
  iam_role_permissions_boundary = var.iam_permissions_boundary_arn

  # Cluster admins are explicit (pipeline role + terraform-admin user), not "whoever created it".
  enable_cluster_creator_admin_permissions = false
  access_entries = merge(
    {
      for name, arn in var.admin_principal_arns : name => {
        principal_arn = arn
        policy_associations = {
          admin = {
            policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    },
    # App CI role (option 1 helm deploys): edit rights ONLY in its own namespaces.
    var.app_deployer_role_arn == null ? {} : {
      app-deployer = {
        principal_arn = var.app_deployer_role_arn
        policy_associations = {
          edit = {
            policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
            access_scope = { type = "namespace", namespaces = var.app_deployer_namespaces }
          }
        }
      }
    }
  )

  addons = {
    coredns    = {}
    kube-proxy = {}
    vpc-cni = {
      before_compute = true
      # Enforce Kubernetes NetworkPolicy (used to let only the chatbot reach Ollama).
      configuration_values = jsonencode({ enableNetworkPolicy = "true" })
    }
    eks-pod-identity-agent = { before_compute = true }
    aws-ebs-csi-driver     = {}
    metrics-server         = {} # needed by HPA
  }

  eks_managed_node_groups = merge({
    default = {
      ami_type = "AL2023_x86_64_STANDARD"

      iam_role_name                 = "${local.cluster_name}-node"
      iam_role_permissions_boundary = var.iam_permissions_boundary_arn
      instance_types                = var.node_instance_types
      capacity_type                 = var.node_capacity_type

      min_size     = var.node_min
      desired_size = var.node_desired
      max_size     = var.node_max

      iam_role_additional_policies = {
        ebs_csi = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
        ssm     = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      metadata_options = {
        http_tokens                 = "required"
        http_put_response_hop_limit = 2
      }
    }
    },
    # Optional node group for AI workloads (Ollama). Tainted, so only pods that tolerate
    # workload=ai land here and normal apps never compete with the model for CPU/RAM.
    # Keys depend only on a known bool, so this can be planned before apply.
    { for k, on in { ai = var.ai_node_group.enabled } : k => {
      ami_type          = var.ai_node_group.ami_type

      iam_role_name                 = "${local.cluster_name}-ai-node"
      iam_role_permissions_boundary = var.iam_permissions_boundary_arn
      instance_types                = var.ai_node_group.instance_types
      capacity_type                 = var.ai_node_group.capacity_type

      # min 0: scale to zero when not in use (scripts/ai-node.ps1). After creation EKS keeps
      # whatever desired size you set; Terraform does not reset it.
      min_size     = 0
      desired_size = var.ai_node_group.desired
      max_size     = var.ai_node_group.max

      disk_size = 20
      labels    = { workload = "ai" }
      taints = {
        ai = { key = "workload", value = "ai", effect = "NO_SCHEDULE" }
      }

      iam_role_additional_policies = {
        ebs_csi = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
        ssm     = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      metadata_options = {
        http_tokens                 = "required"
        http_put_response_hop_limit = 2
      }
    } if on }
  )
}

# ---------------- ECR ----------------
resource "aws_ecr_repository" "app" {
  for_each             = toset(var.ecr_repositories)
  name                 = "${var.project}/${var.env}/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = var.env != "prod"

  image_scanning_configuration { scan_on_push = true }
  encryption_configuration { encryption_type = "AES256" }
}

resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep last ${var.ecr_keep_images} images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = var.ecr_keep_images }
      action       = { type = "expire" }
    }]
  })
}
