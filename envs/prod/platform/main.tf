terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    bucket       = "newtechai-tfstate-522317846018-aps1"
    key          = "envs/prod/platform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = "ap-south-1"
  default_tags {
    tags = {
      Project     = "newtechai"
      Environment = "prod"
      ManagedBy   = "terraform"
      Stage       = "platform"
    }
  }
}
# Stage 1: VPC, private EKS cluster, ECR, CodeBuild runners, SSM bastion.
# Uses only AWS APIs, so it runs on a GitHub-hosted runner.

locals {
  boundary_arn = "arn:aws:iam::522317846018:policy/bootstrap-newtechai-workload-boundary"
}

# Created in bootstrap; must be AVAILABLE (approved in the console) before this stage is applied.
data "aws_codestarconnections_connection" "github" {
  name = "newtechai-github"

  lifecycle {
    postcondition {
      condition     = self.connection_status == "AVAILABLE"
      error_message = "GitHub connection newtechai-github is not AVAILABLE. Approve it in the console: Developer Tools > Settings > Connections."
    }
  }
}

module "platform" {
  source = "../../../modules/platform"

  project  = "newtechai"
  env      = "prod"
  vpc_cidr = "10.30.0.0/16"
  az_count = 3

  # ---- POC settings (low cost). Real production values are in the comments. ----
  single_nat_gateway = false # one NAT per AZ (HA)

  node_instance_types = ["t3.medium", "t3a.medium"] # prod: ["m6i.large"]
  node_capacity_type  = "SPOT"                      # prod: "ON_DEMAND"
  node_min            = 1                           # prod: 3
  node_desired        = 2                           # prod: 3
  node_max            = 3                           # prod: 6

  cluster_log_types  = ["audit", "authenticator"] # prod: ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  log_retention_days = 14                         # prod: 90

  # Private API only. Reached from the CodeBuild runners and the SSM bastion.
  endpoint_public_access = false

  iam_permissions_boundary_arn = local.boundary_arn

  admin_principal_arns = {
    pipeline        = "arn:aws:iam::522317846018:role/newtechai-github-terraform"
    terraform-admin = "arn:aws:iam::522317846018:user/terraform-admin"
  }

  # App repo pipeline (option 1 helm deploys) -> edit rights in opt1-app namespace only.
  app_deployer_role_arn = "arn:aws:iam::522317846018:role/newtechai-github-app-ci"

  github_connection_arn = data.aws_codestarconnections_connection.github.arn
  runner_repos = {
    tf  = "https://github.com/AI-Chatbot-app-eks-3env-terraform-cicd/AWS-EKS-3-env-Terraform.git"
    app = "https://github.com/AI-Chatbot-app-eks-3env-terraform-cicd/Github-action-cicd-helm-3-env-aws-eks.git"
  }
  runner_allowed_github_user_ids = ["109482275"] # MadhavSake

  enable_bastion = true # set false to stop paying for it

  # AI chatbot POC: Ollama runs on this tainted ARM Spot node group. Starts at 0 nodes;
  # turn it on/off with scripts/ai-node.ps1.
  ai_node_group = {
    enabled        = false
    instance_types = ["t4g.medium"] # 2 vCPU, 4 GB: enough for qwen2.5:1.5b
    capacity_type  = "SPOT"
    desired        = 0
    max            = 1
  }
}

output "cluster_name" { value = module.platform.cluster_name }
output "ecr_repository_urls" { value = module.platform.ecr_repository_urls }
output "runner_project_names" { value = module.platform.runner_project_names }
output "bastion_instance_id" { value = module.platform.bastion_instance_id }