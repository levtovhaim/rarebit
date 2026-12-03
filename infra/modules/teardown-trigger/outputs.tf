output "parameter_arns" {
  description = "Each parameter's ARN, by key: what prod's External Secrets role may read (infra/live/prod/eks builds the same ARNs from shared.hcl)."
  value = {
    app_id      = aws_ssm_parameter.app_id.arn
    private_key = aws_ssm_parameter.private_key.arn
  }
}

output "versions" {
  description = "The version of each value last written (value_wo_version). The values themselves are never in state."
  value = {
    app_id      = aws_ssm_parameter.app_id.value_wo_version
    private_key = aws_ssm_parameter.private_key.value_wo_version
  }
}
