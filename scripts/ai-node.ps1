<#
.SYNOPSIS
  Turn the AI (Ollama) node on or off to control cost.

.DESCRIPTION
  Sets the desired size of the "ai" managed node group. Terraform creates it with
  min=0/desired=0 and does not reset the desired size afterwards, so this is safe.
  With 0 nodes, Ollama's pod stays Pending and the chatbot shows "model offline".

.EXAMPLE
  .\scripts\ai-node.ps1 -Env dev -On
  .\scripts\ai-node.ps1 -Env dev -Off
#>
param(
  [Parameter(Mandatory)][ValidateSet("dev", "qa", "prod")][string]$Env,
  [switch]$On,
  [switch]$Off,
  [string]$AwsProfile = "tf-admin",
  [string]$Region = "ap-south-1"
)
$ErrorActionPreference = "Stop"
if ($On -eq $Off) { throw "Use exactly one of -On or -Off." }

$cluster = "newtechai-$Env"
$ng = aws eks list-nodegroups --cluster-name $cluster --region $Region --profile $AwsProfile `
  --query "nodegroups[?starts_with(@, 'ai-')] | [0]" --output text
if (-not $ng -or $ng -eq "None") { throw "No 'ai' node group in $cluster (is ai_node_group.enabled = true?)." }

$desired = if ($On) { 1 } else { 0 }
aws eks update-nodegroup-config --cluster-name $cluster --nodegroup-name $ng --region $Region --profile $AwsProfile `
  --scaling-config "minSize=0,maxSize=1,desiredSize=$desired" --query "update.status" --output text

if ($On) {
  Write-Host "AI node starting (2-3 min). First start also downloads the model (~1 GB)."
} else {
  Write-Host "AI node stopping. The model stays on its EBS volume; only the volume (~1 USD/month) is billed."
}
