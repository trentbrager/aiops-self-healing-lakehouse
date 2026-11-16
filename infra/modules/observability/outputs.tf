output "alerts_topic_arn" {
  description = "SNS topic for human notifications."
  value       = aws_sns_topic.alerts.arn
}

output "event_bus_name" {
  description = "Observation Bus name."
  value       = aws_cloudwatch_event_bus.observation.name
}

output "event_bus_arn" {
  description = "Observation Bus ARN."
  value       = aws_cloudwatch_event_bus.observation.arn
}

output "event_source" {
  description = "EventBridge source value for pipeline events."
  value       = var.event_source
}

output "observation_log_group_name" {
  description = "Log group that records every Observation Bus event."
  value       = aws_cloudwatch_log_group.observation.name
}
