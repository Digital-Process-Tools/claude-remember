"""#1157: a hook that cannot open hook-errors.log must carry on quietly.

The stderr-append redirect to logs/hook-errors.log lives in
bootstrap-dirs.sh (the slow path every hook sources) and in post-tool-hook.sh's
fast path. When the open fails (log path replaced by a directory, a cloud-synced
folder mid-sync, ENOSPC, permissions) bash prints the failure on the still-live
fd 2 and the bare `exec` returns non-zero -- the harness shows "PostToolUse:Bash
hook failed" with that text, for a log the user never asked about.

The log is made unopenable by making its path a directory: the same EISDIR on
every OS, and independent of whether the test runs as root (a chmod would not
stop root).
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from pipeline.slug import session_dir_slug as _slug

pytestmark = pytest.mark.skipif(
    sys.platform == "win32",
    reason="bash hook subprocess + POSIX semantics -- not portable to Windows runners",
)

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = REPO_ROOT / "scripts"
SESSION = "dddddddd-0000-4000-8000-000000001157"
TOOL_LINE = '{"type":"assistant","message":{"content":"x"}}' + chr(10)
TO_STDERR = "1" + chr(62) + "&2"


def _project(tmp_path: Path):
    home = tmp_path / "home"
    project = tmp_path / "project"
    remember = project / ".remember"
    session_dir = home / ".claude" / "projects" / _slug(str(project))
    session_dir.mkdir(parents=True)
    (remember / "tmp").mkdir(parents=True)
    (remember / "logs").mkdir(parents=True)
    (remember / "config.json").write_text(
        json.dumps({"thresholds": {"delta_lines_trigger": 5000}}), encoding="utf-8"
    )
    (session_dir / f"{SESSION}.jsonl").write_text(TOOL_LINE * 3)
    env = {
        **os.environ,
        "HOME": str(home),
        "CLAUDE_PROJECT_DIR": str(project),
        "CLAUDE_PLUGIN_ROOT": str(REPO_ROOT),
        "REMEMBER_DIR": str(remember),
        "_LIB_MEMORY_DIR_LOADED": "1",
    }
    return env, remember


def _post_tool(env):
    payload = json.dumps({
        "session_id": SESSION,
        "hook_event_name": "PostToolUse",
        "tool_name": "Read",
        "tool_input": {"file_path": "/tmp/x"},
    })
    return subprocess.run(
        ["bash", str(SCRIPTS / "post-tool-hook.sh")],
        env=env, input=payload, capture_output=True, text=True, timeout=120,
    )


def _block_log(remember: Path):
    log = remember / "logs" / "hook-errors.log"
    if log.exists() and not log.is_dir():
        log.unlink()
    log.mkdir(exist_ok=True)


def _assert_quiet(result, *, stdout_empty=True):
    assert result.returncode == 0, (result.returncode, result.stdout, result.stderr)
    if stdout_empty:  # the prompt hook legitimately prints its status line
        assert result.stdout == "", result.stdout
    assert "hook-errors.log" not in result.stderr, result.stderr
    assert "Is a directory" not in result.stderr, result.stderr


FAST_PATH_MARK = "fastpath-probe-1157"
BOOTSTRAP_MARK = "bootstrap.marker"


def _instrumented_plugin(tmp_path: Path) -> Path:
    """A plugin root whose scripts/ is a copy with two probes added.

    * post-tool-hook.sh prints FAST_PATH_MARK on stderr right after the fast
      path's log redirect -- a line that can only exist if the fast branch ran.
    * bootstrap-dirs.sh touches a marker file -- present only if the slow chain
      (which sources bootstrap) ran. Every other top-level entry is symlinked.
    """
    root = tmp_path / "plugin"
    root.mkdir()
    for entry in REPO_ROOT.iterdir():
        if entry.name in (".git", ".claude", "scripts"):
            continue
        (root / entry.name).symlink_to(entry)
    shutil.copytree(SCRIPTS, root / "scripts")
    hook = root / "scripts" / "post-tool-hook.sh"
    text = hook.read_text(encoding="utf-8")
    anchor = "    dispatch() { :; }" + chr(10)
    assert text.count(anchor) == 1, "fast-path anchor moved"
    hook.write_text(
        text.replace(anchor, "    echo " + FAST_PATH_MARK + " " + TO_STDERR + chr(10) + anchor),
        encoding="utf-8",
    )
    boot = root / "scripts" / "bootstrap-dirs.sh"
    boot.write_text(
        boot.read_text(encoding="utf-8")
        + chr(10) + ": > " + chr(34) + "${TMPDIR:-/tmp}/" + BOOTSTRAP_MARK + chr(34) + chr(10),
        encoding="utf-8",
    )
    return root


def _fast_env(tmp_path: Path):
    env, remember = _project(tmp_path)
    plugin = _instrumented_plugin(tmp_path)
    tmpdir = tmp_path / "systmp"
    tmpdir.mkdir()
    env = {**env, "CLAUDE_PLUGIN_ROOT": str(plugin), "TMPDIR": str(tmpdir)}
    env.pop("REMEMBER_DIR")
    env.pop("_LIB_MEMORY_DIR_LOADED")
    hook = plugin / "scripts" / "post-tool-hook.sh"
    return env, remember, hook, tmpdir / BOOTSTRAP_MARK


def _run_hook(hook: Path, env):
    payload = json.dumps({"session_id": SESSION, "hook_event_name": "PostToolUse",
                          "tool_name": "Read", "tool_input": {"file_path": "/tmp/x"}})
    return subprocess.run(["bash", str(hook)], env=env, input=payload,
                          capture_output=True, text=True, timeout=120)


def test_fast_path_survives_unopenable_log(tmp_path):
    env, remember, hook, marker = _fast_env(tmp_path)
    # Run 1 resolves paths and publishes the env cache; run 2 takes the fast path.
    first = _run_hook(hook, env)
    assert first.returncode == 0, first.stderr
    assert marker.exists(), "run 1 never took the slow chain, so the cache was not primed"
    marker.unlink()
    _block_log(remember)
    second = _run_hook(hook, env)
    _assert_quiet(second)
    assert not marker.exists(), "run 2 sourced bootstrap: it was not the fast path"
    assert FAST_PATH_MARK not in second.stderr, second.stderr


def test_positive_control_fast_path_stderr_lands_in_writable_log(tmp_path):
    """The fast path's own redirect still works: its probe line goes to the log."""
    env, remember, hook, marker = _fast_env(tmp_path)
    assert _run_hook(hook, env).returncode == 0
    marker.unlink()
    log = remember / "logs" / "hook-errors.log"
    second = _run_hook(hook, env)
    assert not marker.exists(), "run 2 was not the fast path"
    assert FAST_PATH_MARK in log.read_text(encoding="utf-8"), (second.stderr, log.read_text())
    assert FAST_PATH_MARK not in second.stderr


def test_slow_path_survives_unopenable_log(tmp_path):
    env, remember = _project(tmp_path)
    _block_log(remember)  # no cache yet: bootstrap-dirs.sh does the redirect
    _assert_quiet(_post_tool(env))


def test_other_hooks_sharing_bootstrap_survive_unopenable_log(tmp_path):
    env, remember = _project(tmp_path)
    _block_log(remember)
    result = subprocess.run(
        ["bash", str(SCRIPTS / "user-prompt-hook.sh")],
        env=env, input=json.dumps({"session_id": SESSION, "prompt": "hi"}),
        capture_output=True, text=True, timeout=120,
    )
    _assert_quiet(result, stdout_empty=False)


def test_positive_control_writable_log_still_receives_stderr(tmp_path):
    """Without this the quiet cases above also pass for a hook that never logs."""
    env, remember = _project(tmp_path)
    probe = tmp_path / "probe.sh"
    probe.write_text(chr(10).join([
        "source " + str(SCRIPTS / "resolve-paths.sh"),
        "source " + str(SCRIPTS / "detect-tools.sh"),
        "source " + str(SCRIPTS / "bootstrap-dirs.sh"),
        'echo "probe-stderr-1157" ' + TO_STDERR,
        "",
    ]))
    res = subprocess.run(["bash", str(probe)], env=env, capture_output=True, text=True, timeout=60)
    log = remember / "logs" / "hook-errors.log"
    assert "probe-stderr-1157" in log.read_text(), (res.stdout, res.stderr)
    assert "probe-stderr-1157" not in res.stderr
