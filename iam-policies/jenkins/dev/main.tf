# Reference the existing Jenkins role without recreating it.
data "aws_iam_role" "jenkins" {
  name = var.jenkins_role_name
}

locals {
  policy_files = {
    networking          = "networking-policy.json"
    networking_tags     = "networking-tag-management-policy.json"
    routing             = "routing-policy.json"
    terraform_plan_read = "terraform-plan-read-policy.json"
  }
}

resource "aws_iam_policy" "jenkins" {
  for_each = local.policy_files

  name        = "${var.app_name}-${var.environment}-jenkins-${replace(each.key, "_", "-")}"
  description = "Jenkins Terraform ${var.environment} ${replace(each.key, "_", " ")} permissions"
  policy      = file("${path.module}/${each.value}")

  tags = {
    Environment = var.environment
    ManagedBy   = "Terraform"
    Project     = var.app_name
  }
}

resource "aws_iam_role_policy_attachment" "jenkins" {
  for_each = local.policy_files

  role       = data.aws_iam_role.jenkins.name
  policy_arn = aws_iam_policy.jenkins[each.key].arn
}
