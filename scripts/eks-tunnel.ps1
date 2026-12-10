<#
.SYNOPSIS
  kubectl access to a PRIVATE EKS cluster through the SSM bastion (no SSH, no public IP).

.DESCRIPTION
  Opens an SSM port-forward (localhost:<LocalPort> -> EKS API:443) in a new window and
  points a kubeconfig context at it. kubectl authenticates with YOUR AWS identity
  (the bastion itself has no Kubernetes rights).

  Needs: AWS CLI v2, the Session Manager plugin, kubectl.
  Session Manager plugin: https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html

.EXAMPLE
  .\scripts\eks-tunnel.ps1 -Env dev
  kubectl --context newtechai-dev-tunnel get nodes
#>
param(
  [Parameter(Mandatory)][ValidateSet("dev", "qa", "prod")][string]$Env,
  [string]$AwsProfile = "tf-admin",
  [string]$Region = "ap-south-1",
  [int]$LocalPort = 0
)
$ErrorActionPreference = "Stop"
if ($LocalPort -eq 0) { $LocalPort = @{ dev = 8443; qa = 8444; prod = 8445 }[$Env] }

$cluster = "newtechai-$Env"
$context = "$cluster-tunnel"

$endpoint = aws eks describe-cluster --name $cluster --region $Region --profile $AwsProfile --query "cluster.endpoint" --output text
if (-not $endpoint -or $endpoint -eq "None") { throw "Cluster $cluster not found." }
$apiHost = ([Uri]$endpoint).Host

$bastion = aws ec2 describe-instances --region $Region --profile $AwsProfile `
  --filters "Name=tag:Name,Values=$cluster-bastion" "Name=instance-state-name,Values=running" `
  --query "Reservations[0].Instances[0].InstanceId" --output text
if (-not $bastion -or $bastion -eq "None") { throw "No running bastion for $cluster (is enable_bastion = true?)." }

Write-Host "Starting SSM port-forward localhost:$LocalPort -> ${apiHost}:443 via $bastion (new window; close it to stop)"
$params = "host=$apiHost,portNumber=443,localPortNumber=$LocalPort"
Start-Process -FilePath "aws" -ArgumentList @(
  "ssm", "start-session", "--target", $bastion, "--region", $Region, "--profile", $AwsProfile,
  "--document-name", "AWS-StartPortForwardingSessionToRemoteHost", "--parameters", $params
)

# kubeconfig context that talks to localhost but validates the real API certificate name.
aws eks update-kubeconfig --name $cluster --region $Region --profile $AwsProfile --alias $context | Out-Null
$clusterArn = aws eks describe-cluster --name $cluster --region $Region --profile $AwsProfile --query "cluster.arn" --output text
kubectl config set-cluster $clusterArn --server "https://127.0.0.1:$LocalPort" --tls-server-name $apiHost | Out-Null

Write-Host ""
Write-Host "Ready. Example:  kubectl --context $context get nodes"
Write-Host "Argo CD UI:      kubectl --context $context -n argocd port-forward svc/argocd-server 8080:443"
