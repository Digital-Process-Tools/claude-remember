"""#1147: measurable SessionStart fork reduction, counted by execution.

Baseline (one dev machine, macOS bash 3.2, warm run, COUNTED shims) before
this change: 30 spawns -- 9 rm, 3 mktemp, 4 mv, 2 tr, 2 sed, 4 stat ...
Removed here: the no-op `rm -f` of save-session.pid, the session-store
`mktemp`, and one of the dispatcher's two scratch-file `rm -f` calls.
Deliberately kept (see the PR): log()'s `tr` (#621 history), the cache
`mktemp`s in the shared TMPDIR (#429).
"""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))

from . import test_session_start_spawn_reduction_679 as base

pytestmark = pytest.mark.skipif(
    sys.platform == "win32" or base.BASH is None,
    reason="Git/bin/bash.exe prepends /usr/bin ahead of the shim dir, so "
    "coreutils spawns are not observable on Windows (#679)",
)


def test_warm_start_does_not_rm_a_missing_pid_file_1147(tmp_path):
    warm = base._warm_spawns(tmp_path)
    offending = [s for s in warm if s.startswith("rm") and "save-session.pid" in s]
    assert not offending, f"rm of an absent pid file still forks: {offending}"


def test_pid_file_present_is_still_removed_1147(tmp_path):
    """Positive control: the guard must not stop a real stale pid file being
    removed, and the harness must be able to see that rm."""
    home, project, remember = base.bench._store(tmp_path)
    env = base.bench._env(home, project, remember, base.os.environ["PATH"])
    log = tmp_path / "spawn.log"
    shims = base.make_shim_dir(tmp_path, log)
    pid = project / ".remember" / "tmp" / "save-session.pid"
    pid.parent.mkdir(parents=True, exist_ok=True)
    pid.write_text("999999")
    run, _, spawns = base.bench._run_once(env, shims, log)
    assert run.returncode == 0, run.stderr[-2000:]
    assert not pid.exists(), "stale pid file was not removed"
    assert any(s.startswith("rm") and "save-session.pid" in s for s in spawns)


def test_session_store_pointer_written_without_mktemp_1147(tmp_path):
    warm = base._warm_spawns(tmp_path)
    offending = [s for s in warm if s.startswith("mktemp") and "/session-store/.tmp-" in s]
    assert not offending, f"session-store still forks mktemp: {offending}"
    # Positive control: the harness does see mktemp (the shared-TMPDIR caches
    # deliberately keep theirs, #429).
    assert any(s.startswith("mktemp") for s in warm), warm


def test_dispatcher_scratch_files_removed_in_one_rm_1147(tmp_path):
    """The dispatcher's stderr/stdout/timeout scratch files go in one `rm -f`.
    Asserted on the specific spawn, not an absolute total: a CI runner's total
    differs from a dev machine's (extra stat/cp/jq spawns), as in #1143."""
    warm = base._warm_spawns(tmp_path)
    naming = [s for s in warm if s.startswith("rm") and "dispatch-stderr" in s]
    assert naming, f"positive control: no dispatcher scratch rm seen: {warm}"
    assert len(naming) == 1, naming
    assert "dispatch-stdout" in naming[0] and "dispatch-timeout" in naming[0], naming[0]
