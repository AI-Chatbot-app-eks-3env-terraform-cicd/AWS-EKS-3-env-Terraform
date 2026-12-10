# In-cluster add-ons: AWS Load Balancer Controller, Argo CD, the option-2 Argo CD
# Application, and the option-1 namespace.

terraform {
  required_providers {
    aws        = { source = "hashicorp/aws" }
    helm       = { source = "hashicorp/helm" }
    kubernetes = { source = "hashicorp/kubernetes" }
  }
}

variable "cluster_name" { type = string }
variable "vpc_id" { type = string }
variable "region" { type = string }
variable "env" { type = string }
variable "iam_permissions_boundary_arn" { type = string }

variable "lb_controller_replicas" {
  type    = number
  default = 1
}

variable "argocd_chart_version" {
  type    = string
  default = "10.20.6"
}

variable "app_repo_url" {
  type    = string
  default = "https://github.com/AI-Chatbot-app-eks-3env-terraform-cicd/Github-action-cicd-helm-3-env-aws-eks.git"
}

variable "enable_ai" {
  description = "Deploy the AI chatbot stack (Argo CD root app + ai-chat namespace)."
  type        = bool
  default     = false
}

variable "ai_repo_url" {
  type    = string
  default = "https://github.com/AI-Chatbot-app-eks-3env-terraform-cicd/Ai-app-chatbot-aws-eks-3-env.git"
}

variable "app_repo_revision" {
  type    = string
  default = "main"
}

# ---------------- AWS Load Balancer Controller ----------------
module "lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                            = "${var.cluster_name}-aws-lbc"
  attach_aws_lb_controller_policy = true
  policy_name_prefix              = "${var.cluster_name}-"
  permissions_boundary_arn        = var.iam_permissions_boundary_arn

  associations = {
    this = {
      cluster_name    = var.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

resource "helm_release" "lb_controller" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = "3.7.1"

  values = [yamlencode({
    clusterName  = var.cluster_name
    region       = var.region
    vpcId        = var.vpc_id
    replicaCount = var.lb_controller_replicas
    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller"
    }
  })]

  depends_on = [module.lb_controller_pod_identity]
}

# ---------------- Argo CD (option 2) ----------------
# UI is not exposed publicly. Use: kubectl -n argocd port-forward svc/argocd-server 8080:443
resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_chart_version

  values = [yamlencode({
    dex           = { enabled = false } # no SSO for the POC
    notifications = { enabled = false }
    server        = { service = { type = "ClusterIP" } }
  })]

  # LB controller installs a Service webhook; install it first so Argo CD's Services are admitted.
  depends_on = [helm_release.lb_controller]
}

# App-of-apps: Terraform creates ONE root Application per cluster. It syncs
# option2-argocd/argocd/<env>/ from the app repo, which holds the AppProject and the
# real Application. App changes then live in Git, not in Terraform.
locals {
  root_apps = merge(
    { "root-${var.env}" = { repo = var.app_repo_url, path = "option2-argocd/argocd/${var.env}" } },
    { for k, on in { "root-ai-${var.env}" = var.enable_ai } : k => { repo = var.ai_repo_url, path = "argocd/${var.env}" } if on },
  )
}

resource "helm_release" "argocd_apps" {
  name       = "argocd-apps"
  namespace  = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-apps"
  version    = "2.0.10"

  values = [yamlencode({
    applications = {
      for name, src in local.root_apps : name => {
        namespace = "argocd"
        project   = "default"
        source = {
          repoURL        = src.repo
          targetRevision = var.app_repo_revision
          path           = src.path
        }
        destination = {
          server    = "https://kubernetes.default.svc"
          namespace = "argocd"
        }
        syncPolicy = {
          automated = { prune = true, selfHeal = true }
        }
      }
    }
  })]

  depends_on = [helm_release.argocd, kubernetes_namespace_v1.ai, kubernetes_storage_class_v1.gp3]
}

# ---------------- Option 1 namespace ----------------
# Pre-created so the app CI role only needs namespace-scoped edit rights.
resource "kubernetes_namespace_v1" "opt1" {
  metadata {
    name   = "opt1-app"
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
}

# ---------------- Storage ----------------
# EKS with the EBS CSI add-on has no default StorageClass. gp3 is cheaper and faster than gp2.
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name        = "gp3"
    annotations = { "storageclass.kubernetes.io/is-default-class" = "true" }
  }
  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type      = "gp3"
    encrypted = "true"
  }
}

# ---------------- AI chatbot namespace ----------------
# Ollama's official image runs as root, so this namespace enforces the "baseline" pod
# security level (no privileged pods, no host access) and warns on "restricted".
resource "kubernetes_namespace_v1" "ai" {
  count = var.enable_ai ? 1 : 0
  metadata {
    name = "ai-chat"
    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/warn"    = "restricted"
    }
  }
}

# Caps what the AI namespace can take from the cluster.
resource "kubernetes_resource_quota_v1" "ai" {
  count = var.enable_ai ? 1 : 0
  metadata {
    name      = "ai-chat-quota"
    namespace = kubernetes_namespace_v1.ai[0].metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"           = "3"
      "requests.memory"        = "4Gi"
      "limits.memory"          = "6Gi"
      "persistentvolumeclaims" = "2"
      "requests.storage"       = "30Gi"
    }
  }
}