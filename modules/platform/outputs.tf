output "cluster_name" { value = module.eks.cluster_name }
output "cluster_endpoint" { value = module.eks.cluster_endpoint }
output "oidc_provider_arn" { value = module.eks.oidc_provider_arn }
output "vpc_id" { value = module.vpc.vpc_id }
output "private_subnets" { value = module.vpc.private_subnets }
output "public_subnets" { value = module.vpc.public_subnets }
output "ecr_repository_urls" { value = { for k, v in aws_ecr_repository.app : k => v.repository_url } }
output "cluster_certificate_authority_data" { value = module.eks.cluster_certificate_authority_data }
output "runner_project_names" { value = { for k, v in aws_codebuild_project.runner : k => v.name } }
output "bastion_instance_id" { value = try(aws_instance.bastion[0].id, null) }
