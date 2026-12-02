"""`plat new-service` (ADR 0102): a new service on the golden path, in one pull request.

It writes the service from the template in templates/service (a Go HTTP service with the runtime contract,
its image, its tests, the shared chart's values per environment, its catalog entry and its runbook), and
adds it where the platform lists services by hand:
  - ci/checks.yaml and .github/workflows/ci.yml: its check, run when apps/<name>/ changes, and in ci-ok's needs;
  - deploy/argocd/apps/previews.yaml: a preview runs every service in deploy/apps (deploy/test/render.sh);
  - infra/live/_global/shared.hcl: its two image repositories in ECR, main and PR (ADR 0036).
Everything else finds the service by its folders: the image build and its scan, the preview's images, the
promotion to prod, kind's images and Argo CD's Applications.

It changes files only. The image repositories need a person's terragrunt apply (CLAUDE.md rule 2), which it
prints with the other next steps.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path

TEMPLATES = Path(__file__).parent / "templates"
SERVICE_TEMPLATE = TEMPLATES / "service"
CI_JOB = TEMPLATES / "fragments" / "ci-job.yml.tmpl"

# A DNS label that is also a Helm release, an ECR repository part, a make target and a check name. Short,
# so <name>-image-smoke and Prometheus' <name>_http_request_duration_seconds_bucket stay readable.
NAME_RE = re.compile(r"^[a-z][a-z0-9]*(-[a-z0-9]+)*$")
MAX_NAME = 20
# Names the platform uses for something else: CI's jobs and checks, the environments, the add-on folders.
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
PREVIEWS = Path("deploy/argocd/apps/previews.yaml")
SHARED = Path("infra/live/_global/shared.hcl")
CI_MARKER = "  # plat new-service adds each new service's check above this line (ADR 0102).\n"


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
            # A JSON string is a YAML double-quoted scalar: safe whatever the punctuation.
            "__DESCRIPTION_YAML__": json.dumps(self.description),
            "__OWNER__": self.owner,
            "__TIER__": str(self.tier),
        }


@dataclass
class Plan:
    """What new-service writes: new files, and the new text of files that exist. Paths are repo-relative."""

    new: dict[Path, str] = field(default_factory=dict)
    edits: dict[Path, str] = field(default_factory=dict)


def check_spec(spec: Spec) -> None:
    problems = []
    if not NAME_RE.match(spec.name) or len(spec.name) > MAX_NAME:
        problems.append(f"the name must be lowercase letters, digits and single hyphens, start with a letter, "
                        f"at most {MAX_NAME} characters: {spec.name!r}")
    if spec.name in RESERVED or spec.name.endswith("-migrate"):
        # -migrate: the platform reads <service>-migrate as the Job that runs <service>'s image.
        problems.append(f"{spec.name!r} is a name the platform uses for something else")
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


def add_preview(text: str, name: str) -> str:
    """previews.yaml: the services a preview runs, one source each."""
    found = _once(re.compile(r'range \$svc := list((?: "[a-z0-9-]+")+)'), text, PREVIEWS)
    if f'"{name}"' in found.group(1).split():
        raise ScaffoldError(f"{PREVIEWS}: a preview runs {name} already")
    return text[:found.end()] + f' "{name}"' + text[found.end():]


def add_image_repositories(text: str, name: str) -> str:
    """shared.hcl: the services with an image, each with a main and a PR repository in ECR."""
    found = _once(re.compile(r"^(\s*image_services\s*=\s*\[)([^\]\n]*)\]", re.M), text, SHARED)
    if f'"{name}"' in [s.strip() for s in found.group(2).split(",")]:
        raise ScaffoldError(f"{SHARED}: {name} has image repositories already")
    return text[:found.end() - 1] + f', "{name}"' + text[found.end() - 1:]


def plan(root: Path, spec: Spec) -> Plan:
    """Everything new-service would write, checked first: it refuses before writing anything."""
    check_spec(spec)
    taken = [p for p in (f"apps/{spec.name}", f"deploy/apps/{spec.name}", f"catalog/{spec.name}.yaml",
                         f"docs/runbooks/{spec.name}.md") if (root / p).exists()]
    if taken:
        raise ScaffoldError(f"{spec.name} exists already: {', '.join(taken)}")
    result = Plan(new=template_files(spec))
    taken = [str(p) for p in result.new if (root / p).exists()]
    if taken:
        raise ScaffoldError(f"these files exist already: {', '.join(taken)}")

    def read(rel: Path) -> str:
        if not (root / rel).is_file():
            raise ScaffoldError(f"no {rel}: run it from the repository's checkout")
        return (root / rel).read_text(encoding="utf-8")

    result.edits[CHECKS] = add_check(read(CHECKS), spec.name)
    # The job, then a blank line before the marker (the fragment ends with one newline, as every file does)
    job = render(CI_JOB.read_text(encoding="utf-8"), spec, str(CI_JOB)).rstrip("\n") + "\n\n"
    result.edits[CI] = add_ci_job(read(CI), job, spec.name)
    result.edits[PREVIEWS] = add_preview(read(PREVIEWS), spec.name)
    result.edits[SHARED] = add_image_repositories(read(SHARED), spec.name)
    return result


def write(root: Path, result: Plan) -> None:
    for rel, text in {**result.new, **result.edits}.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text.encode("utf-8"))  # LF everywhere (.gitattributes), on Windows too


def next_steps(spec: Spec) -> str:
    n = spec.name
    return f"""Next:
  1. Its tests and its image's contract:   make {n} {n}-image-smoke
  2. The repository's checks:              make check && make deploy && make infra
  3. Say what it does in docs/architecture.md (a service changes the components: CLAUDE.md → Documentation map),
     then commit on a branch and open the pull request. Its plan comment shows two new image repositories.
  4. Before CI can push its images, a person applies them (CLAUDE.md rule 2; empty repositories cost nothing),
     from that branch, in WSL after aws login --profile rarebit:
       cd infra/live/_global/ecr && terragrunt apply
       cd ../github-oidc && terragrunt apply
     then re-runs the pull request's failed jobs. Its preview then runs {n} too.
  5. After the merge, main's build pushes rarebit/{n}, and the promotion pull request pins it in prod (ADR 0084).
docs/runbooks/new-service.md has the whole path."""
