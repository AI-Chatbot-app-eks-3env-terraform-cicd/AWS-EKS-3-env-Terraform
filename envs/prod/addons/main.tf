terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.38"
    }
  }

  backend "s3" {
    bucket       = "newtechai-tfstate-522317846018-aps1"
    key          = "envs/prod/addons.tfstate"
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
      Stage       = "addons"
    }
  }
}
# Stage 2: in-cluster add-ons (LB controller, Argo CD, root app, namespaces).
# Talks to the private EKS API, so it must run on the CodeBuild runner in this VPC.

locals {
  cluster_name = "newtechai-prod"
  boundary_arn = "arn:aws:iam::522317846018:policy/bootstrap-newtechai-workload-boundary"
  k8s_exec = {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", local.cluster_name, "--region", "ap-south-1"]
  }
}

data "aws_eks_cluster" "this" {
  name = local.cluster_name
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
  exec {
    api_version = local.k8s_exec.api_version
    command     = local.k8s_exec.command
    args        = local.k8s_exec.args
  }
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
    exec                   = local.k8s_exec
  }
}

module "cluster_addons" {
  source = "../../../modules/cluster-addons"

  cluster_name                 = local.cluster_name
  vpc_id                       = data.aws_eks_cluster.this.vpc_config[0].vpc_id
  region                       = "ap-south-1"
  env                          = "prod"
  iam_permissions_boundary_arn = local.boundary_arn
  enable_ai                    = false # AI chatbot (Argo CD root app + ai-chat namespace)
  lb_controller_replicas       = 2
}