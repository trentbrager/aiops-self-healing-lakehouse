output "state_bucket_name" {
  description = "Name of the S3 bucket that holds remote Terraform state. Use it in infra/environments/demo/backend.hcl."
  value       = aws_s3_bucket.state.bucket
}

output "backend_hcl" {
  description = "Ready-to-paste contents for infra/environments/demo/backend.hcl."

  value = <<-EOT
    bucket       = "${aws_s3_bucket.state.bucket}"
    key          = "${var.name_prefix}/demo/terraform.tfstate"
    region       = "${var.aws_region}"
    encrypt      = true
    use_lockfile = true
  EOT
}
