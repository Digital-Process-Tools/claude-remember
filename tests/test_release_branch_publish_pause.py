"""A pause switch for directory publishing in release-branch.yml.

The Anthropic directory reads the slim `release` branch, and any new commit there replaces
the version under review -- a version held for review or under an appeal is voided by the
next tag push. The marketplace, meanwhile, follows the GitHub release and must still get
new versions. So a tag push has to be able to build and check the tree WITHOUT pushing it:
when the repository variable DIRECTORY_PUBLISH_PAUSED is 'true', a tag-push run skips the
push and says so loudly; a workflow_dispatch run publishes regardless (the deliberate
"publish now" path).

The `if:` expressions are evaluated here, not string-matched, over every combination of
event and variable value -- so each "must not publish" case sits next to a "must publish"
case from the same evaluator.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release-branch.yml"
DOC = REPO_ROOT / "docs" / "releasing.md"
VAR = "DIRECTORY_PUBLISH_PAUSED"
# The one step that writes the built commit to the `release` ref.
PUSH_MARK = ":refs/" + "heads/release"
# Expression syntax, spelled without the literal operators.
AND, OR = "&" * 2, "|" * 2
EXPR_OPEN, EXPR_CLOSE = chr(36) + "{{", "}}"


def _workflow() -> dict:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))


def _eval(expr, event: str, paused: str) -> bool:
    """Evaluate the small subset of GitHub expression syntax these gates use.

    No `if:` means the step/job runs. An unset repository variable reads as ''
    on GitHub, which is what `paused=""` models.
    """
    if expr is None:
        return True
    e = str(expr).strip()
    if e.startswith(EXPR_OPEN) and e.endswith(EXPR_CLOSE):
        e = e[3:-2].strip()
    for name, lit in {"github.event_name": repr(event), f"vars.{VAR}": repr(paused)}.items():
        e = e.replace(name, lit)
    leftover = re.findall(r"\b(?:github|vars|inputs|needs|steps|env)\.[\w.]+", e)
    assert not leftover, f"gate reads something this test does not model: {leftover} in {expr!r}"
    e = e.replace(AND, " and ").replace(OR, " or ")
    e = re.sub(r"!(?!=)", " not ", e)
    return bool(eval(e, {"__builtins__": {}}, {}))  # literals only, after substitution


def _push_job() -> tuple:
    jobs = _workflow()["jobs"]
    hits = [(n, j) for n, j in jobs.items()
            if any(PUSH_MARK in (s.get("run") or "") for s in j["steps"])]
    assert len(hits) == 1, [n for n, _ in hits]
    return hits[0]


def _publishes(event: str, paused: str) -> bool:
    _, job = _push_job()
    if not _eval(job.get("if"), event, paused):
        return False
    step = next(s for s in job["steps"] if PUSH_MARK in (s.get("run") or ""))
    return _eval(step.get("if"), event, paused)


def _notice_steps() -> list:
    return [s for j in _workflow()["jobs"].values() for s in j["steps"]
            if VAR in str(s.get("if", "")) and re.search(r"::notice( [^:]*)?::", s.get("run") or "")]


# -- the gate ---------------------------------------------------------------------

@pytest.mark.parametrize("paused", ["", "false"])
def test_tag_push_publishes_when_not_paused(paused):
    """Positive control: without the switch, a tag push still publishes."""
    assert _publishes("push", paused)


def test_tag_push_does_not_publish_when_paused():
    assert not _publishes("push", "true")


@pytest.mark.parametrize("paused", ["", "false", "true"])
def test_workflow_dispatch_publishes_whatever_the_variable(paused):
    assert _publishes("workflow_dispatch", paused)


def test_only_the_push_is_gated_not_the_build_and_checks():
    """The verify job (build, file-rule check, smoke) still runs on a paused tag push,
    so the run still proves the tree is publishable."""
    push_name, _ = _push_job()
    for name, job in _workflow()["jobs"].items():
        if name == push_name:
            continue
        runs = " ".join(s.get("run") or "" for s in job["steps"])
        if "smoke_release_tree.py" not in runs:
            continue
        assert _eval(job.get("if"), "push", "true")
        for s in job["steps"]:
            run = s.get("run") or ""
            if any(k in run for k in ("build_release_tree.py", "check_release_tree.py",
                                      "smoke_release_tree.py")):
                assert _eval(s.get("if"), "push", "true"), s.get("name")
        return
    pytest.fail("no job runs smoke_release_tree.py")


# -- the skip is loud ---------------------------------------------------------------

def test_paused_tag_push_says_so_with_a_notice_and_summary():
    steps = _notice_steps()
    assert steps, f"no step announces the pause with ::notice:: (gated on {VAR})"
    fired = [s for s in steps if _eval(s.get("if"), "push", "true")]
    assert fired, "the pause notice does not fire on a paused tag push"
    run = " ".join(s["run"] for s in fired)
    assert "GITHUB_STEP_SUMMARY" in run
    assert "gh workflow run release-branch.yml -f ref=" in run


@pytest.mark.parametrize("event,paused", [("push", ""), ("push", "false"),
                                          ("workflow_dispatch", "true")])
def test_pause_notice_stays_quiet_when_publishing(event, paused):
    steps = _notice_steps()
    assert steps  # the firing case is the test above
    assert not any(_eval(s.get("if"), event, paused) for s in steps)


# -- docs ---------------------------------------------------------------------------

def test_releasing_doc_explains_the_switch():
    text = DOC.read_text(encoding="utf-8")
    assert f"gh variable set {VAR} --body true" in text
    assert f"gh variable delete {VAR}" in text
    assert "gh workflow run release-branch.yml -f ref=v" in text
    assert "appeal" in text
