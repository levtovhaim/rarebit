# `terraform test` in the module directory (make infra). The AWS provider is mocked: nothing reaches
# AWS and no credentials are needed. The URLs are made up: close to what each service gives, but not the
# shape of a real one, which deploy/test/alerts.sh refuses in any tracked file.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_ssm_parameter" {
    defaults = {
      arn = "arn:aws:ssm:eu-central-1:000000000000:parameter/rarebit/global/alerting/test"
    }
  }
}

variables {
  parameter_names = {
    slack_webhook_url = "/rarebit/global/alerting/slack-webhook-url"
    heartbeat_url     = "/rarebit/global/alerting/heartbeat-url"
  }
  slack_webhook_url = "https://hooks.slack.com/services/TEXAMPLE/BEXAMPLE/example"
  heartbeat_url     = "https://hc-ping.com/example-check"
}

run "plans_two_write_only_secure_strings" {
  command = plan

  assert {
    condition     = aws_ssm_parameter.slack_webhook_url.name == "/rarebit/global/alerting/slack-webhook-url" && aws_ssm_parameter.heartbeat_url.name == "/rarebit/global/alerting/heartbeat-url"
    error_message = "Each parameter has the name External Secrets reads it by."
  }

  assert {
    condition     = aws_ssm_parameter.slack_webhook_url.type == "SecureString" && aws_ssm_parameter.heartbeat_url.type == "SecureString"
    error_message = "Both are SecureStrings: each URL is a credential."
  }

  assert {
    condition     = aws_ssm_parameter.slack_webhook_url.tier == "Standard" && aws_ssm_parameter.heartbeat_url.tier == "Standard"
    error_message = "Both are in the standard tier, which is free (an advanced parameter bills monthly)."
  }

  # (insecure_value and key_id are computed, so the mock fills them in: the provider itself refuses
  # insecure_value on a SecureString.)
  assert {
    condition     = aws_ssm_parameter.slack_webhook_url.value_wo_version == 1 && aws_ssm_parameter.heartbeat_url.value_wo_version == 1
    error_message = "Each value is written once, at version 1, until its version is raised."
  }
}

run "a_raised_version_writes_again" {
  command = plan

  variables {
    slack_webhook_url_version = 2
  }

  assert {
    condition     = aws_ssm_parameter.slack_webhook_url.value_wo_version == 2 && aws_ssm_parameter.heartbeat_url.value_wo_version == 1
    error_message = "Each version moves on its own."
  }
}

run "refuses_a_slack_url_that_is_not_an_incoming_webhook" {
  command = plan

  variables {
    slack_webhook_url = "https://example.com/services/TEXAMPLE/BEXAMPLE/example"
  }

  expect_failures = [var.slack_webhook_url]
}

run "refuses_a_slack_url_with_a_trailing_newline" {
  command = plan

  variables {
    slack_webhook_url = "https://hooks.slack.com/services/TEXAMPLE/BEXAMPLE/example\n"
  }

  expect_failures = [var.slack_webhook_url]
}

run "refuses_a_plain_http_heartbeat" {
  command = plan

  variables {
    heartbeat_url = "http://hc-ping.com/example-check"
  }

  expect_failures = [var.heartbeat_url]
}

run "refuses_a_heartbeat_with_a_query" {
  command = plan

  variables {
    heartbeat_url = "https://hc-ping.com/example-check?rid=1"
  }

  expect_failures = [var.heartbeat_url]
}

run "refuses_a_heartbeat_with_a_trailing_slash" {
  command = plan

  variables {
    heartbeat_url = "https://hc-ping.com/example-check/"
  }

  expect_failures = [var.heartbeat_url]
}

run "refuses_a_name_without_a_leading_slash" {
  command = plan

  variables {
    parameter_names = {
      slack_webhook_url = "rarebit/global/alerting/slack-webhook-url"
      heartbeat_url     = "/rarebit/global/alerting/heartbeat-url"
    }
  }

  expect_failures = [var.parameter_names]
}

run "refuses_the_same_name_twice" {
  command = plan

  variables {
    parameter_names = {
      slack_webhook_url = "/rarebit/global/alerting/url"
      heartbeat_url     = "/rarebit/global/alerting/url"
    }
  }

  expect_failures = [var.parameter_names]
}

run "refuses_a_version_of_zero" {
  command = plan

  variables {
    heartbeat_url_version = 0
  }

  expect_failures = [var.heartbeat_url_version]
}
