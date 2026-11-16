output "state_machine_arn" {
  description = "Pipeline state machine ARN."
  value       = aws_sfn_state_machine.pipeline.arn
}

output "state_machine_name" {
  description = "Pipeline state machine name."
  value       = aws_sfn_state_machine.pipeline.name
}

output "publish_results_function_name" {
  description = "Publish-results Lambda name."
  value       = aws_lambda_function.publish_results.function_name
}

output "schedule_name" {
  description = "EventBridge Scheduler schedule name."
  value       = aws_scheduler_schedule.daily.name
}
