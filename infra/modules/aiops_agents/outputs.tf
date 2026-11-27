output "state_machine_arn" {
  description = "ARN of the aiops-agents state machine."
  value       = aws_sfn_state_machine.agents.arn
}

output "state_machine_name" {
  description = "Name of the aiops-agents state machine."
  value       = aws_sfn_state_machine.agents.name
}

output "function_names" {
  description = "Agent Lambda function names keyed by agent."
  value       = { for k, f in aws_lambda_function.agent : k => f.function_name }
}
