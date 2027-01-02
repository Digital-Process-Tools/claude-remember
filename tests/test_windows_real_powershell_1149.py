"""#1149: the default hidden launcher, PowerShell, against a real Windows host.

tests/test_detach_unc_and_powershell_1146_1149.py pins the launcher ORDER with
stub launchers on every platform. This module drives the real powershell.exe
and the real scripts/windows-hidden-run.ps1 on a windows-latest leg, so CI
OBSERVES that the default route actually starts the command (a marker file
appears) and never touches wscript.exe. It cannot observe whether a console
window flashes: that evidence is the #1149 reporter's, on a real desktop.

wscript.exe is shadowed by a stub that records it was called and fails, so
"never touches wscript.exe" is checked, not assumed. The positive control
(REMEMBER_DETACH_LAUNCHER=vbs) shows the same stub IS reached when VBScript
is asked for, so its silence in the default test means something.
"""

from __future__ import annotations

import os
import shlex
import subprocess
import sys
import time
from pathlib import Path

import pytest

from tests._bash_runner import resolve_bash
from tests.test_windows_hidden_detach_1002 import _stub, _to_msys_path

REPO_ROOT = Path(__file__).resolve().parent.parent
LIB = (REPO_ROOT / "scripts" / "lib-detach.sh").as_posix()
BASH = resolve_bash()

pytestmark = pytest.mark.skipif(
    sys.platform != "win32",
    reason="#1149 real-powershell evidence -- only meaningful on a real Windows host",
)


def _stub_dir(tmp_path: Path, sentinel: Path) -> Path:
    d = tmp_path / "stubs"
    d.mkdir()
    _stub(d / "wscript.exe", f'printf called > "{sentinel.as_posix()}"; exit 1')
    return d


def _detach(tmp_path: Path, stubs: Path, launcher: str, outfile: str, pidfile: str,
            save: Path) -> subprocess.CompletedProcess:
    assert BASH, "no real bash resolvable on this Windows host"
    env = dict(os.environ)
    env["TMPDIR"] = str(tmp_path)
    env["REMEMBER_DETACH_LAUNCHER"] = launcher
    script = (
        f'export PATH={shlex.quote(_to_msys_path(stubs))}:"$PATH"; '
        f'. "{LIB}"; _remember_detach_windows {shlex.quote(outfile)} {shlex.quote(pidfile)} '
        f'"{save.as_posix()}"; echo "RC=$?"'
    )
    return subprocess.run([BASH, "-c", script], env=env, capture_output=True, text=True,
                          timeout=60, check=False, cwd=str(tmp_path))


def _save_script(tmp_path: Path, marker: Path) -> Path:
    path = tmp_path / "save.sh"
    with path.open("w", encoding="utf-8", newline="") as f:
        f.write("#!/bin/sh\n" + f'printf "saved\\n" >> "{marker.as_posix()}"\n')
    path.chmod(0o755)
    return path


def _poll(path: Path, timeout: float = 20.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if path.exists():
            return True
        time.sleep(0.2)
    return path.exists()


def test_default_route_saves_through_real_powershell_1149(tmp_path):
    sentinel, marker = tmp_path / "wscript-called", tmp_path / "marker.txt"
    stubs = _stub_dir(tmp_path, sentinel)
    save = _save_script(tmp_path, marker)
    r = _detach(tmp_path, stubs, "", (tmp_path / "out.log").as_posix(),
                (tmp_path / "pid").as_posix(), save)
    assert "RC=0" in r.stdout, f"stdout={r.stdout!r} stderr={r.stderr!r}"
    assert _poll(marker), "the real PowerShell route returned 0 but the command never ran"
    assert not sentinel.exists(), "wscript.exe was started although PowerShell is the default"


def test_default_route_with_dev_null_leaves_no_stray_file_1149(tmp_path):
    """#1132 on the PowerShell route: /dev/null travels as @@null@@, and
    neither that placeholder nor a file named nul may appear."""
    sentinel, marker = tmp_path / "wscript-called", tmp_path / "marker.txt"
    stubs = _stub_dir(tmp_path, sentinel)
    save = _save_script(tmp_path, marker)
    r = _detach(tmp_path, stubs, "", "/dev/null", "/dev/null", save)
    assert "RC=0" in r.stdout, f"stdout={r.stdout!r} stderr={r.stderr!r}"
    assert _poll(marker), "the real PowerShell route returned 0 but the command never ran"
    names = os.listdir(str(tmp_path))
    assert "nul" not in names and "@@null@@" not in names, names


def test_vbs_opt_back_reaches_the_wscript_stub_1149(tmp_path):
    """Positive control for the two tests above: with VBScript asked for, the
    same stub on the same PATH is reached (and, failing, gives RC=1)."""
    sentinel, marker = tmp_path / "wscript-called", tmp_path / "marker.txt"
    stubs = _stub_dir(tmp_path, sentinel)
    save = _save_script(tmp_path, marker)
    r = _detach(tmp_path, stubs, "vbs", (tmp_path / "out.log").as_posix(),
                (tmp_path / "pid").as_posix(), save)
    assert "RC=1" in r.stdout, f"stdout={r.stdout!r} stderr={r.stderr!r}"
    assert sentinel.exists(), "the wscript.exe stub was not reached -- the default test proves nothing"


def test_real_powershell_healthy_path_latency_1149(tmp_path, capsys):
    """#1149 review: powershell.exe now runs first, synchronously inside the
    PostToolUse hook, under the same watchdog whose bound was sized from
    wscript.exe timings alone (test_real_wscript_healthy_path_latency in
    tests/test_windows_real_wscript_1002.py). This is the same measurement
    on the PowerShell route, against the same loose bound, so a cold
    PowerShell 5.1 start that eats into the watchdog fails here instead of
    stalling saves. The numbers are printed for the CI log of this job.

    "call" is hook entry to return (what the hook pays); "total" adds the
    wait until the command has actually run, matching the wscript test."""
    runs = 5
    stubs = _stub_dir(tmp_path, tmp_path / "wscript-called")
    call_times, total_times = [], []
    for i in range(runs):
        marker = tmp_path / f"marker-{i}.txt"
        save = _save_script(tmp_path, marker)
        t0 = time.monotonic()
        r = _detach(tmp_path, stubs, "", (tmp_path / f"out-{i}.log").as_posix(),
                    (tmp_path / f"pid-{i}").as_posix(), save)
        call_times.append(time.monotonic() - t0)
        assert "RC=0" in r.stdout, f"run {i}: stdout={r.stdout!r} stderr={r.stderr!r}"
        assert _poll(marker), f"run {i}: the command never ran"
        total_times.append(time.monotonic() - t0)

    with capsys.disabled():
        print()
        print(f"#1149 healthy-path latency (N={runs}, real powershell.exe):")
        print(f"  call  : {call_times} max={max(call_times):.3f}s")
        print(f"  total : {total_times} max={max(total_times):.3f}s")

    assert max(total_times) < 2.5, (
        f"healthy PowerShell-route call took {max(total_times):.3f}s -- more than half "
        f"the watchdog bound; re-measure before trusting that bound (#1149)"
    )
