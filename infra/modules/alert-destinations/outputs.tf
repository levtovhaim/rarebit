output "parameter_arns" {
  description = "Each parameter's ARN, by key: what prod's External Secrets role may read (infra/live/prod/eks builds the same ARNs from shared.hcl)."
  value = {
    slack_webhook_url = aws_ssm_parameter.slack_webhook_url.arn
    heartbeat_url     = aws_ssm_parameter.heartbeat_url.arn
  }
}

output "versions" {
  description = "The version of each value last written (value_wo_version). The values themselves are never in state."
  value = {
    slack_webhook_url = aws_ssm_parameter.slack_webhook_url.value_wo_version
    heartbeat_url     = aws_ssm_parameter.heartbeat_url.value_wo_version
  }
}
