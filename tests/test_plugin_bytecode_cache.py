"""Remember's Python helpers must not mutate the installed plugin tree."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from tests._bash_runner import resolve_bash

ROOT = Path(__file__).resolve().parent.parent
BASH = resolve_bash()


@pytest.mark.skipif(BASH is None, reason="no usable bash found")
@pytest.mark.parametrize(
    ("script", "runner"),
    [("detect-tools.sh", "_remember_run_python"),
     ("lib-slug.sh", "_remember_slug_run_python")],
)
@pytest.mark.parametrize("existing_cache", [False, True])
def test_python_helpers_leave_plugin_tree_unchanged(tmp_path, script, runner,
                                                    existing_cache):
    plugin = tmp_path / "plugin"
    for directory in ("scripts", "pipeline"):
        shutil.copytree(ROOT / directory, plugin / directory,
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="0", PYTHONPATH=str(plugin),
               HOME=str(tmp_path), TMPDIR=str(tmp_path))
    env.pop("PYTHONPYCACHEPREFIX", None)
    # Positive control: a normal import works and really creates bytecode.
    control = subprocess.run(
        [sys.executable, "-c", "import pipeline.shell; print('pipeline-ready')"],
        cwd=plugin, env=env, capture_output=True, text=True, timeout=30,
    )
    assert control.returncode == 0, control.stderr
    assert control.stdout.strip() == "pipeline-ready"
    assert list(plugin.rglob("*.pyc"))
    if not existing_cache:
        for cache in plugin.rglob("__pycache__"):
            shutil.rmtree(cache)
    # Snapshot bytes and mtimes: an existing cache must not be rewritten either.
    def snapshot():
        return {p.relative_to(plugin): (p.read_bytes(), p.stat().st_mtime_ns)
                for p in plugin.rglob("*") if p.is_file()}
    before = snapshot()
    result = subprocess.run(
        [BASH, "-c",
         'source "$1"; PYTHON=python; "$2" -c '
         "\"import pipeline.shell; print('pipeline-ready')\"; "
         'printf "parent-bytecode=%s\\n" "$PYTHONDONTWRITEBYTECODE"',
         "bytecode-test", (plugin / "scripts" / script).as_posix(), runner],
        cwd=plugin, env=env, capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["pipeline-ready", "parent-bytecode=0"]
    assert snapshot() == before
