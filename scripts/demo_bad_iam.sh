#!/usr/bin/env bash
# Demo scenario 1 (design time): commit an over-broad IAM policy so the AI
# code review blocks the pipeline. Push it yourself afterwards, then undo with
#   git revert --no-edit HEAD && git push
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
target="${repo_root}/infra/modules/observability/demo_overbroad.tf"

cat > "${target}" <<'TF'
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
TF

git -C "${repo_root}" add "${target}"
git -C "${repo_root}" commit -m "demo: add helper policy"
echo "Committed $(git -C "${repo_root}" rev-parse --short HEAD). Push to CodeCommit to start the pipeline:"
echo "  git push codecommit main   (or your usual push)"
