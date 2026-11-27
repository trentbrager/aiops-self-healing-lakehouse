output "repository_clone_url_http" {
  description = "HTTPS clone URL for the CodeCommit repository."
  value       = aws_codecommit_repository.this.clone_url_http
}

output "repository_grc_url" {
  description = "git-remote-codecommit URL (codecommit::<region>://<repo>)."
  value       = "codecommit::${local.region}://${aws_codecommit_repository.this.repository_name}"
}

output "pipeline_name" {
  description = "CodePipeline name."
  value       = aws_codepipeline.this.name
}

output "artifact_prefix" {
  description = "S3 prefix CodePipeline uses for artifacts in the artifacts bucket."
  value       = local.artifact_prefix
}

output "repository_name" {
  description = "CodeCommit repository name."
  value       = aws_codecommit_repository.this.repository_name
}

output "repository_arn" {
  description = "CodeCommit repository ARN."
  value       = aws_codecommit_repository.this.arn
}

output "branch" {
  description = "Branch that triggers the delivery pipeline."
  value       = var.branch
}
