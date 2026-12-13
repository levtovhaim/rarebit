#!/usr/bin/env bash
# PreToolUse hook (registered in .claude/settings.json) for Bash and PowerShell calls
# that mention `aws` or `gh`:
#   - one plain, read-only `aws` or `gh api` call       -> allow (no prompt)
#   - any other command that runs `aws` or `gh api`      -> ask
#   - commands that don't mention them                   -> no decision (normal rules)
#
# It is an allowlist, so it fails closed: whatever it can't parse asks. A plain call may
# pipe into a text filter (jq, head, tail, wc, grep, tr, cut, column); anything that could
# chain, substitute, redirect or splat (; & $ ` < > ( ) @, newlines, || ) asks.
#
# This gate stops honest mistakes; it is not a security boundary. The boundary is what the
# session's AWS role and GitHub token are allowed to do.
#
# Input: the PreToolUse JSON on stdin. Output: a permission decision as JSON on stdout.
# Portable to bash 3.2 (macOS): no ${x,,}, no empty arrays under set -u.
set -eo pipefail

# The AWS CLI profile this repository's account is reached through (CLAUDE.md, .mise.toml).
project_profile=rarebit

decide() { # decide <allow|ask> <reason>
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: $d, permissionDecisionReason: $r}}' |
    tr -d '\r'
  exit 0
}

# ---------------------------------------------------------------------------------------
# Read-only policy for aws.
#   $1 = service (e.g. ec2)   $2 = operation (e.g. describe-instances)
#   $3... = the arguments after the operation (global options can appear here too)
# Everything arrives lowercased, with '...' literals emptied to ''.
# Return 0 to run without a prompt, 1 to ask. Reads run without a prompt, except the ones
# that print secrets or create credentials, cost money, or write local files.
aws_read_only() {
  local service="$1" op="$2" a
  shift 2
  # Decrypting a parameter prints its secret, whatever the operation is called.
  for a in "$@"; do
    case "$a" in --with-decryption | --with-decryption=*) return 1 ;; esac
  done
  case "$service" in
    ce) return 1 ;;        # Cost Explorer bills $0.01 per request
    configure) return 1 ;; # prints and edits local credentials
  esac
  case "$service $op" in
    # Plain reads whose names the carve-outs below would catch. Add one only after checking
    # that its output holds no secret, and add a test row.
    "iam get-account-password-policy") return 0 ;; # the policy's rules, not a password
  esac
  case "$op" in
    # Reads that print a secret or create credentials.
    get-*secret* | get-*password* | get-*token* | get-*credential* | get-*access-details*) return 1 ;;
    # Reads that write a local file.
    get-object | get-object-torrent) return 1 ;;
  esac
  case "$op" in
    describe-* | list-* | get-*) return 0 ;;
  esac
  [[ "$service $op" == "s3 ls" ]] && return 0
  return 1
}
# ---------------------------------------------------------------------------------------

check_aws() { # arguments after `aws`
  local service="" op="" t profile=""
  local -a rest=()
    if [[ $# -eq 1 && "$1" == --version ]]; then reads+="aws --version; "; return 0; fi
  while (($#)); do
    t="$1"
    shift
    case "$t" in
      -quoted-option) decide ask "aws: an option inside quotes" ;;
      --endpoint-url | --endpoint-url=* | --ca-bundle | --ca-bundle=* | --no-verify-ssl)
        decide ask "aws: $t changes where or how requests are sent"
        ;;
      --profile) profile="${1:-}" ;; # may come before or after the operation
      --profile=*) profile="${t#--profile=}" ;;
    esac
    if [[ -n "$op" ]]; then
      rest+=("$t")
      continue
    fi
    case "$t" in
      --profile | --region | --output | --query | --color | --cli-read-timeout | --cli-connect-timeout)
        (($#)) || decide ask "aws: $t needs a value"
        shift
        continue
        ;;
      --profile=* | --region=* | --output=* | --query=* | --color=* | --cli-read-timeout=* | \
        --cli-connect-timeout=* | --debug | --no-paginate | --no-cli-pager)
        continue
        ;;
      -*) decide ask "aws: global option $t is not on the gate's list" ;;
    esac
    if [[ -z "$service" ]]; then service="$t"; else op="$t"; fi
  done
  [[ -n "$op" ]] || decide ask "aws: no service and operation found"
  # A read against the wrong account is still a mistake: only the project profile auto-runs.
  profile="${profile:-$(tr '[:upper:]' '[:lower:]' <<<"${AWS_PROFILE:-${AWS_DEFAULT_PROFILE:-default}}")}"
  [[ "$profile" == "$project_profile" ]] ||
    decide ask "aws: profile '$profile' is not the project profile '$project_profile'"
    if aws_read_only "$service" "$op" ${rest[@]+"${rest[@]}"}; then
    reads+="aws $service $op; "
    return 0
  fi
  decide ask "aws $service $op is not on the read-only list"
}

check_gh_api() { # arguments after `gh api`
  local t
  while (($#)); do
    t="$1"
    shift
    case "$t" in
      --cache | --hostname | -q | --jq | -p | --preview | -t | --template)
        (($#)) || decide ask "gh api: $t needs a value"
        shift
        ;;
      --cache=* | --hostname=* | --jq=* | --preview=* | --template=* | -i | --include | \
        --paginate | --silent | --slurp | --verbose) ;;
      -*) decide ask "gh api: $t can change the method, headers or body" ;;
    esac
  done
    reads+="gh api (GET); "
}

input="$(cat)"
cmd="$(jq -r '.tool_input.command // empty' <<<"$input" | tr -d '\r')"
[[ -n "$cmd" ]] || exit 0

# 1. Does the command mention aws or gh api as a word? Lowercase first: PowerShell is
#    case-insensitive, and grep -i is unreliable in the C locale hooks run with.
lc="$(tr '[:upper:]' '[:lower:]' <<<"$cmd")"
lead=$'(^|[[:space:];&|(){}`"\'=/\\\\])'
trail=$'([[:space:];&|(){}`"\'.]|$)'
mentions=0
grep -Eq "${lead}aws${trail}" <<<"$lc" && mentions=1
grep -Eq "${lead}gh(\\.exe)?[[:space:]]+api${trail}" <<<"$lc" && mentions=1
((mentions)) || exit 0

# 2. Judge quoted text by its quotes. Neither shell expands '...', and "..." expands nothing
#    without $, ` or \ (refused below). A quoted literal starting with - becomes the token
#    -quoted-option, so an option can't hide in quotes; any other literal is emptied.
[[ "$cmd" != *$'\n'* ]] || decide ask "multi-line command runs aws or gh api"
# shellcheck disable=SC2016 # sed patterns, not shell expansions
bare="$(sed -E -e "s/'-[^']*'/ -quoted-option /g" -e 's/"-[^"$`\\]*"/ -quoted-option /g' \
  -e "s/'[^']*'/''/g" -e 's/"[^"$`\\]*"/""/g' <<<"$lc")"
stripped="${bare//\'\'/}"
stripped="${stripped//\"\"/}"
case "$stripped" in
  *[\'\"]*) decide ask "unbalanced quote, or a \$, \` or \\ inside double quotes" ;;
esac
bare="${bare//&&/;}"
case "$bare" in
  *'||'* | *[\&\$\`\<\>\(\)@]*) decide ask "command substitutes, redirects or backgrounds around aws or gh api" ;;
esac

# 3. Each command (split on ; and &&) is a read, text, or a cd into the repository.
filter() { # a text filter that never runs anything
  case "${1:-}" in
    jq | head | tail | wc | grep | tr | cut | column | uniq) return 0 ;;
    sort) # sort --compress-program runs a program: short options only
      shift
      for a in "$@"; do [[ "$a" != --* ]] || return 1; done
      return 0
      ;;
  esac
  return 1
}
text() { # never runs its arguments, so aws in them is only a pattern or a file name
  case "${1:-}" in
    cat | ls) return 0 ;;
    git) case "${2:-}" in log | show | diff | status) return 0 ;; esac ;; # not git -c: it can run a program
  esac
  filter "$@"
}
repo_cd() { # cd followed by one literal path inside this repository or its worktrees
  local re='^(d:|/d|/mnt/d)[/\\]repos[/\\]rarebit(-agents)?([/\\][[:alnum:]_./\\-]*)?$'
  [[ "${1:-}" == cd && $# -eq 2 && "$2" =~ $re && "$2" != *..* ]]
}
reads="" nread=0
IFS=';' read -ra commands <<<"$bare"
for c in ${commands[@]+"${commands[@]}"}; do
  read -ra words <<<"$c"
  ((${#words[@]})) || continue
  if repo_cd "${words[@]}"; then continue; fi
  IFS='|' read -ra segments <<<"$c"
  read -ra words <<<"${segments[0]:-}"
  case "${words[0]:-} ${words[1]:-}" in
    "aws "* | "aws.exe "* | "gh api" | "gh.exe api") ;;
    *) # text only: every part of the pipe must be a program that never runs its arguments
      for seg in "${segments[@]}"; do
        read -ra words <<<"$seg"
        text ${words[@]+"${words[@]}"} || decide ask "aws or gh api runs inside another command (${words[0]:-})"
      done
      continue
      ;;
  esac
  [[ "$c" != *\\* ]] || decide ask "a backslash in an aws or gh api call"
  for seg in ${segments[@]+"${segments[@]:1}"}; do
    read -ra words <<<"$seg"
    filter ${words[@]+"${words[@]}"} || decide ask "aws or gh api output is piped into '${words[0]:-}'"
  done
  read -ra words <<<"${segments[0]}"
  case "${words[0]}" in
    aws | aws.exe) check_aws ${words[@]+"${words[@]:1}"} ;;
    *) check_gh_api ${words[@]+"${words[@]:2}"} ;;
  esac
  nread=$((nread + 1))
done
((nread)) || exit 0 # aws or gh api appear only as text: normal rules apply
decide allow "read-only: ${reads%; }"
