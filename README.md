# newtechai EKS infrastructure (dev / qa / prod)

Terraform for three isolated environments on AWS EKS in `ap-south-1`, one AWS account.
The application, Helm chart and app pipelines live in
[Github-action-cicd-helm-3-env-aws-eks](https://github.com/AI-Chatbot-app-eks-3env-terraform-cicd/Github-action-cicd-helm-3-env-aws-eks).

## Layout

```
bootstrap/                 one-time: state bucket, GitHub connection, pipeline roles, IAM boundary
modules/platform/          VPC, private EKS, ECR, CodeBuild runners, SSM bastion
modules/cluster-addons/    AWS Load Balancer Controller, Argo CD, root app, namespaces
envs/<env>/platform/       stage 1 (state: envs/<env>/platform.tfstate)
envs/<env>/addons/         stage 2 (state: envs/<env>/addons.tfstate)
scripts/eks-tunnel.ps1     kubectl to a private cluster via the bastion
scripts/ai-node.ps1        turn the AI (Ollama) node on/off
.github/workflows/         terraform pipeline
```

| | dev | qa | prod |
|---|---|---|---|
| VPC CIDR | 10.10.0.0/16 | 10.20.0.0/16 | 10.30.0.0/16 |
| AZs | 2 | 2 | 3 |
| NAT Gateways | 1 | 1 | 1 per AZ |
| EKS API | private | private | private |
| Nodes (POC) | t3.medium Spot, 1-3 | t3.medium Spot, 2-3 | t3.medium Spot, 1-3 |

Real production node and log values for prod are in comments in `envs/prod/platform/main.tf`.

## How access works

- **EKS API is private** in all envs. Nothing outside the VPC can reach it.
- **Pipelines** that need the cluster run on **CodeBuild-hosted GitHub Actions runners** inside each
  VPC (`codebuild-newtechai-<env>-tf-runner` and `-app-runner`). Runners only pick up jobs started
  by allowed GitHub user IDs, so fork PRs on these public repos cannot run code in the VPC.
- **People** use the **SSM bastion** (`t4g.nano`, no public IP, no inbound ports) to port-forward
  to the API. kubectl uses your own IAM identity; the bastion has no Kubernetes rights.
- **IAM**: the infra pipeline role is scoped (no AdministratorAccess). Every role it creates must
  carry the `bootstrap-newtechai-workload-boundary` permission boundary. See `bootstrap/pipeline-policy.tf`.

## First-time setup (in order)

1. **Bootstrap** (locally, once, with the `tf-admin` profile):
   ```powershell
   $env:AWS_PROFILE = "tf-admin"
   cd bootstrap; terraform init; terraform apply
   ```
2. **Approve the GitHub connection**: AWS Console > Developer Tools > Settings > Connections >
   `newtechai-github` > *Update pending connection* > install/authorize the AWS Connector GitHub app
   for both repos. Status must be **Available**.
3. **GitHub settings** (both repos):
   - Settings > Environments: create `dev`, `qa`, `prod`. Add *Required reviewers* to `qa` and `prod`.
   - Settings > Actions > General > Fork PR workflows: *Require approval for all outside collaborators*.
   - App repo only: Settings > Actions > General > *Allow GitHub Actions to create and approve pull requests*.
4. **Create an env**: Actions > `terraform` > Run workflow > `environment=dev`, `action=apply`, `stage=all`.
   Platform runs first (GitHub-hosted), then addons (CodeBuild runner in the VPC).

## Daily use

- **kubectl**: `.\scripts\eks-tunnel.ps1 -Env dev`, then `kubectl --context newtechai-dev-tunnel get nodes`.
  Needs the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html).
- **Argo CD UI**: through the tunnel, `kubectl --context newtechai-dev-tunnel -n argocd port-forward svc/argocd-server 8080:443`,
  user `admin`, password: `kubectl --context newtechai-dev-tunnel -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}"` (base64).
- **Stop paying for an env**: Run workflow > `action=destroy`, `stage=all`, `confirm=<env>`.
  It removes the apps and their ALBs first, then addons, then platform.
  Do not destroy `stage=platform` alone while addons exist (ALBs would block VPC deletion).
- **Bastion off**: set `enable_bastion = false` in `envs/<env>/platform/main.tf` and apply.

## AI chatbot POC (dev only)

App repo: [Ai-app-chatbot-aws-eks-3-env](https://github.com/AI-Chatbot-app-eks-3env-terraform-cicd/Ai-app-chatbot-aws-eks-3-env).

- `ai_node_group` (platform): tainted ARM Spot node group `t4g.medium`, min 0 / desired 0. Enabled in dev only.
- `enable_ai` (addons): `ai-chat` namespace (pod security baseline + ResourceQuota) and the Argo CD
  root app `root-ai-<env>` that syncs `argocd/<env>/` from the chatbot repo. Enabled in dev only.
- `gp3` default StorageClass (for the model volume) and VPC CNI NetworkPolicy enforcement in all envs.
- CI role `newtechai-github-ai-ci` (bootstrap): push/copy `newtechai/*/ai-chat` images only, no cluster access.
- Node on/off: `.\scripts\ai-node.ps1 -Env dev -On` / `-Off`.

## Rough cost (24x7, ap-south-1)

| Item | Each | Notes |
|---|---|---|
| EKS control plane | ~$73/month | per env |
| NAT Gateway | ~$40/month + data | dev 1, qa 1, prod 3 |
| t3.medium Spot node | ~$10-15/month | |
| ALB (shared by both apps) | ~$16-20/month | per env, once apps are deployed |
| Bastion t4g.nano | ~$3/month | can be turned off |
| CodeBuild runner | ~$0.005/min while a job runs | no idle cost |
| AI node t4g.medium Spot | ~1-2 cents/hour, only while on | dev only, off by default |
| Model volume 10 GB gp3 | ~$1/month | dev only |

Create only dev for the POC and destroy it when not in use.
