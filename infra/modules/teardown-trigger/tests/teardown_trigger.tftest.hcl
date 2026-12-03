# `terraform test` in the module directory (make infra). The AWS provider is mocked: nothing reaches
# AWS and no credentials are needed. The key is made up: the shape of a PEM file, with a body that decodes to
# nothing. format() writes its header, so no secret scanner reads this file as holding a key.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_ssm_parameter" {
    defaults = {
      arn = "arn:aws:ssm:eu-central-1:000000000000:parameter/rarebit/global/teardown-trigger/test"
    }
  }
}

variables {
  parameter_names = {
    app_id      = "/rarebit/global/teardown-trigger/app-id"
    private_key = "/rarebit/global/teardown-trigger/private-key"
  }
  app_id      = "1234567"
  private_key = format("-----BEGIN EXAMPLE %s-----\nTUlJ\nbm90\n-----END EXAMPLE %s-----\n", "PRIVATE KEY", "PRIVATE KEY")
}

run "plans_two_write_only_secure_strings" {
  command = plan

  assert {
    condition     = aws_ssm_parameter.app_id.name == "/rarebit/global/teardown-trigger/app-id" && aws_ssm_parameter.private_key.name == "/rarebit/global/teardown-trigger/private-key"
    error_message = "Each parameter has the name External Secrets reads it by."
  }

  assert {
    condition     = aws_ssm_parameter.app_id.type == "SecureString" && aws_ssm_parameter.private_key.type == "SecureString"
    error_message = "Both are SecureStrings."
  }

  assert {
    condition     = aws_ssm_parameter.app_id.tier == "Standard" && aws_ssm_parameter.private_key.tier == "Standard"
    error_message = "Both are in the standard tier, which is free (an advanced parameter bills monthly)."
  }

  assert {
    condition     = aws_ssm_parameter.app_id.value_wo_version == 1 && aws_ssm_parameter.private_key.value_wo_version == 1
    error_message = "Each value is written once, at version 1, until its version is raised."
  }
}

run "a_raised_version_writes_again" {
  command = plan

  variables {
    private_key_version = 2
  }

  assert {
    condition     = aws_ssm_parameter.private_key.value_wo_version == 2 && aws_ssm_parameter.app_id.value_wo_version == 1
    error_message = "Each version moves on its own."
  }
}

run "accepts_a_key_without_a_final_newline" {
  command = plan

  variables {
    private_key = format("-----BEGIN EXAMPLE %s-----\nTUlJ\n-----END EXAMPLE %s-----", "PRIVATE KEY", "PRIVATE KEY")
  }
}

run "refuses_a_client_id_as_the_app_id" {
  command = plan

  variables {
    app_id = "Iv23liExample"
  }

  expect_failures = [var.app_id]
}

run "refuses_an_app_id_with_a_newline" {
  command = plan

  variables {
    app_id = "1234567\n"
  }

  expect_failures = [var.app_id]
}

run "refuses_a_key_with_windows_line_endings" {
  command = plan

  variables {
    private_key = format("-----BEGIN EXAMPLE %s-----\r\nTUlJ\r\n-----END EXAMPLE %s-----\r\n", "PRIVATE KEY", "PRIVATE KEY")
  }

  expect_failures = [var.private_key]
}

run "refuses_something_that_is_not_a_pem_file" {
  command = plan

  variables {
    private_key = "not a pem file"
  }

  expect_failures = [var.private_key]
}

run "refuses_two_keys_in_one_value" {
  command = plan

  variables {
    private_key = format("-----BEGIN EXAMPLE %s-----\nTUlJ\n-----END EXAMPLE %s-----\n-----BEGIN EXAMPLE %s-----\nTUlJ\n-----END EXAMPLE %s-----\n", "PRIVATE KEY", "PRIVATE KEY", "PRIVATE KEY", "PRIVATE KEY")
  }

  expect_failures = [var.private_key]
}

run "refuses_the_same_name_twice" {
  command = plan

  variables {
    parameter_names = {
      app_id      = "/rarebit/global/teardown-trigger/x"
      private_key = "/rarebit/global/teardown-trigger/x"
    }
  }

  expect_failures = [var.parameter_names]
}

run "refuses_a_version_of_zero" {
  command = plan

  variables {
    app_id_version = 0
  }

  expect_failures = [var.app_id_version]
}
