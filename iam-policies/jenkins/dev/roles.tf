locals {
  # Trust is pinned to the Roles Anywhere trust anchor and to the certificate
  # issuer and subject. The values are supplied through variables so that this
  # file carries no environment-specific identifiers.
  jenkins_ecr_push_trust_policy = {
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "rolesanywhere.amazonaws.com"
        }
        Action = [
          "sts:AssumeRole",
          "sts:TagSession",
          "sts:SetSourceIdentity"
        ]
        Condition = {
          StringEquals = {
            "aws:SourceAccount"               = "691778449106"
            "aws:PrincipalTag/x509Issuer/CN"  = var.rolesanywhere_issuer_cn
            "aws:PrincipalTag/x509Subject/CN" = var.rolesanywhere_subject_cn
          }
          ArnEquals = {
            "aws:SourceArn" = var.rolesanywhere_trust_anchor_arn
          }
        }
      }
    ]
  }
}

resource "aws_iam_role" "jenkins_ecr_push" {
  name                 = "JenkinsECRPushDevRole"
  path                 = "/"
  description          = ""
  max_session_duration = 3600

  assume_role_policy = jsonencode(local.jenkins_ecr_push_trust_policy)
}
