variable "project" { type = string }
variable "env" { type = string }
variable "vpc_cidr" { type = string }

variable "az_count" {
  type    = number
  default = 2
}

variable "single_nat_gateway" {
  description = "true = one shared NAT (cheap, dev/qa). false = one NAT per AZ (HA, prod)."
  type        = bool
}

variable "kubernetes_version" {
  type    = string
  default = "1.33"
}

variable "api_public_access_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint. Auth is still IAM-based."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "admin_principal_arns" {
  description = "Extra IAM principals (name => ARN) given cluster-admin via EKS access entries."
  type        = map(string)
  default     = {}
}

variable "node_instance_types" { type = list(string) }
variable "node_capacity_type" {
  type    = string
  default = "ON_DEMAND"
}
variable "node_min" { type = number }
variable "node_desired" { type = number }
variable "node_max" { type = number }

variable "cluster_log_types" {
  type    = list(string)
  default = ["audit", "authenticator"]
}
variable "log_retention_days" {
  type    = number
  default = 14
}

variable "ecr_repositories" {
  type    = list(string)
  default = ["opt1-app", "opt2-app", "ai-chat"]
}
variable "ecr_keep_images" {
  type    = number
  default = 20
}

variable "app_deployer_role_arn" {
  description = "IAM role of the app repo pipeline. Gets namespace-scoped edit access. null = none."
  type        = string
  default     = null
}

variable "app_deployer_namespaces" {
  type    = list(string)
  default = ["opt1-app"]
}
variable "endpoint_public_access" {
  description = "false (default) = EKS API reachable only from inside the VPC."
  type        = bool
  default     = false
}

variable "iam_permissions_boundary_arn" {
  description = "Permission boundary attached to every IAM role this module creates."
  type        = string
}
# ---------------- CodeBuild runners ----------------
variable "github_connection_arn" {
  description = "CodeConnections (GitHub) connection ARN, created in bootstrap and approved in the console."
  type        = string
}

variable "runner_repos" {
  description = "Runner name => GitHub repo URL. One CodeBuild runner project per entry."
  type        = map(string)
}

variable "runner_allowed_github_user_ids" {
  description = "Numeric GitHub user IDs whose workflow jobs the runners will pick up."
  type        = list(string)
}

variable "runner_compute_type" {
  type    = string
  default = "BUILD_GENERAL1_SMALL"
}

# ---------------- Bastion ----------------
variable "enable_bastion" {
  type    = bool
  default = true
}

variable "bastion_instance_type" {
  type    = string
  default = "t4g.nano"
}
# ---------------- AI node group (Ollama) ----------------
variable "ai_node_group" {
  description = "Optional tainted node group for AI workloads. Off by default."
  type = object({
    enabled        = bool
    instance_types = optional(list(string), ["t4g.medium"])
    ami_type       = optional(string, "AL2023_ARM_64_STANDARD")
    capacity_type  = optional(string, "SPOT")
    desired        = optional(number, 0)
    max            = optional(number, 1)
  })
  default = { enabled = false }
}