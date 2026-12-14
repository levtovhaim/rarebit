# tflint for every Terraform directory under infra/ (the tflint hook in make check).

config {
  call_module_type = "local"
}

# Terraform language rules, all of them: typed and documented variables and outputs, pinned
# providers and versions, the standard module layout, naming.
plugin "terraform" {
  enabled = true
  preset  = "all"
}

# AWS rules: invalid instance types, regions, names and other values the provider only rejects at apply.
# The ruleset is a mise tool, its version in .mise.toml and its checksum in mise.lock (ADR 0180): no source
# here, so `tflint --init` downloads nothing, and the tflint hook points TFLINT_PLUGIN_DIR at mise's install.
plugin "aws" {
  enabled = true
}
