# Existing Jenkins ECR push policy
resource "aws_iam_policy" "jenkins_ecr_push" {
  name   = "JenkinsECRPushDevPolicy"
  path   = "/"
  policy = file("${path.module}/ecr-push-policy-updated.json")
}

# Attach ECR push permissions to the existing Jenkins role
resource "aws_iam_role_policy_attachment" "jenkins_ecr_push" {
  role       = aws_iam_role.jenkins_ecr_push.name
  policy_arn = aws_iam_policy.jenkins_ecr_push.arn
}

# Allow Jenkins to verify ECR image vulnerability scan results.
resource "aws_iam_role_policy" "jenkins_ecr_scan_read" {
  name = "JenkinsECRScanReadDevPolicy"
  role = aws_iam_role.jenkins_ecr_push.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadDevImageScanFindings"
        Effect   = "Allow"
        Action   = "ecr:DescribeImageScanFindings"
        Resource = "arn:aws:ecr:us-east-1:691778449106:repository/eruditiontx-app-ecs-dev-app"
      }
    ]
  })
}
