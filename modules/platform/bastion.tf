# SSM-only bastion for human kubectl access to the private EKS API.
# - No public IP, no inbound rules, no SSH key. Access is via AWS Systems Manager.
# - The instance role has NO Kubernetes rights. You port-forward through it and kubectl
#   authenticates with YOUR own IAM identity, so actions are audited per user.
# - Turn it off when not needed: enable_bastion = false.

data "aws_ssm_parameter" "al2023_arm64" {
  count = var.enable_bastion ? 1 : 0
  name  = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

resource "aws_security_group" "bastion" {
  count       = var.enable_bastion ? 1 : 0
  name        = "${local.cluster_name}-bastion"
  description = "SSM bastion (no inbound)"
  vpc_id      = module.vpc.vpc_id

  egress {
    description = "HTTPS to SSM endpoints and EKS API"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.cluster_name}-bastion" }
}

data "aws_iam_policy_document" "bastion_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "bastion" {
  count                = var.enable_bastion ? 1 : 0
  name                 = "${local.cluster_name}-bastion"
  assume_role_policy   = data.aws_iam_policy_document.bastion_trust.json
  permissions_boundary = var.iam_permissions_boundary_arn
}

resource "aws_iam_role_policy_attachment" "bastion_ssm" {
  count      = var.enable_bastion ? 1 : 0
  role       = aws_iam_role.bastion[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "bastion" {
  count = var.enable_bastion ? 1 : 0
  name  = "${local.cluster_name}-bastion"
  role  = aws_iam_role.bastion[0].name
}

resource "aws_instance" "bastion" {
  count                  = var.enable_bastion ? 1 : 0
  ami                    = data.aws_ssm_parameter.al2023_arm64[0].value
  instance_type          = var.bastion_instance_type
  subnet_id              = module.vpc.private_subnets[0]
  vpc_security_group_ids = [aws_security_group.bastion[0].id]
  iam_instance_profile   = aws_iam_instance_profile.bastion[0].name

  associate_public_ip_address = false

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_size = 8
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = "${local.cluster_name}-bastion" }

  # A new AMI should not silently replace the instance on every apply.
  lifecycle { ignore_changes = [ami] }
}
