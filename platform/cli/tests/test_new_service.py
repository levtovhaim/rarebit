"""plat new-service (ADR 0102): what it refuses, what it writes, and that the repository's own checks pass on a
copy of the repository it wrote into, through both steps."""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest
from typer.testing import CliRunner

from plat import bench as bench_lib
from plat import cli
from plat import new_service as ns

ROOT = Path(__file__).resolve().parents[3]
GOOD = ns.Spec(name="hello", description="Says hello to whoever asks, as JSON.", owner="haimlevtov", tier=3)


def spec(**changes) -> ns.Spec:
    return ns.Spec(**{**GOOD.__dict__, **changes})


# --- What it refuses --------------------------------------------------------------------------------------

@pytest.mark.parametrize("name", ["hello", "answer-curator", "a1", "x" * ns.MAX_NAME])
def test_names_it_takes(name):
    ns.check_spec(spec(name=name))


@pytest.mark.parametrize("name", [
    "Hello", "1abc", "-abc", "abc-", "a--b", "a_b", "a.b", "", "x" * (ns.MAX_NAME + 1),
    "platform", "preview", "ci-ok", "kind", "prod", "lint", "images", "promote",
    "hello-migrate",  # the platform reads <service>-migrate as the Job that runs <service>'s image
])
def test_names_it_refuses(name):
    with pytest.raises(ns.ScaffoldError):
        ns.check_spec(spec(name=name))


@pytest.mark.parametrize("owner", ["", "-x", "x-", "a b", "user:haim", "x" * 40])
def test_owners_it_refuses(owner):
    with pytest.raises(ns.ScaffoldError, match="GitHub login"):
        ns.check_spec(spec(owner=owner))


@pytest.mark.parametrize("tier", [0, 4, -1])
def test_tiers_it_refuses(tier):
    with pytest.raises(ns.ScaffoldError, match="tier"):
        ns.check_spec(spec(tier=tier))


@pytest.mark.parametrize("description", [
    "says hello.",                       # a capital first
    "Says hello",                        # a period last
    "Short.",                            # 10 characters at least
    "Says " + "x" * 120 + ".",           # 120 at most
    'Says "hello".',                     # a quote would end the Dockerfile label
    "Says hello\nto everyone.",          # one line
    "Says $HOME.",                       # nothing a shell or a template expands
    "Says hello `now`.",
    "Says __SERVICE__.",                 # nothing that looks like a placeholder
])
def test_descriptions_it_refuses(description):
    with pytest.raises(ns.ScaffoldError, match="description"):
        ns.check_spec(spec(description=description))


def test_every_problem_is_named_at_once():
    with pytest.raises(ns.ScaffoldError) as err:
        ns.check_spec(ns.Spec(name="X", description="x", owner="-", tier=9))
    assert all(word in str(err.value) for word in ("name", "owner", "tier", "description"))


@pytest.mark.parametrize("name", ["game", "validator"])
def test_a_service_that_exists_is_refused_at_both_steps(name):
    with pytest.raises(ns.ScaffoldError, match="exists already"):
        ns.plan_repositories(ROOT, name)
    with pytest.raises(ns.ScaffoldError, match="exists already"):
        ns.plan(ROOT, spec(name=name))


@pytest.mark.parametrize("name, taken", [
    ("check", "check"),          # make check, the lint gate: a later recipe would replace it
    ("help", "help"),
    ("smoke", "smoke"),
    ("kind-up", "kind-up"),
    ("hebrew-lib", "hebrew-lib"),
    ("down", "down"),
    ("plan", "a check named plan"),  # a CI check of its own
    # A variable (<NAME>_IMAGE) is refused too: add_make_targets' own test, since every *_IMAGE in the real
    # Makefile belongs to a service or catalog entry, refused first for that
])
def test_a_name_the_makefile_or_ci_has_is_refused_at_step_one(name, taken):
    with pytest.raises(ns.ScaffoldError, match=taken):
        ns.plan_repositories(ROOT, name)


def test_step_two_refuses_until_the_repositories_are_listed():
    with pytest.raises(ns.ScaffoldError, match="--repositories-only first"):
        ns.plan(ROOT, GOOD)


def test_make_names_reads_targets_and_variables():
    text = ("SHELL := bash\nFOO ?= 1\nBAR = 2\nMAKEFLAGS += -r\n.PHONY: a b\na: ## x\n\tcd x && y: z\n"
            "b c: a\n# d: comment\nexport E = 3\n")
    assert ns.make_names(text) == {"SHELL", "FOO", "BAR", "MAKEFLAGS", ".PHONY", "a", "b", "c", "E"}


def test_make_names_reads_the_real_makefile():
    names = ns.make_names((ROOT / "Makefile").read_text(encoding="utf-8"))
    assert {"check", "help", "deploy", "web-image", "IMAGE_SHA", "POSTGRES_IMAGE", "WEB_IMAGE"} <= names


# --- What it writes ---------------------------------------------------------------------------------------

def test_render_fills_every_placeholder_and_refuses_an_unknown_one():
    assert ns.render("__SERVICE__ __SERVICE_UPPER___IMAGE __METRIC___total", spec(name="a-b"), "t") == \
        "a-b A-B_IMAGE a_b_total"
    with pytest.raises(ns.ScaffoldError, match="__NOPE__"):
        ns.render("__NOPE__", GOOD, "t")


def test_the_template_writes_the_golden_path_files():
    files = ns.template_files(spec(name="my-svc"))
    assert {p.as_posix() for p in files} == {
        "apps/my-svc/Dockerfile", "apps/my-svc/Dockerfile.dockerignore", "apps/my-svc/README.md",
        "apps/my-svc/go.mod", "apps/my-svc/go.sum", "apps/my-svc/main.go", "apps/my-svc/main_test.go",
        "apps/my-svc/test/image-smoke.sh",
        "deploy/apps/my-svc/values.yaml", "deploy/envs/kind/my-svc/values.yaml",
        "deploy/envs/prod/my-svc/values.yaml", "deploy/envs/preview/my-svc/values.yaml",
        "catalog/my-svc.yaml", "docs/runbooks/my-svc.md",
    }
    # No image pin anywhere: kind's come from its bootstrap, a preview's from CI, prod's from the promotion.
    assert not [p for p in files if p.name == "image-tags.yaml"]
    # No make file under apps/: its targets go in the root Makefile, which has code owners.
    assert not [p for p in files if p.suffix == ".mk" or p.name == "Makefile"]
    assert "module github.com/levtovhaim/rarebit/apps/my-svc\n" in files[Path("apps/my-svc/go.mod")]
    assert '"my_svc_http_requests_total"' in files[Path("apps/my-svc/main.go")]
    values = files[Path("deploy/apps/my-svc/values.yaml")]
    assert "repository: rarebit/my-svc\n" in values and 'owner: "haimlevtov" ' in values and 'tier: "3"' in values


def test_the_catalog_description_and_owner_are_quoted_yaml_strings():
    text = ns.template_files(spec(description="Says: hello, world (twice).", owner="null")).get(Path("catalog/hello.yaml"))
    assert f"  description: {json.dumps('Says: hello, world (twice).')}\n" in text
    assert "  owner: user:null\n" in text and '    tier: "3"\n' in text
    values = ns.template_files(spec(owner="null"))[Path("deploy/apps/hello/values.yaml")]
    assert 'owner: "null" ' in values  # a string, never YAML's null


def test_every_file_ends_with_one_newline_and_has_no_carriage_return():
    for rel, text in ns.template_files(GOOD).items():
        assert text.endswith("\n") and not text.endswith("\n\n"), rel
        assert "\r" not in text, rel


# --- Where it wires the service in ------------------------------------------------------------------------

CHECKS = "all:\n  - ci/\n\nchecks:\n  web:\n    - apps/web/\n  bots:\n    - apps/bots/\n"
CI = ("jobs:\n  bots:\n    needs: [runners, changes]\n\n" + ns.CI_MARKER + "\n  images:\n    name: image\n"
      "  ci-ok:\n    needs: [runners, changes, gate-tests, lint, web, bots, images, preview, promote]\n")
MAKE = "WEB_IMAGE ?= x\nweb-image: ## x\n\tdocker build .\n\n" + ns.MAKE_MARKER
PREVIEWS = '      {{- range $svc := list "validator" "validator-migrate" "game" "web" "redis" }}\n'
SHARED = 'locals {\n  image_services = ["validator", "game", "web", "bots"]\n}\n'


def test_add_check_appends_the_service_check():
    out = ns.add_check(CHECKS, "hello")
    assert out.endswith("  bots:\n    - apps/bots/\n  hello:\n    - apps/hello/ # made by plat new-service (ADR 0102)\n")
    with pytest.raises(ns.ScaffoldError, match="exists"):
        ns.add_check(out, "hello")
    with pytest.raises(ns.ScaffoldError, match="last key"):
        ns.add_check(CHECKS + "later:\n  - x\n", "hello")


def test_add_ci_job_puts_the_job_above_the_marker_and_in_ci_oks_needs():
    out = ns.add_ci_job(CI, "  hello:\n    needs: [runners, changes]\n\n", "hello")
    assert "  hello:\n    needs: [runners, changes]\n\n" + ns.CI_MARKER in out
    assert "    needs: [runners, changes, gate-tests, lint, web, bots, hello, images, preview, promote]\n" in out
    with pytest.raises(ns.ScaffoldError, match="exists"):
        ns.add_ci_job(out, "  hello:\n", "hello")
    with pytest.raises(ns.ScaffoldError, match="above this line"):
        ns.add_ci_job(CI.replace(ns.CI_MARKER, ""), "  hello:\n", "hello")


def test_add_make_targets_puts_them_above_the_marker_and_never_replaces_one():
    out = ns.add_make_targets(MAKE, "hello: ## x\n\n", "hello")
    assert "hello: ## x\n\n" + ns.MAKE_MARKER in out
    with pytest.raises(ns.ScaffoldError, match="hello would replace"):
        ns.add_make_targets(out, "", "hello")
    with pytest.raises(ns.ScaffoldError, match="WEB_IMAGE, web-image would replace"):
        ns.add_make_targets(MAKE, "", "web")
    with pytest.raises(ns.ScaffoldError, match="above this line"):
        ns.add_make_targets(MAKE.replace(ns.MAKE_MARKER, ""), "", "hello")


def test_add_preview_adds_the_service_to_what_a_preview_runs():
    out = ns.add_preview(PREVIEWS, "hello")
    assert 'list "validator" "validator-migrate" "game" "web" "redis" "hello" }}' in out
    with pytest.raises(ns.ScaffoldError, match="already"):
        ns.add_preview(out, "hello")
    with pytest.raises(ns.ScaffoldError, match="reformatted"):
        ns.add_preview(PREVIEWS + PREVIEWS, "hello")


def test_add_image_repositories_lists_the_service():
    out = ns.add_image_repositories(SHARED, "hello")
    assert '  image_services = ["validator", "game", "web", "bots", "hello"]\n' in out
    assert ns.image_services(out) == ["validator", "game", "web", "bots", "hello"]
    with pytest.raises(ns.ScaffoldError, match="already"):
        ns.add_image_repositories(out, "hello")


def test_the_real_files_have_every_anchor():
    """On this checkout, read-only: step 1 finds its place and checks step 2's, and step 2 does on a copy of
    the files with step 1 done; nothing it would write exists yet."""
    step1 = ns.plan_repositories(ROOT, "hello")
    assert set(step1.edits) == {ns.SHARED} and not step1.new
    assert "hello" in ns.image_services(step1.edits[ns.SHARED])


# --- The command ------------------------------------------------------------------------------------------

def copy_of_the_repository(dest: Path) -> Path:
    """The checkout's files as they are on disk, tracked or new (never ignored ones), in a directory of their own."""
    files = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=ROOT,
                           check=True, capture_output=True).stdout.split(b"\0")
    for f in filter(None, files):
        src = ROOT / f.decode()
        if src.is_file():
            (dest / f.decode()).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dest / f.decode())
    return dest


STEP1 = ["new-service", "hello", "--repositories-only"]
STEP2 = ["new-service", "hello", "--description", GOOD.description, "--owner", GOOD.owner, "--tier", "3"]


@pytest.fixture
def repo(tmp_path, monkeypatch):
    root = copy_of_the_repository(tmp_path)
    monkeypatch.setattr(bench_lib, "repo_root", lambda: root)
    return root


def test_step_one_writes_only_the_repositories(repo):
    result = CliRunner().invoke(cli.app, STEP1)
    assert result.exit_code == 0, result.output
    listed = [line.split() for line in result.output.splitlines() if line.startswith(("  new ", "  change "))]
    assert listed == [["change", "infra/live/_global/shared.hcl"]]
    assert "terragrunt apply" in result.output and "from main" in result.output
    assert "hello" in ns.image_services((repo / ns.SHARED).read_text(encoding="utf-8"))
    assert not (repo / "apps/hello").exists()
    assert (repo / ns.CI).read_bytes() == (ROOT / ns.CI).read_bytes()


def test_dry_run_writes_nothing(repo):
    assert CliRunner().invoke(cli.app, STEP1).exit_code == 0
    result = CliRunner().invoke(cli.app, [*STEP2, "--dry-run"])
    assert result.exit_code == 0, result.output
    assert "new     apps/hello/main.go" in result.output and "change  Makefile" in result.output
    assert not (repo / "apps/hello").exists()
    assert (repo / ns.CI).read_bytes() == (ROOT / ns.CI).read_bytes()


def test_both_steps_write_the_service_then_refuse_it_again(repo):
    assert CliRunner().invoke(cli.app, STEP1).exit_code == 0
    result = CliRunner().invoke(cli.app, STEP2)
    assert result.exit_code == 0, result.output
    assert "Made hello: 14 new files, 4 changed." in result.output
    assert b"\r" not in (repo / "apps/hello/main.go").read_bytes()
    make = (repo / "Makefile").read_text(encoding="utf-8")
    assert "hello-image-smoke: hello-image ##" in make and make.index("hello:") < make.index(ns.MAKE_MARKER)
    for args in (STEP1, STEP2):
        again = CliRunner().invoke(cli.app, args)
        assert again.exit_code == 1 and "exists already" in again.output


@pytest.mark.parametrize("args, why", [
    ([*STEP2[:-1], "4"], "tier"),
    (STEP2[:-2], "give --description, --owner and --tier"),
    ([*STEP1, "--owner", "haimlevtov"], "--repositories-only takes no --owner"),
])
def test_a_bad_command_writes_nothing(repo, args, why):
    assert CliRunner().invoke(cli.app, STEP1).exit_code == 0
    before = (repo / ns.SHARED).read_bytes()
    result = CliRunner().invoke(cli.app, args)
    assert result.exit_code == 1 and why in result.output
    assert not (repo / "apps/hello").exists() and (repo / ns.SHARED).read_bytes() == before


needs_tools = pytest.mark.skipif(not (shutil.which("yq") and shutil.which("jq") and shutil.which("bash")),
                                 reason="needs yq, jq and bash (mise install)")


@needs_tools
def test_the_repositorys_checks_pass_after_each_step(repo):
    """ci/test-changed-checks.sh on the copy, after step 1 (a name listed before its Dockerfile) and after step 2
    (the check is a job, ci-ok waits for it, its path exists, its image has its check and its repositories);
    and ci/services.sh lists it with the others."""
    def checks():
        run = subprocess.run(["bash", "ci/test-changed-checks.sh"], cwd=repo, capture_output=True, text=True)
        assert run.returncode == 0, run.stdout + run.stderr

    def preview_images():
        return subprocess.run(["bash", "ci/services.sh", "preview-images"], cwd=repo, check=True,
                              capture_output=True, text=True).stdout.split()
    # The repository's own services, whatever they are today; bots among them, since the canary runs it (ADR 0140).
    before = preview_images()
    assert "bots" in before and "hello" not in before, before
    assert CliRunner().invoke(cli.app, STEP1).exit_code == 0
    checks()
    assert CliRunner().invoke(cli.app, STEP2).exit_code == 0
    checks()
    assert preview_images() == sorted([*before, "hello"])
    make = subprocess.run(["make", "-n", "hello-image-smoke"], cwd=repo, capture_output=True, text=True)
    assert make.returncode == 0 and "docker build -f apps/hello/Dockerfile" in make.stdout, make.stdout + make.stderr
