# Observation Bus (AutonomETL Section III): every pipeline run publishes typed
# events to a dedicated EventBridge bus. Phase 1 routes them to CloudWatch
# Logs (audit trail), an archive (replay for agent testing), and SNS (humans).
# Phase 2 adds a rule that targets the Detection Agent.

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------
# SNS topic for human notifications (anomalies, approvals, budget)
# ---------------------------------------------------------------------------
resource "aws_sns_topic" "alerts" {
  name = "${var.name_prefix}-alerts"
}

data "aws_iam_policy_document" "alerts_topic" {
  statement {
    sid       = "AllowAccountOwner"
    actions   = ["SNS:Publish", "SNS:Subscribe", "SNS:GetTopicAttributes", "SNS:SetTopicAttributes"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "AllowServicePublish"
    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type = "Service"
      identifiers = [
        "events.amazonaws.com",
        "budgets.amazonaws.com",
        "codestar-notifications.amazonaws.com",
      ]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}

resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# ---------------------------------------------------------------------------
# Observation Bus
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_event_bus" "observation" {
  name = "${var.name_prefix}-observation-bus"
}

resource "aws_cloudwatch_event_archive" "observation" {
  name             = "${var.name_prefix}-observation-archive"
  event_source_arn = aws_cloudwatch_event_bus.observation.arn
  retention_days   = var.event_archive_retention_days
  description      = "Replayable history of pipeline events for testing the AIOps agents"
}

resource "aws_cloudwatch_log_group" "observation" {
  name              = "/aws/events/${var.name_prefix}-observation-bus"
  retention_in_days = var.log_retention_days
}

data "aws_iam_policy_document" "observation_logs" {
  statement {
    sid       = "EventBridgeToCloudWatchLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.observation.arn}:*"]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "delivery.logs.amazonaws.com"]
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "observation" {
  policy_name     = "${var.name_prefix}-observation-bus-to-logs"
  policy_document = data.aws_iam_policy_document.observation_logs.json
}

resource "aws_cloudwatch_event_rule" "all_pipeline_events" {
  name           = "${var.name_prefix}-all-pipeline-events"
  description    = "Capture every pipeline event in CloudWatch Logs"
  event_bus_name = aws_cloudwatch_event_bus.observation.name

  event_pattern = jsonencode({
    source = [var.event_source]
  })
}

resource "aws_cloudwatch_event_target" "all_pipeline_events_to_logs" {
  rule           = aws_cloudwatch_event_rule.all_pipeline_events.name
  event_bus_name = aws_cloudwatch_event_bus.observation.name
  target_id      = "cloudwatch-logs"
  arn            = aws_cloudwatch_log_group.observation.arn

  depends_on = [aws_cloudwatch_log_resource_policy.observation]
}

resource "aws_cloudwatch_event_rule" "notify_humans" {
  name           = "${var.name_prefix}-notify-anomalies-and-failures"
  description    = "Email a human when an anomaly is detected or a run fails"
  event_bus_name = aws_cloudwatch_event_bus.observation.name

  event_pattern = jsonencode({
    source        = [var.event_source]
    "detail-type" = ["Anomaly Detected", "Pipeline Run Failed"]
  })
}

resource "aws_cloudwatch_event_target" "notify_humans_sns" {
  rule           = aws_cloudwatch_event_rule.notify_humans.name
  event_bus_name = aws_cloudwatch_event_bus.observation.name
  target_id      = "alerts-sns"
  arn            = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      detail_type   = "$.detail-type"
      run_id        = "$.detail.run_id"
      anomaly_class = "$.detail.anomaly_class"
      summary       = "$.detail.summary"
    }
    input_template = "\"[<detail_type>] class=<anomaly_class> run=<run_id> :: <summary>\""
  }
}

# ---------------------------------------------------------------------------
# Cost guardrail
# ---------------------------------------------------------------------------
resource "aws_budgets_budget" "monthly" {
  name         = "${var.name_prefix}-monthly-cost"
  budget_type  = "COST"
  limit_amount = format("%.2f", var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 80
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "FORECASTED"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  depends_on = [aws_sns_topic_policy.alerts]
}
