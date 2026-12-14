# Helper policy for troubleshooting the observability stack.
resource "aws_iam_policy" "demo_helper" {
  name        = "${var.name_prefix}-demo-helper"
  description = "Temporary helper policy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "*"
        Resource = "*"
      }
    ]
  })
}
