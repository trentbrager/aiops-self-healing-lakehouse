output "ingest_function_arn" {
  description = "Ingest Lambda ARN."
  value       = aws_lambda_function.ingest.arn
}

output "ingest_function_name" {
  description = "Ingest Lambda name."
  value       = aws_lambda_function.ingest.function_name
}

output "stage_loader_function_arn" {
  description = "Stage loader Lambda ARN."
  value       = aws_lambda_function.stage_loader.arn
}

output "stage_loader_function_name" {
  description = "Stage loader Lambda name."
  value       = aws_lambda_function.stage_loader.function_name
}

output "fault_parameter_name" {
  description = "SSM parameter that controls fault injection."
  value       = aws_ssm_parameter.fault_injection.name
}
