"""`plat new-service` (ADR 0102): a new service on the golden path, in two pull requests.

1. `plat new-service <name> --repositories-only` adds the name to `image_services` in
   infra/live/_global/shared.hcl: the service's two image repositories in ECR, main and PR (ADR 0036). That
   pull request is infra only. A person applies it from main once it merges (CLAUDE.md rule 2), never from an
   unmerged branch: the github-oidc unit holds every CI role's policies.
2. `plat new-service <name> --description … --owner … --tier …` writes the service from the template in
   templates/service: a Go HTTP service with the runtime contract, its image and its tests, the shared chart's
   values per environment, its catalog entry and its runbook. It adds the service where the platform lists
   services by hand: its check in ci/checks.yaml and .github/workflows/ci.yml, its make targets in the root
   Makefile, and deploy/argocd/apps/previews.yaml (a preview runs every service in deploy/apps). It refuses
   until step 1 is on the branch, so the pull request's images have somewhere to go.
Everything else finds the service by its folders (ci/services.sh): the image build and its scan, the preview's
images, the promotion to prod, kind's images and Argo CD's Applications.

It changes files only, and checks everything before writing anything.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path

TEMPLATES = Path(__file__).parent / "templates"
SERVICE_TEMPLATE = TEMPLATES / "service"
CI_JOB = TEMPLATES / "fragments" / "ci-job.yml.tmpl"
MAKE_TARGETS = TEMPLATES / "fragments" / "make-targets.mk.tmpl"

# A DNS label that is also a Helm release, an ECR repository part, a make target and a check name. Short,
# so <name>-image-smoke and Prometheus' <name>_http_request_duration_seconds_bucket stay readable.
NAME_RE = re.compile(r"^[a-z][a-z0-9]*(-[a-z0-9]+)*$")
MAX_NAME = 20
# Names the platform uses for something else: CI's jobs and checks, the environments, the add-on folders.
# The Makefile's targets and variables are read from it (see make_names).
RESERVED = frozenset({
    "all", "checks", "ci-ok", "changes", "runners", "gate-tests", "lint", "images", "image", "preview", "previews",
    "promote", "platform", "kind", "prod", "root", "argocd", "monitoring", "keda", "namespace", "test", "tests",
})
OWNER_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}$")  # a GitHub login
# One sentence in plain words: it goes into a Dockerfile label, Go and YAML comments, Markdown and the catalog.
DESCRIPTION_RE = re.compile(r"^[A-Z][A-Za-z0-9 ,;:'()/-]{8,118}\.$")
PLACEHOLDER_RE = re.compile(r"__[A-Z][A-Z_]*__")

CHECKS = Path("ci/checks.yaml")
CI = Path(".github/workflows/ci.yml")
MAKEFILE = Path("Makefile")
PREVIEWS = Path("deploy/argocd/apps/previews.yaml")
SHARED = Path("infra/live/_global/shared.hcl")
CI_MARKER = "  # plat new-service adds each new service's check above this line (ADR 0102).\n"
MAKE_MARKER = "# plat new-service adds each new service's targets above this line (ADR 0102).\n"
IMAGE_SERVICES_RE = re.compile(r"^(\s*image_services\s*=\s*\[)([^\]\n]*)\]", re.M)


class ScaffoldError(ValueError):
    """The service can't be made as asked; nothing was written."""


@dataclass(frozen=True)
class Spec:
    name: str
    description: str
    owner: str
    tier: int

    def values(self) -> dict[str, str]:
        return {
            "__SERVICE__": self.name,
            "__SERVICE_UPPER__": self.name.upper(),
            "__METRIC__": self.name.replace("-", "_"),
            "__DESCRIPTION__": self.description,
            # A JSON string is a YAML double-quoted scalar: never read as a boolean, a number or null.
            "__DESCRIPTION_YAML__": json.dumps(self.description),
            "__OWNER__": self.owner,
            "__OWNER_YAML__": json.dumps(self.owner),
            "__TIER__": str(self.tier),
        }


@dataclass
class Plan:
    """What new-service writes: new files, and the new text of files that exist. Paths are repo-relative."""

    new: dict[Path, str] = field(default_factory=dict)
    edits: dict[Path, str] = field(default_factory=dict)


def check_name(name: str) -> list[str]:
    problems = []
    if not NAME_RE.match(name) or len(name) > MAX_NAME:
        problems.append(f"the name must be lowercase letters, digits and single hyphens, start with a letter, "
                        f"at most {MAX_NAME} characters: {name!r}")
    if name in RESERVED or name.endswith("-migrate"):
        # -migrate: the platform reads <service>-migrate as the Job that runs <service>'s image.
        problems.append(f"{name!r} is a name the platform uses for something else")
    return problems


def check_spec(spec: Spec) -> None:
    problems = check_name(spec.name)
    if not OWNER_RE.match(spec.owner):
        problems.append(f"the owner must be a GitHub login: {spec.owner!r}")
    if spec.tier not in (1, 2, 3):
        problems.append(f"the tier must be 1, 2 or 3 (catalog/README.md → Tiers): {spec.tier}")
    if not DESCRIPTION_RE.match(spec.description):
        problems.append("the description must be one sentence of 10 to 120 characters: a capital letter first, "
                        "a period last, and only letters, digits, spaces and , ; : ' ( ) / - in between")
    if problems:
        raise ScaffoldError("; ".join(problems))


def render(text: str, spec: Spec, where: str) -> str:
    for key, value in spec.values().items():
        text = text.replace(key, value)
    left = PLACEHOLDER_RE.search(text)
    if left:
        raise ScaffoldError(f"{where}: the template has a placeholder plat doesn't fill: {left.group(0)}")
    return text


def template_files(spec: Spec) -> dict[Path, str]:
    files = {}
    for src in sorted(SERVICE_TEMPLATE.rglob("*.tmpl")):
        rel = src.relative_to(SERVICE_TEMPLATE).as_posix().removesuffix(".tmpl").replace("__SERVICE__", spec.name)
        files[Path(rel)] = render(src.read_text(encoding="utf-8"), spec, rel)
    return files


def _once(pattern: re.Pattern[str], text: str, where: Path) -> re.Match[str]:
    found = list(pattern.finditer(text))
    if len(found) != 1:
        raise ScaffoldError(f"{where}: expected one {pattern.pattern!r}, found {len(found)}: was it reformatted?")
    return found[0]


def make_names(text: str) -> set[str]:
    """Every target and variable the Makefile defines: a service's targets mustn't replace one (make keeps
    the later recipe of a target, with only a warning)."""
    names = set()
    for line in text.splitlines():
        if line.startswith(("\t", "#", " ")):
            continue
        target = re.match(r"^([A-Za-z0-9_.%/ -]+?)\s*:(?!=)", line)
        variable = re.match(r"^(?:export\s+|override\s+)?([A-Za-z0-9_.-]+)\s*(?:[:?+!]|::)?=", line)
        if variable:
            names.add(variable.group(1))
        elif target:
            names.update(target.group(1).split())
    return names


def add_check(text: str, name: str) -> str:
    """ci/checks.yaml: the service's own check, run when apps/<name>/ changes. checks: is the file's last key."""
    start = _once(re.compile(r"^checks:\n", re.M), text, CHECKS).end()
    if re.search(r"^\S", text[start:], re.M):
        raise ScaffoldError(f"{CHECKS}: checks: is no longer the last key")
    if re.search(rf"^  {re.escape(name)}:", text[start:], re.M):
        raise ScaffoldError(f"{CHECKS}: a check named {name} exists")
    return text.rstrip("\n") + f"\n  {name}:\n    - apps/{name}/ # made by plat new-service (ADR 0102)\n"


def add_ci_job(text: str, job: str, name: str) -> str:
    """ci.yml: the check's job above the marker, and the job in ci-ok's needs, before images."""
    if re.search(rf"^  {re.escape(name)}:\n", text, re.M):
        raise ScaffoldError(f"{CI}: a job named {name} exists")
    if text.count(CI_MARKER) != 1:
        raise ScaffoldError(f"{CI}: expected the line {CI_MARKER.strip()!r} once")
    text = text.replace(CI_MARKER, job + CI_MARKER)
    needs = _once(re.compile(r"^    needs: \[runners, changes, gate-tests, [a-z0-9, -]*\bimages\b[a-z0-9, -]*\]$", re.M),
                  text, CI)
    line = needs.group(0).replace(" images", f" {name}, images", 1)
    return text[:needs.start()] + line + text[needs.end():]


def add_make_targets(text: str, block: str, name: str) -> str:
    """The root Makefile: the service's targets above the marker, where its code owners review them. None of
    them may replace a target or a variable the Makefile has."""
    taken = make_names(text) & {name, f"{name}-image", f"{name}-image-smoke", f"{name.upper()}_IMAGE"}
    if taken:
        raise ScaffoldError(f"{MAKEFILE}: {', '.join(sorted(taken))} would replace what the Makefile has")
    if text.count(MAKE_MARKER) != 1:
        raise ScaffoldError(f"{MAKEFILE}: expected the line {MAKE_MARKER.strip()!r} once")
    return text.replace(MAKE_MARKER, block + MAKE_MARKER)


def add_preview(text: str, name: str) -> str:
    """previews.yaml: the services a preview runs, one source each."""
    found = _once(re.compile(r'range \$svc := list((?: "[a-z0-9-]+")+)'), text, PREVIEWS)
    if f'"{name}"' in found.group(1).split():
        raise ScaffoldError(f"{PREVIEWS}: a preview runs {name} already")
    return text[:found.end()] + f' "{name}"' + text[found.end():]


def image_services(text: str) -> list[str]:
    found = _once(IMAGE_SERVICES_RE, text, SHARED)
    return [s.strip().strip('"') for s in found.group(2).split(",") if s.strip()]


def add_image_repositories(text: str, name: str) -> str:
    """shared.hcl: the services with an image, each with a main and a PR repository in ECR."""
    if name in image_services(text):
        raise ScaffoldError(f"{SHARED}: {name} has image repositories already")
    found = _once(IMAGE_SERVICES_RE, text, SHARED)
    return text[:found.end() - 1] + f', "{name}"' + text[found.end() - 1:]


def _read(root: Path, rel: Path) -> str:
    if not (root / rel).is_file():
        raise ScaffoldError(f"no {rel}: run it from the repository's checkout")
    return (root / rel).read_text(encoding="utf-8")


def _not_taken(root: Path, name: str) -> None:
    taken = [p for p in (f"apps/{name}", f"deploy/apps/{name}", f"catalog/{name}.yaml",
                         f"docs/runbooks/{name}.md") if (root / p).exists()]
    if taken:
        raise ScaffoldError(f"{name} exists already: {', '.join(taken)}")


def plan_repositories(root: Path, name: str) -> Plan:
    """Step 1: the name in image_services, nothing else."""
    problems = check_name(name)
    if problems:
        raise ScaffoldError("; ".join(problems))
    _not_taken(root, name)
    # Step 2's edits must fit too: a name refused there is refused now, not one merged pull request later.
    add_check(_read(root, CHECKS), name)
    add_ci_job(_read(root, CI), "", name)
    add_make_targets(_read(root, MAKEFILE), "", name)
    add_preview(_read(root, PREVIEWS), name)
    return Plan(edits={SHARED: add_image_repositories(_read(root, SHARED), name)})


def plan(root: Path, spec: Spec) -> Plan:
    """Step 2: everything else, checked first. It refuses before writing anything."""
    check_spec(spec)
    _not_taken(root, spec.name)
    if spec.name not in image_services(_read(root, SHARED)):
        raise ScaffoldError(f"{spec.name} has no image repositories yet: run plat new-service {spec.name} "
                            "--repositories-only first, merge that pull request, and have it applied from main "
                            "(docs/runbooks/new-service.md)")
    result = Plan(new=template_files(spec))
    taken = [str(p) for p in result.new if (root / p).exists()]
    if taken:
        raise ScaffoldError(f"these files exist already: {', '.join(taken)}")
    result.edits[CHECKS] = add_check(_read(root, CHECKS), spec.name)
    # Each fragment, then a blank line before its marker (a fragment ends with one newline, as every file does)
    job = render(CI_JOB.read_text(encoding="utf-8"), spec, str(CI_JOB)).rstrip("\n") + "\n\n"
    result.edits[CI] = add_ci_job(_read(root, CI), job, spec.name)
    targets = render(MAKE_TARGETS.read_text(encoding="utf-8"), spec, str(MAKE_TARGETS)).rstrip("\n") + "\n\n"
    result.edits[MAKEFILE] = add_make_targets(_read(root, MAKEFILE), targets, spec.name)
    result.edits[PREVIEWS] = add_preview(_read(root, PREVIEWS), spec.name)
    return result


def write(root: Path, result: Plan) -> None:
    for rel, text in {**result.new, **result.edits}.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text.encode("utf-8"))  # LF everywhere (.gitattributes), on Windows too


def next_steps_repositories(name: str) -> str:
    return f"""Next:
  1. make check && make infra, then commit on a branch (infra: image repositories for {name}) and open the pull
     request. Its plan comment shows _global/ecr adding rarebit/{name} and rarebit/pr/{name}, and _global/github-oidc
     letting the CI roles push to them.
  2. Once it merges, a person applies both from main (CLAUDE.md rule 2; empty repositories cost nothing),
     in WSL after aws login --profile rarebit:
       git switch main && git pull
       cd infra/live/_global/ecr && terragrunt apply
       cd ../github-oidc && terragrunt apply
  3. Then, on a new branch from main: plat new-service {name} --description ... --owner ... --tier ...
docs/runbooks/new-service.md has the whole path."""


def next_steps(spec: Spec) -> str:
    n = spec.name
    return f"""Next:
  1. Its tests and its image's contract:   make {n} {n}-image-smoke
  2. The repository's checks:              make check && make deploy
  3. Say what it does in docs/architecture.md (a service changes the components: CLAUDE.md → Documentation map),
     then commit on a branch and open the pull request. CI pushes its images to the repositories applied in
     step 1, and its preview runs {n} with the others.
  4. After the merge, main's build pushes rarebit/{n}, and the promotion pull request pins it in prod (ADR 0084).
docs/runbooks/new-service.md has the whole path."""
