variable "aws_region" {
  description = "AWS region for Jenkins IAM management."
  type        = string
  default     = "us-east-1"
}

variable "aws_profile" {
  description = "AWS CLI profile used by the IAM administrator."
  type        = string
  default     = "charltonecs"
}

variable "app_name" {
  description = "Application name used in AWS resource naming."
  type        = string
  default     = "eruditiontx-app"
}

variable "environment" {
  description = "Target deployment environment."
  type        = string
  default     = "ecs-dev"
}

variable "aws_account_id" {
  description = "AWS account allowed for Jenkins IAM management."
  type        = string
  default     = "691778449106"
}

variable "jenkins_role_name" {
  description = "Existing Jenkins Terraform IAM role."
  type        = string
  default     = "JenkinsTerraformDevRole"
}

variable "rolesanywhere_trust_anchor_arn" {
  description = "ARN of the IAM Roles Anywhere trust anchor allowed to assume the Jenkins ECR push role."
  type        = string

  validation {
    condition     = can(regex("^arn:aws:rolesanywhere:[a-z0-9-]+:[0-9]{12}:trust-anchor/[0-9a-f-]{36}$", var.rolesanywhere_trust_anchor_arn))
    error_message = "rolesanywhere_trust_anchor_arn must be a Roles Anywhere trust anchor ARN."
  }
}

variable "rolesanywhere_issuer_cn" {
  description = "Common name of the certificate issuer (CA) that the trust policy requires."
  type        = string

  validation {
    condition     = length(trimspace(var.rolesanywhere_issuer_cn)) > 0
    error_message = "rolesanywhere_issuer_cn must not be empty."
  }
}

variable "rolesanywhere_subject_cn" {
  description = "Common name of the Jenkins ECR push certificate subject that the trust policy requires."
  type        = string

  validation {
    condition     = length(trimspace(var.rolesanywhere_subject_cn)) > 0
    error_message = "rolesanywhere_subject_cn must not be empty."
  }
}
