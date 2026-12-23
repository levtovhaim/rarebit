# `terraform test` in the module directory (make infra). The AWS provider is mocked: nothing reaches
# AWS and no credentials are needed.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_route53_zone" {
    defaults = {
      zone_id      = "Z0000000000000000TEST"
      name_servers = ["ns-1.awsdns-01.org", "ns-2.awsdns-02.co.uk", "ns-3.awsdns-03.com", "ns-4.awsdns-04.net"]
    }
  }

  # What ACM asks for a domain and its wildcard: one CNAME, the same for both
  mock_resource "aws_acm_certificate" {
    defaults = {
      arn = "arn:aws:acm:eu-central-1:000000000000:certificate/00000000-0000-0000-0000-000000000000"
      domain_validation_options = [
        {
          domain_name           = "example.com"
          resource_record_name  = "_0000.example.com."
          resource_record_type  = "CNAME"
          resource_record_value = "_1111.acm-validations.aws."
        },
        {
          domain_name           = "*.example.com"
          resource_record_name  = "_0000.example.com."
          resource_record_type  = "CNAME"
          resource_record_value = "_1111.acm-validations.aws."
        },
      ]
    }
  }
}

# The same provider as a real plan sees it: what AWS computes (the zone's ID, ACM's validation records) stays
# unknown until apply. The mock above fills those in during plan too, which hid an invalid for_each from the
# runs that use it; the first real apply caught it.
mock_provider "aws" {
  alias = "unknown_until_apply"
}

run "plans_while_acm_has_not_answered_yet" {
  command = plan

  providers = {
    aws = aws.unknown_until_apply
  }

  variables {
    domain = "example.com"
  }

  assert {
    condition     = toset(keys(aws_route53_record.validation)) == toset(["example.com", "*.example.com"])
    error_message = "The validation records' keys are the certificate's names, known before ACM answers."
  }
}

run "makes_nothing_without_a_domain" {
  command = plan

  variables {
    domain    = ""
    server_ip = "9.9.9.9"
  }

  assert {
    condition     = length(aws_route53_zone.this) == 0 && length(aws_acm_certificate.this) == 0
    error_message = "No domain: no zone and no certificate (HTTPS stays off)."
  }

  assert {
    condition     = length(aws_route53_record.caa) == 0 && length(aws_route53_record.validation) == 0 && length(aws_route53_record.server) == 0
    error_message = "No domain: no records."
  }

  assert {
    condition     = output.name_servers == [] && output.zone_id == null && output.certificate_arn == null
    error_message = "No domain: empty outputs."
  }
}

run "makes_the_zone_and_a_certificate_for_the_domain" {
  command = plan

  variables {
    domain = "example.com"
  }

  assert {
    condition     = aws_route53_zone.this[0].name == "example.com"
    error_message = "The zone is the domain's."
  }

  assert {
    condition = (
      aws_acm_certificate.this[0].domain_name == "example.com" &&
      toset(aws_acm_certificate.this[0].subject_alternative_names) == toset(["*.example.com"]) &&
      aws_acm_certificate.this[0].validation_method == "DNS"
    )
    error_message = "The certificate covers the domain and its subdomains, validated through DNS."
  }

  assert {
    condition     = aws_route53_record.caa[0].type == "CAA" && toset(aws_route53_record.caa[0].records) == toset(["0 issue \"amazon.com\"", "0 issue \"letsencrypt.org\""])
    error_message = "Only ACM and Let's Encrypt may issue for the domain (CAA)."
  }

  assert {
    condition     = length(aws_route53_record.server) == 0
    error_message = "No server address: no A record, which the load balancer's and the standby page's leave no room for."
  }

  assert {
    condition     = toset(keys(aws_route53_record.validation)) == toset(["example.com", "*.example.com"])
    error_message = "One validation record per name on the certificate."
  }

  assert {
    condition = alltrue([
      for r in aws_route53_record.validation :
      r.zone_id == "Z0000000000000000TEST" && r.type == "CNAME" && r.allow_overwrite
    ])
    error_message = "The validation records are CNAMEs in the domain's own zone, and the shared one may be written twice."
  }

  assert {
    condition     = length(output.name_servers) == 4
    error_message = "The name servers the registrar needs are an output."
  }
}

run "points_the_domain_at_a_server_outside_aws" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "9.9.9.9"
  }

  assert {
    condition = (
      length(aws_route53_record.server) == 1 &&
      aws_route53_record.server[0].zone_id == "Z0000000000000000TEST" &&
      aws_route53_record.server[0].name == "example.com" &&
      aws_route53_record.server[0].type == "A" &&
      aws_route53_record.server[0].ttl == 60 &&
      nonsensitive(aws_route53_record.server[0].records) == toset(["9.9.9.9"])
    )
    error_message = "The domain's A record is the server's address, for a minute at a time."
  }

  assert {
    condition = (
      aws_route53_record.server[0].set_identifier == null &&
      length(aws_route53_record.server[0].failover_routing_policy) == 0 &&
      aws_route53_record.server[0].health_check_id == null
    )
    error_message = "A simple record: a PRIMARY to a plain address needs a health check, which bills."
  }

  assert {
    condition     = issensitive(var.server_ip) && issensitive(aws_route53_record.server[0].records)
    error_message = "The address is sensitive: no plan shows it."
  }
}

run "takes_the_edges_of_the_public_ranges" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "223.255.255.254"
  }

  assert {
    condition     = length(aws_route53_record.server) == 1
    error_message = "The last public address before multicast is one."
  }
}

run "refuses_a_private_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "10.0.0.5"
  }

  expect_failures = [var.server_ip]
}

run "refuses_another_private_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "172.31.0.5"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_home_networks_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "192.168.1.5"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_carrier_nat_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "100.64.0.5"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_loopback_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "127.0.0.1"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_documentation_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "203.0.113.5"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_multicast_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "224.0.0.1"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_server_address_with_a_number_over_255" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "9.9.9.256"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_server_address_with_a_leading_zero" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "9.9.9.09"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_server_address_with_three_numbers" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "9.9.9"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_server_address_with_a_trailing_dot" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "9.9.9.9."
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_server_address_with_a_newline" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "9.9.9.9\n"
  }

  expect_failures = [var.server_ip]
}

run "refuses_an_ipv6_server_address" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "2620:fe::fe"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_server_name" {
  command = plan

  variables {
    domain    = "example.com"
    server_ip = "server.example.com"
  }

  expect_failures = [var.server_ip]
}

run "refuses_a_url" {
  command = plan

  variables {
    domain = "https://example.com"
  }

  expect_failures = [var.domain]
}

run "refuses_a_trailing_dot" {
  command = plan

  variables {
    domain = "example.com."
  }

  expect_failures = [var.domain]
}

run "refuses_a_wildcard" {
  command = plan

  variables {
    domain = "*.example.com"
  }

  expect_failures = [var.domain]
}

run "refuses_capitals" {
  command = plan

  variables {
    domain = "Example.com"
  }

  expect_failures = [var.domain]
}

run "refuses_a_bare_name" {
  command = plan

  variables {
    domain = "localhost"
  }

  expect_failures = [var.domain]
}
