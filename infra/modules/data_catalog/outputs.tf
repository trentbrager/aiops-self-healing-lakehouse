output "database_names" {
  description = "Glue database names keyed by layer."
  value       = { for k, db in aws_glue_catalog_database.this : k => db.name }
}

output "database_arns" {
  description = "Glue database ARNs keyed by layer."
  value       = { for k, db in aws_glue_catalog_database.this : k => db.arn }
}

output "workgroup_name" {
  description = "Athena workgroup name."
  value       = aws_athena_workgroup.this.name
}

output "workgroup_arn" {
  description = "Athena workgroup ARN."
  value       = aws_athena_workgroup.this.arn
}
