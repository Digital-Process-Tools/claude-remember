"""Shell-level regression tests for scripts/log.sh.

The critical bug we're locking down: ``MEMORY_LOG_DATE`` used to be
computed at source-time (line 43 of log.sh) BEFORE ``REMEMBER_TZ`` was
set (line 132). With an empty ``TZ=`` prefix, macOS/BSD ``date`` silently
falls back to UTC, producing filenames one day ahead of the user's
local date after roughly 20:00 EDT.

These tests run log.sh in a subprocess with a forced system ``TZ=UTC``
and a config pointing to ``America/Los_Angeles``. If log.sh respects
the config, ``MEMORY_LOG_DATE`` should match the LA date. If log.sh
has the ordering bug, it will match the UTC date instead.
"""

from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from tests import spawn_counting
from tests.spawn_counting import make_shim_dir

REPO_ROOT = Path(__file__).resolve().parent.parent
LOG_SH = REPO_ROOT / "scripts" / "log.sh"
CONFIG_EXAMPLE = REPO_ROOT / "config.example.json"


def _bash_path(p) -> str:
    """Forward-slash drive form, usable by BOTH Git Bash and the Windows
    ``python3`` that the bash scripts invoke (jq fallback, migration paths).

    `C:\\Users\\x` -> `C:/Users/x`. Git Bash and Windows Python both accept
    forward-slash drive paths; the MSYS `/c/x` form works in bash but Windows
    Python can't ``open()`` it. On POSIX the path is returned unchanged.
    """
    return str(p).replace("\\", "/")


def _find_bash():
    """Return the bash executable to use for subprocess calls.

    On POSIX, plain "bash". On Windows, the Git-for-Windows bash (NOT the
    System32 WSL launcher, which CreateProcess finds first on PATH). Returns
    None on Windows when Git Bash isn't installed → the module is skipped.
    """
    if sys.platform != "win32":
        return "bash"
    import shutil
    candidates = []
    for env_var in ("ProgramFiles", "ProgramFiles(x86)", "ProgramW6432"):
        base = os.environ.get(env_var)
        if base:
            candidates.append(Path(base) / "Git" / "bin" / "bash.exe")
            candidates.append(Path(base) / "Git" / "usr" / "bin" / "bash.exe")
    for cand in candidates:
        if cand.is_file():
            return str(cand)
    resolved = shutil.which("bash")
    if resolved and "git" in resolved.replace("\\", "/").lower():
        return resolved
    return None


_BASH = _find_bash()

pytestmark = pytest.mark.skipif(_BASH is None, reason="Git Bash not found (Windows without Git for Windows)")


def _run_logsh(project_dir, system_tz):
    """Source log.sh under the given system TZ and return MEMORY_LOG_DATE + expected date for the configured TZ."""
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project_dir)}"
    source "{_bash_path(LOG_SH)}"
    # Compute what the date SHOULD be if log.sh honored REMEMBER_TZ
    expected=$(TZ="$REMEMBER_TZ" date +%Y-%m-%d)
    # Extract the date embedded in MEMORY_LOG_FILE
    actual=$(basename "$MEMORY_LOG_FILE" | sed -E 's/^memory-//;s/\\.log$//')
    echo "EXPECTED=$expected"
    echo "ACTUAL=$actual"
    echo "REMEMBER_TZ=$REMEMBER_TZ"
    """
    env = {**os.environ, "TZ": system_tz}
    result = subprocess.run(
        [_BASH, "-c", script], env=env, capture_output=True, text=True
    )
    assert result.returncode == 0, f"log.sh failed: {result.stderr}"
    parsed = {}
    for line in result.stdout.strip().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            parsed[k] = v
    return parsed


def _make_project(tmp_path, timezone_value):
    project = tmp_path / "proj"
    (project / ".claude" / "remember").mkdir(parents=True)
    (project / ".remember" / "logs").mkdir(parents=True)
    if timezone_value is not None:
        (project / ".claude" / "remember" / "config.json").write_text(
            f'{{"timezone": "{timezone_value}"}}'
        )
    return project


def test_log_sh_uses_configured_timezone_over_system_tz(tmp_path):
    """Regression: config.timezone must drive MEMORY_LOG_DATE, not system TZ.

    With system TZ=UTC and config.timezone=America/Los_Angeles, the
    resolved MEMORY_LOG_DATE must match the LA date at the same instant.
    If the load-order bug returns, this will match the UTC date instead
    (roughly 5–8pm Pacific onwards, LA and UTC disagree on day).
    """
    project = _make_project(tmp_path, "America/Los_Angeles")
    result = _run_logsh(project, system_tz="UTC")
    assert result["REMEMBER_TZ"] == "America/Los_Angeles"
    assert result["ACTUAL"] == result["EXPECTED"], (
        f"MEMORY_LOG_DATE={result['ACTUAL']} but LA date is {result['EXPECTED']} "
        "(ordering bug: MEMORY_LOG_DATE computed before REMEMBER_TZ was set)"
    )


def test_log_sh_no_config_falls_back_to_system_local_not_utc(tmp_path):
    """Regression: no config.json should mean system local, NOT UTC.

    If REMEMBER_TZ falls back to empty string, log.sh must not pass
    ``TZ=""`` to date — that silently becomes UTC on BSD/macOS/Linux.
    Expected behavior: omit TZ prefix entirely, letting date use system TZ.
    """
    project = _make_project(tmp_path, timezone_value=None)

    # The system zone is chosen so its DATE differs from UTC's right now.
    # This used to be pinned to America/Los_Angeles, which shares a calendar
    # date with UTC for most of the day — so removing the `[ -n "$REMEMBER_TZ" ]`
    # guard, the literal historical bug, passed outside roughly 17:00–24:00 PT
    # (#175). Kiritimati (+14) differs from UTC once the UTC hour reaches 10;
    # Niue (-11) differs before 11. Between them every hour is covered, so this
    # detects the regression whenever it runs rather than a third of the time.
    utc_hour = int(subprocess.run(
        [_BASH, "-c", "TZ=UTC date +%H"], capture_output=True, text=True,
    ).stdout.strip())
    system_tz = "Pacific/Kiritimati" if utc_hour >= 10 else "Pacific/Niue"

    expected_local = subprocess.run(
        [_BASH, "-c", f"TZ={system_tz} date +%Y-%m-%d"],
        capture_output=True, text=True,
    ).stdout.strip()
    utc_date = subprocess.run(
        [_BASH, "-c", "TZ=UTC date +%Y-%m-%d"], capture_output=True, text=True,
    ).stdout.strip()
    if expected_local == utc_date:
        # The zone was chosen so the two dates cannot coincide — unless `date`
        # ignored the zone name entirely, which is what happens where there is
        # no tz database. The Windows runners are exactly that: Git Bash ships
        # no tzdata, so every TZ= resolves to UTC and this test can prove
        # nothing there. Skipping says so; failing would have blamed the code.
        pytest.skip(
            f"`date` ignores IANA zone names here ({system_tz} == UTC == "
            f"{utc_date}) — no tz database on this platform"
        )

    result = _run_logsh(project, system_tz=system_tz)
    assert result["ACTUAL"] == expected_local, (
        f"Empty REMEMBER_TZ should fall back to system local ({expected_local}), "
        f"not UTC ({utc_date}). Got: {result['ACTUAL']}"
    )


def test_log_sh_log_function_produces_filename_matching_configured_tz(tmp_path):
    """End-to-end: calling log() writes to a file whose name matches REMEMBER_TZ date."""
    project = _make_project(tmp_path, "America/Los_Angeles")
    log_dir = project / ".remember" / "logs"
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    source "{_bash_path(LOG_SH)}"
    log test "hello from tz test"
    """
    subprocess.run(
        [_BASH, "-c", script],
        env={**os.environ, "TZ": "UTC", "HOME": str(tmp_path)},
        check=True,
        capture_output=True,
    )
    files = list(log_dir.iterdir())
    assert len(files) == 1
    expected_la = subprocess.run(
        [_BASH, "-c", "TZ=America/Los_Angeles date +%Y-%m-%d"],
        capture_output=True, text=True,
    ).stdout.strip()
    assert files[0].name == f"memory-{expected_la}.log", (
        f"Log file {files[0].name} does not match LA date {expected_la}"
    )


def test_log_sh_exports_remember_tz_to_python_subprocess(tmp_path):
    """The whole point of ``export REMEMBER_TZ`` is that Python subprocesses
    (haiku calls, consolidate) inherit the configured timezone. Verify a
    Python subprocess launched after sourcing log.sh sees the variable.
    """
    project = _make_project(tmp_path, "Europe/Paris")
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    source "{_bash_path(LOG_SH)}"
    python3 -c "import os; print(os.environ.get('REMEMBER_TZ', 'MISSING'))"
    """
    result = subprocess.run(
        [_BASH, "-c", script],
        env={**os.environ, "TZ": "UTC"},
        capture_output=True, text=True,
    )
    assert result.returncode == 0, f"script failed: {result.stderr}"
    assert result.stdout.strip() == "Europe/Paris", (
        f"Python subprocess did not inherit REMEMBER_TZ: {result.stdout.strip()!r}"
    )


def test_log_sh_invalid_timezone_falls_back_to_system_local(tmp_path):
    """An invalid TZ name in config.json should not crash log.sh.

    BSD/macOS ``date`` with ``TZ=Invalid/Zone`` may silently fall back to UTC
    or produce an error depending on the OS. The key assertion: log.sh does
    NOT crash, and MEMORY_LOG_DATE is a valid date string.
    """
    project = _make_project(tmp_path, "Invalid/NotAZone")
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    source "{_bash_path(LOG_SH)}"
    echo "ACTUAL=$(basename "$MEMORY_LOG_FILE" | sed -E 's/^memory-//;s/\\.log$//')"
    echo "REMEMBER_TZ=$REMEMBER_TZ"
    """
    result = subprocess.run(
        [_BASH, "-c", script],
        env={**os.environ, "TZ": "America/New_York"},
        capture_output=True, text=True,
    )
    assert result.returncode == 0, f"log.sh crashed with invalid TZ: {result.stderr}"
    parsed = {}
    for line in result.stdout.strip().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            parsed[k] = v
    # Date should be a valid YYYY-MM-DD regardless of what the OS did with the bad TZ
    assert len(parsed.get("ACTUAL", "")) == 10, (
        f"MEMORY_LOG_DATE is not a valid date: {parsed.get('ACTUAL')!r}"
    )


def test_log_sh_explicit_utc_config_overrides_local_system_tz(tmp_path):
    """config.timezone=UTC must produce UTC dates even when system TZ is not UTC.

    This proves the config ACTUALLY drives the date, not just that it
    happens to match the system clock.
    """
    project = _make_project(tmp_path, "UTC")
    result = _run_logsh(project, system_tz="America/Los_Angeles")
    assert result["REMEMBER_TZ"] == "UTC"
    expected_utc = subprocess.run(
        [_BASH, "-c", "TZ=UTC date +%Y-%m-%d"],
        capture_output=True, text=True,
    ).stdout.strip()
    assert result["ACTUAL"] == expected_utc, (
        f"config.timezone=UTC should produce {expected_utc}, got {result['ACTUAL']}"
    )


def test_log_sh_timestamp_inside_file_uses_configured_tz(tmp_path):
    """The timestamp INSIDE the log line must also use REMEMBER_TZ.

    The original bug only affected filenames (computed at source time),
    but we should prove timestamps are also correct after the fix.
    """
    project = _make_project(tmp_path, "America/Los_Angeles")
    log_dir = project / ".remember" / "logs"
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    source "{_bash_path(LOG_SH)}"
    log test "timestamp check"
    """
    subprocess.run(
        [_BASH, "-c", script],
        env={**os.environ, "TZ": "UTC", "HOME": str(tmp_path)},
        check=True,
        capture_output=True,
    )
    files = list(log_dir.iterdir())
    assert len(files) == 1
    content = files[0].read_text()
    # Timestamp should match LA time, not UTC. We can't freeze shell time,
    # but we can verify the timestamp is from _remember_date, not bare date.
    # At minimum: format is HH:MM:SS and the line contains our message.
    lines = content.strip().splitlines()
    assert len(lines) == 1
    assert "[test] timestamp check" in lines[0]
    # Verify HH:MM:SS format at start
    timestamp = lines[0].split(" ")[0]
    parts = timestamp.split(":")
    assert len(parts) == 3, f"Timestamp not HH:MM:SS format: {timestamp!r}"
    assert all(p.isdigit() and len(p) == 2 for p in parts), (
        f"Timestamp components not 2-digit numbers: {timestamp!r}"
    )


def test_config_example_json_is_valid():
    """config.example.json must be parseable JSON.

    The PR removed the ``timezone`` key — this catches trailing comma
    or other structural issues from the edit.
    """
    content = CONFIG_EXAMPLE.read_text()
    parsed = json.loads(content)  # Raises JSONDecodeError if invalid
    assert isinstance(parsed, dict)
    # timezone should NOT be present (removed by the PR)
    assert "timezone" not in parsed, (
        "config.example.json should not contain timezone key "
        "(removed to prevent UTC default landmine)"
    )
    # time_format should still be present (from PR #34)
    assert parsed.get("time_format") == "24h"


# ── dispatch() ownership / world-writable tests (#67) ────────────────────────

def _make_dispatch_env(tmp_path: Path) -> dict:
    """Return env vars for a dispatch() test run."""
    project = _make_project(tmp_path, timezone_value=None)
    return {
        **os.environ,
        "PROJECT_DIR": _bash_path(project),
        "PIPELINE_DIR": _bash_path(REPO_ROOT),
        "_LIB_MEMORY_DIR_LOADED": "1",
        "REMEMBER_DIR": _bash_path(project / ".remember"),
    }


def _run_dispatch(tmp_path: Path, hooks_dir: Path, extra_env: dict = None) -> subprocess.CompletedProcess:
    """Source log.sh and call dispatch("test_event") against a custom hooks dir."""
    env = _make_dispatch_env(tmp_path)
    if extra_env:
        env.update(extra_env)
    script = f"""
set -e
export PROJECT_DIR="{env['PROJECT_DIR']}"
export PIPELINE_DIR="{env['PIPELINE_DIR']}"
export _LIB_MEMORY_DIR_LOADED=1
export REMEMBER_DIR="{env['REMEMBER_DIR']}"
source "{_bash_path(LOG_SH)}"
# Override REMEMBER_HOOKS_DIR to point at our temp fixture.
REMEMBER_HOOKS_DIR="{_bash_path(hooks_dir)}"
dispatch "test_event"
"""
    return subprocess.run([_BASH, "-c", script], env=env, capture_output=True, text=True)


def _write_hook(hooks_event_dir: Path, name: str, content: str, mode: int = 0o755) -> Path:
    """Write an executable hook script and set permissions."""
    hook = hooks_event_dir / name
    hook.write_text(content)
    hook.chmod(mode)
    return hook


@pytest.mark.skipif(
    sys.platform == "win32",
    reason="POSIX ownership + world-writable (0o777) semantics don't map to NTFS; "
    "the dispatch() guard is a no-op there. Git Bash fakes mode bits.",
)
class TestDispatchOwnershipChecks:
    """Regression tests for the ownership + world-writable guards in dispatch() (#67)."""

    def test_owned_not_world_writable_executes(self, tmp_path):
        """A hook owned by the current user and not world-writable runs normally."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        marker = tmp_path / "ran.txt"
        _write_hook(event_dir, "10-ok.sh", f'#!/bin/bash\ntouch "{marker}"\n', mode=0o755)

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        assert marker.exists(), "Owned, non-world-writable hook should have executed"

    def test_world_writable_hook_is_skipped(self, tmp_path):
        """A world-writable hook (mode 0o777) is skipped with a warning."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        marker = tmp_path / "ran.txt"
        _write_hook(event_dir, "10-ww.sh", f'#!/bin/bash\ntouch "{marker}"\n', mode=0o777)

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        assert not marker.exists(), "World-writable hook should have been skipped"
        assert "world-writable" in result.stderr or _dispatch_warned_in_log(tmp_path, "world-writable")

    def test_unowned_hook_is_skipped(self, tmp_path):
        """A hook whose UID doesn't match the current user is skipped with a warning.

        We can't actually chown to another UID without root, so we fake the stat
        output by patching the hook's stat call via a wrapper on PATH.
        """
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        marker = tmp_path / "ran.txt"
        hook = _write_hook(event_dir, "10-other-owner.sh", f'#!/bin/bash\ntouch "{marker}"\n', mode=0o755)

        # Create a fake stat binary that always returns UID 0 (root), regardless of file.
        fake_bin = tmp_path / "bin"
        fake_bin.mkdir()
        fake_stat = fake_bin / "stat"
        fake_stat.write_text('#!/bin/bash\necho 0\n')
        fake_stat.chmod(0o755)

        env_override = {"PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"}
        result = _run_dispatch(tmp_path, hooks_dir, extra_env=env_override)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        assert not marker.exists(), "Hook owned by different user should have been skipped"

    def test_world_writable_hook_with_a_special_mode_bit_is_still_skipped(self, tmp_path):
        """A hook that is BOTH setuid/setgid/sticky AND world-writable must still
        be skipped -- the special bit must never hide the write bit (#663).

        GNU `stat -c '%a'` (unlike BSD `stat -f '%Lp'`) prefixes the three
        permission digits with the setuid/setgid/sticky bit whenever one is
        set, so a hook at mode 4777 stats as "4777", not "777". A version of
        the folded ownership+world-writable check that matched the raw
        `stat` output against an exactly-3-digit pattern would fail to match
        a 4-digit value at all and silently treat it as "cannot tell" --
        which fails OPEN, letting a genuinely world-writable hook run. This
        pins the fix (trim to the last 3 characters before the pattern
        match) by faking `stat` to emit the GNU 4-digit shape regardless of
        which platform this test actually runs on.
        """
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        marker = tmp_path / "ran.txt"
        _write_hook(event_dir, "10-special-bit-ww.sh", f'#!/bin/bash\ntouch "{marker}"\n', mode=0o755)

        # A fake `stat` that always answers "<real uid> 4777" -- the current
        # user (so the OWNERSHIP check passes and this test reaches the
        # world-writable check), GNU-shaped with a setuid bit plus a
        # world-writable low octet, regardless of the `-c`/`-f` flag it was
        # actually called with.
        fake_bin = tmp_path / "bin"
        fake_bin.mkdir()
        fake_stat = fake_bin / "stat"
        fake_stat.write_text('#!/bin/bash\necho "$(command id -u) 4777"\n')
        fake_stat.chmod(0o755)

        env_override = {"PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"}
        result = _run_dispatch(tmp_path, hooks_dir, extra_env=env_override)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        assert not marker.exists(), (
            "A hook stat'd as mode 4777 (setuid + world-writable) must be skipped -- "
            "the setuid bit must not hide the world-writable one"
        )
        assert "world-writable" in result.stderr or _dispatch_warned_in_log(tmp_path, "world-writable")


def _dispatch_warned_in_log(tmp_path: Path, keyword: str) -> bool:
    """Check if any log file under tmp_path contains the keyword."""
    for log_file in tmp_path.rglob("memory-*.log"):
        if keyword in log_file.read_text():
            return True
    return False


# ── a failing hook's own diagnostic (#277) ───────────────────────────────────
#
# dispatch() ran every hook under `2>/dev/null` and reported a failure as
# `hook failed: <event>/<file>` — no exit status, no reason. Both halves of a
# dying hook's report were discarded at once, which is the least actionable
# form a report can take.
#
# It is not hypothetical. #258's worst case died exactly this way: a corrupt
# cooldown marker went into `$(( ))`, `50-git-backup.sh` runs `set -u`, and
# bash said `garbage: unbound variable` — naming the fault precisely, into
# /dev/null. The backup then stopped permanently and the only trace anybody
# got was the nameless line.
#
# What these pin is the post-condition, not a function's return value: a hook
# that dies with a diagnostic leaves that diagnostic in a file a human reads.
# `/remember:doctor` reports "Recent errors" from `logs/hook-errors.log`, so
# that is the file, and it is asserted by name.


def _human_readable_reports(tmp_path: Path) -> str:
    """Everything a human is ever shown about a dispatch failure.

    The daily log (log()'s destination) and hook-errors.log, which
    /remember:doctor tails under "Recent errors". Concatenated, because
    "somewhere a human reads" is the contract; _doctor_reports below pins the
    surfaced route specifically.
    """
    parts = []
    for log_file in tmp_path.rglob("memory-*.log"):
        parts.append(log_file.read_text(encoding="utf-8", errors="replace"))
    parts.append(_doctor_reports(tmp_path))
    return "\n".join(parts)


def _doctor_reports(tmp_path: Path) -> str:
    """Just hook-errors.log — the file /remember:doctor actually tails."""
    out = []
    for err_log in tmp_path.rglob("hook-errors.log"):
        out.append(err_log.read_text(encoding="utf-8", errors="replace"))
    return "\n".join(out)


@pytest.mark.skipif(
    sys.platform == "win32",
    reason="exit statuses and bash's own set -u diagnostic differ under Git Bash; "
    "the capture itself is POSIX-shaped and is exercised on the POSIX legs.",
)
class TestFailingHookReportsWhyAndWithWhatStatus:
    """#277 — the swallow that made #258 invisible."""

    def test_the_dying_hooks_own_diagnostic_survives(self, tmp_path):
        """The #258 fixture: `set -u` plus an unbound reference.

        Bash prints `<name>: unbound variable` and the hook dies on that line,
        above everything it was going to do. Before this change that sentence
        went to /dev/null and the user was left with a filename.

        NOT #258's literal `$(( ))` form, and the difference is worth naming:
        under bash 3.2 (macOS's /bin/bash, the dev platform) an arithmetic
        unbound reference prints the same diagnostic and then CONTINUES, exit
        0 — where bash 5 exits 127. A fixture that dies on one platform and
        not the other would pin nothing. A plain unbound expansion dies on
        both, which is the property under test: a hook that failed said why.
        """
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(
            event_dir,
            "50-dies.sh",
            '#!/bin/bash\nset -u\necho "$REMEMBER_COOLDOWN_MARKER"\necho unreachable\n',
        )

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        reports = _human_readable_reports(tmp_path)
        assert "unbound variable" in reports, (
            "bash named the fault exactly and no human-readable file has it:\n"
            + reports
        )
        assert "50-dies.sh" in reports, "the report must still name which hook"

    def test_the_exit_status_is_reported(self, tmp_path):
        """`rc=127` and `rc=1` are already different diagnoses, and the status
        is free — it was simply thrown away with the `||`."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(event_dir, "50-rc.sh", "#!/bin/bash\nexit 42\n")

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        reports = _human_readable_reports(tmp_path)
        assert "42" in reports, (
            "the hook's exit status is absent from every report:\n" + reports
        )

    def test_a_hook_that_says_nothing_is_reported_as_saying_nothing(self, tmp_path):
        """Three states, not two: said something / said nothing / could not be
        captured. A silent death must not read like a capture that failed."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(event_dir, "50-mute.sh", "#!/bin/bash\nexit 3\n")

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        reports = _human_readable_reports(tmp_path)
        assert "no stderr" in reports, (
            "a hook that printed nothing should say so, not look like a "
            "capture that did not happen:\n" + reports
        )

    def test_a_truncated_capture_says_it_truncated(self, tmp_path):
        """A bound that hides its own existence is another instance of the
        defect being fixed here. If lines are dropped, the report says so."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(
            event_dir,
            "50-chatty.sh",
            '#!/bin/bash\nfor i in $(seq 1 40); do echo "STDERRLINE-$i" >&2; done\nexit 1\n',
        )

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        reports = _human_readable_reports(tmp_path)
        assert "STDERRLINE-1" in reports, "the first lines are the diagnosis"
        assert "STDERRLINE-40" not in reports, (
            "40 lines of hook chatter reached the log unbounded — this fires "
            "on every tool call"
        )
        assert "more line" in reports, (
            "the capture was shortened and did not say so:\n" + reports
        )

    def test_the_report_is_one_line_per_failure(self, tmp_path):
        """log() is a line protocol and doctor tails 5 lines. A multi-line
        hook diagnostic must not turn one failure into five entries and push
        the other four off the report."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(
            event_dir,
            "50-multiline.sh",
            "#!/bin/bash\nprintf 'first\\nsecond\\nthird\\n' >&2\nexit 1\n",
        )

        _run_dispatch(tmp_path, hooks_dir)

        failure_lines = [
            line for line in _doctor_reports(tmp_path).splitlines()
            if "50-multiline.sh" in line
        ]
        assert len(failure_lines) == 1, (
            f"one failure produced {len(failure_lines)} report lines: {failure_lines}"
        )
        assert "second" in failure_lines[0] and "third" in failure_lines[0]

    def test_hook_stderr_never_reaches_the_calling_stream(self, tmp_path):
        """Why the `2>/dev/null` was there at all, and it stays true.

        dispatch runs inside PostToolUse/UserPromptSubmit/SessionStart hooks;
        nothing a third-party hook writes may become output of the process the
        agent is reading. Capturing it must not un-do that.
        """
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(
            event_dir,
            "50-loud.sh",
            "#!/bin/bash\necho MARKER-LEAKED-TO-CALLER >&2\nexit 1\n",
        )

        result = _run_dispatch(tmp_path, hooks_dir)

        assert "MARKER-LEAKED-TO-CALLER" not in result.stderr, (
            "a hook's stderr reached the caller's own stderr"
        )
        assert "MARKER-LEAKED-TO-CALLER" not in result.stdout
        assert "MARKER-LEAKED-TO-CALLER" in _human_readable_reports(tmp_path)

    def test_a_hook_that_succeeds_stays_silent(self, tmp_path):
        """Noise on the success path is what `2>/dev/null` was really buying.
        A hook that chatters and exits 0 is not an event, and this runs on
        every tool call."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(
            event_dir,
            "50-noisy-ok.sh",
            "#!/bin/bash\necho MARKER-ROUTINE-NOISE >&2\nexit 0\n",
        )

        _run_dispatch(tmp_path, hooks_dir)

        reports = _human_readable_reports(tmp_path)
        assert "MARKER-ROUTINE-NOISE" not in reports, (
            "a successful hook's stderr was logged — on every tool call"
        )

    def test_a_failing_hook_does_not_abort_a_caller_running_set_e(self, tmp_path):
        """save-session.sh and run-consolidation.sh both `set -e` around their
        dispatch calls. The old `|| log` made the failure non-fatal by
        accident of syntax; capturing the status must keep that property, or a
        third-party hook gains the power to stop a save."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        marker = tmp_path / "second-ran.txt"
        _write_hook(event_dir, "10-fails.sh", "#!/bin/bash\necho boom >&2\nexit 9\n")
        _write_hook(event_dir, "20-after.sh", f'#!/bin/bash\ntouch "{marker}"\n')

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, (
            f"a failing hook aborted the caller: rc={result.returncode} "
            f"stderr={result.stderr}"
        )
        assert marker.exists(), "dispatch must continue to the next hook"

    def test_stderr_that_cannot_be_captured_is_reported_as_uncaptured(self, tmp_path):
        """The third state. If the capture file cannot be created, the report
        must say the reason is missing rather than imply the hook was mute —
        that distinction is the whole point of this issue."""
        hooks_dir = tmp_path / "hooks.d"
        event_dir = hooks_dir / "test_event"
        event_dir.mkdir(parents=True)
        _write_hook(event_dir, "50-dies.sh", "#!/bin/bash\necho why >&2\nexit 1\n")

        # A regular FILE where the capture directory must be: creating the
        # capture file underneath it is impossible, and no mkdir can fix it.
        # Written by hand rather than through _make_dispatch_env, which would
        # build the project tree a second time and collide with _run_dispatch.
        remember_dir = tmp_path / "proj" / ".remember"
        remember_dir.mkdir(parents=True, exist_ok=True)
        (remember_dir / "tmp").write_text("not a directory", encoding="utf-8")

        result = _run_dispatch(tmp_path, hooks_dir)

        assert result.returncode == 0, f"dispatch failed: {result.stderr}"
        reports = _human_readable_reports(tmp_path)
        assert "50-dies.sh" in reports, "the failure must still be reported"
        assert "not captured" in reports, (
            "an uncapturable stderr must say so, not read as silence:\n" + reports
        )


# ── config() reads the merged config in one pass (#232) ──────────────────────
#
# config() used to spend one `jq` process per key. #230 measured PostToolUse at
# 20 external spawns per tool call and named these reads as the largest
# remaining block: three at log.sh source time (.timezone, .model,
# .reject_pattern) plus two in the hook itself, all against the SAME merged
# file. #232 collapses them into one read.
#
# Collapsing reads means reading keys before knowing they are wanted, and that
# moves two things that are not the spawn count. Both are pinned here, because
# the spawn count is the cheap half of this change and the semantics are the
# half that can hurt: PostToolUse is the write path, and a config that reads as
# "all defaults" there is a hook that quietly stops capturing.


def _run_config_calls(tmp_path, bundled: str, project: str | None, calls: str,
                      env_extra: dict | None = None):
    """Source log.sh against a hand-written pair of config layers and run
    arbitrary shell after it. Returns the CompletedProcess so a test can look
    at stdout and stderr separately — the difference between "the default,
    reported" and "the default, silently" is entirely in stderr."""
    project_dir = tmp_path / "proj"
    pipeline_dir = tmp_path / "plugin"
    home = tmp_path / "home"
    for d in (project_dir, pipeline_dir, home):
        d.mkdir(parents=True, exist_ok=True)
    (pipeline_dir / "config.json").write_text(bundled, encoding="utf-8")
    if project is not None:
        remember = project_dir / ".remember"
        remember.mkdir(parents=True, exist_ok=True)
        (remember / "config.json").write_text(project, encoding="utf-8")
    script = f'''
export PROJECT_DIR="{_bash_path(project_dir)}"
export PIPELINE_DIR="{_bash_path(pipeline_dir)}"
export HOME="{_bash_path(home)}"
source "{_bash_path(LOG_SH)}"
{calls}
'''
    env = {**os.environ, "HOME": _bash_path(home)}
    for stale in ("REMEMBER_DIR", "_LIB_MEMORY_DIR_LOADED", "REMEMBER_TZ",
                  "REMEMBER_MODEL", "REMEMBER_REJECT_PATTERN"):
        env.pop(stale, None)
    if env_extra:
        env.update(env_extra)
    return subprocess.run([_BASH, "-c", script], env=env,
                          capture_output=True, text=True, timeout=60)


# A config.json cut off mid-object -- what a crash during a write leaves.
_TRUNCATED_CONFIG = json.dumps({"model": "sonnet"})[:-1] + ","


def _apple_jq_shim(tmp_path) -> Path:
    """A `jq` in front of the real one that exits 0 on a parse error (#1162).

    That is what macOS 15's own /usr/bin/jq (jq-1.6-159-apple) does when the
    file it was handed does not parse: "jq: parse error: ..." on stderr,
    nothing on stdout, exit 0. Every other error -- including a parse error
    met through `input`/`inputs`, which jq reports as "jq: error (at ...)" --
    keeps the real exit code, as it does on Apple's build. Skips where there
    is no jq at all; test_jq_free_config.py covers that machine.
    """
    real = shutil.which("jq")
    if not real:
        pytest.skip("no jq on PATH")
    shim_dir = tmp_path / "applejq-shim"
    shim_dir.mkdir()
    # newline="": a CRLF shebang is a broken interpreter under Git Bash
    # (tests/spawn_counting.py records the #669 observation). Stderr is
    # captured per call into a variable, never a shared file: several jq
    # calls in one hook chain must not read each other's errors.
    with open(shim_dir / "jq", "w", encoding="utf-8", newline="") as f:
        f.write(
            "#!/bin/bash\n"
            "exec 3>&1\n"
            f'err=$("{Path(real).as_posix()}" "$@" 2>&1 >&3)\n'
            "rc=$?\n"
            "exec 3>&-\n"
            '[ -n "$err" ] && echo "$err" >&2\n'
            'if grep -q "^jq: parse error" <<< "$err"; then exit 0; fi\n'
            "exit $rc\n"
        )
    os.chmod(shim_dir / "jq", 0o755)
    return shim_dir


class TestConfigIsReadInOnePass:

    def test_the_whole_config_is_read_with_one_jq(self, tmp_path):
        """The assertion this change exists for.

        log.sh asks three questions of the merged config while being sourced
        and callers ask more afterwards. Every one of them used to be its own
        `jq` process against the same unchanging file. Counted by execution
        via a PATH shim, for the reason #227 gives: wall clock is what differs
        between platforms, spawn count is what causes it.
        """
        if not shutil.which("jq"):
            pytest.skip("no jq on PATH — the jq-free path is covered by "
                        "test_jq_free_config.py")
        spawn_log = tmp_path / "spawns.log"
        shims = make_shim_dir(tmp_path, spawn_log)
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet", "timezone": "UTC",
                                "cooldowns": {"save_seconds": 45},
                                "thresholds": {"delta_lines_trigger": 7}}),
            project=None,
            calls=(
                "config '.cooldowns.save_seconds' 120 > /dev/null\n"
                "config '.thresholds.delta_lines_trigger' 50 > /dev/null\n"
                "config '.time_format' 24h > /dev/null\n"
            ),
            env_extra={"SPAWN_LOG": str(spawn_log),
                       "PATH": f"{shims}{os.pathsep}{os.environ['PATH']}"},
        )
        assert result.returncode == 0, result.stderr
        # Only reads of the MERGED config. lib-memory-dir.sh's pass-1
        # `.data_dir` read is against the bundled layer and happens before the
        # merged file exists at all — a different file, not a duplicate read.
        reads = [line for line in spawn_counting.spawns(spawn_log)
                 if line.startswith("jq ") and " -s " not in line
                 and "remember-config-" in line]
        assert len(reads) <= 1, (
            f"{len(reads)} separate jq reads of the merged config, one per "
            f"key, against a file that does not change between them:\n  "
            + "\n  ".join(reads)
        )

    def test_a_config_that_does_not_parse_is_reported(self, tmp_path):
        """A malformed config must not read as a tidy set of defaults.

        The merge falls back to copying the bundled layer when it cannot
        combine the layers, so the way a caller actually ends up holding an
        unparseable merged config is a bundled layer that is itself broken.
        In that state every config() call returns its built-in default — the
        cooldown, the delta threshold, the model — and before this change it
        did so without a word anywhere. That is a silent degraded read in the
        hook that decides whether memory gets captured.

        Defaults are still the right ANSWER; being quiet about them is not.
        """
        result = _run_config_calls(
            tmp_path,
            bundled='{"model": "sonnet",',      # truncated on purpose
            project=None,
            calls="config '.model' 'haiku'\n",
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "haiku", (
            "an unreadable config must still yield the caller's default — "
            "reporting the problem must not turn into failing the read"
        )
        assert result.stderr.strip(), (
            "an unreadable config.json produced no diagnostic at all: every "
            "config() call silently became its hardcoded default"
        )

    # #1162: the test above failed on stock macOS, and it was never bash.
    # macOS 15 ships its own /usr/bin/jq (jq-1.6-159-apple), and that jq
    # exits 0 when the FILE it was handed does not parse: it prints
    # "jq: parse error: ..." to stderr, emits nothing, and reports success.
    # _config_load trusted the exit code, so a broken config.json flattened
    # to an empty table and read as a tidy set of defaults -- the exact
    # silence the test above exists to forbid. It looked like a bash 3.2
    # difference only because PATH=/usr/bin:/bin swaps in BOTH /bin/bash
    # and /usr/bin/jq; with Homebrew jq first, /bin/bash 3.2 passes, and
    # with Apple's jq first, bash 5 fails.
    #
    # Two kinds of test, because neither alone is enough. The shim runs
    # everywhere a jq exists (CI's legs all have one, none of them Apple's)
    # and models the one behaviour that matters; the real one runs only where
    # Apple's jq actually is, so the model is checked against what it models.

    def test_a_jq_that_exits_0_on_a_parse_error_still_reports_it(self, tmp_path):
        """The broken config is reported even by a jq that says "success"."""
        shim_dir = _apple_jq_shim(tmp_path)
        bad = tmp_path / "bad.json"
        bad.write_text(_TRUNCATED_CONFIG, encoding="utf-8")
        # Positive control: the shim really does behave like Apple's jq. If
        # it did not, the assertions below would pass for the wrong reason.
        probe = subprocess.run(
            [_BASH, _bash_path(shim_dir / "jq"), ".", _bash_path(bad)],
            capture_output=True, text=True, timeout=60, check=False)
        assert probe.returncode == 0 and "parse error" in probe.stderr, (
            "the shim no longer models Apple's jq (exit 0 on a parse error): "
            f"rc={probe.returncode} stderr={probe.stderr!r}")
        result = _run_config_calls(
            tmp_path,
            bundled=_TRUNCATED_CONFIG,
            project=None,
            calls="config '.model' 'haiku'\n",
            env_extra={"PATH": str(shim_dir) + os.pathsep + os.environ["PATH"]},
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "haiku"
        assert "could not read" in result.stderr, (
            "a jq that exits 0 on a parse error turned a broken config.json "
            f"into silent defaults again (#1162): stderr={result.stderr!r}")

    def test_a_jq_that_exits_0_on_a_parse_error_still_reads_a_good_config(self, tmp_path):
        """Must-fire's partner: a valid config still reads, and says nothing."""
        shim_dir = _apple_jq_shim(tmp_path)
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet",
                                "cooldowns": {"save_seconds": 45}}),
            project=None,
            calls="config '.model' 'haiku'\nconfig '.cooldowns.save_seconds' 120\n",
            env_extra={"PATH": str(shim_dir) + os.pathsep + os.environ["PATH"]},
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.split() == ["sonnet", "45"]
        assert result.stderr.strip() == "", result.stderr

    @pytest.mark.parametrize("bundled, calls, out, reported", [
        (_TRUNCATED_CONFIG, "config '.model' 'haiku'\n", ["haiku"], True),
        (json.dumps({"model": "sonnet", "cooldowns": {"save_seconds": 45}}),
         "config '.model' 'haiku'\nconfig '.cooldowns.save_seconds' 120\n",
         ["sonnet", "45"], False),
    ], ids=["broken-is-reported", "valid-reads-quietly"])
    def test_macos_own_jq(self, tmp_path, bundled, calls, out, reported):
        """The same two cases against the real /usr/bin/jq macOS ships."""
        apple = Path("/usr/bin/jq")
        if not apple.is_file():
            pytest.skip("no /usr/bin/jq here (not macOS 15+)")
        version = subprocess.run([str(apple), "--version"], capture_output=True,
                                 text=True, timeout=30, check=False).stdout
        if "apple" not in version:
            pytest.skip(f"/usr/bin/jq is not Apple's build: {version.strip()!r}")
        front = tmp_path / "applejq"
        front.mkdir()
        (front / "jq").symlink_to(apple)
        result = _run_config_calls(
            tmp_path, bundled=bundled, project=None, calls=calls,
            env_extra={"PATH": str(front) + os.pathsep + os.environ["PATH"]},
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.split() == out
        if reported:
            assert "could not read" in result.stderr, result.stderr
        else:
            assert result.stderr.strip() == "", result.stderr

    @pytest.mark.parametrize("which_jq", ["real", "apple-shim"])
    @pytest.mark.parametrize("broken", [True, False], ids=["broken-is-warned", "valid-wins-quietly"])
    def test_a_broken_user_config_is_reported_end_to_end(self, tmp_path, which_jq, broken):
        """The flow a user actually hits (#1162 review): a typo in the
        user-global .remember/config.json under HOME. The jq layer merge
        fails, falls back to the bundled config, and log.sh then reads a
        perfectly valid bundled file -- so nothing downstream can see the
        problem. The merge fallback itself must say so, naming the file. On
        any jq, not just Apple's. Positive control: a valid user config wins
        over the bundled value, quietly."""
        if not shutil.which("jq"):
            pytest.skip("no jq on PATH -- the jq-free merge warns on its own (#815)")
        env_extra = {}
        if which_jq == "apple-shim":
            shim_dir = _apple_jq_shim(tmp_path)
            env_extra["PATH"] = str(shim_dir) + os.pathsep + os.environ["PATH"]
        user = tmp_path / "home" / ".remember"
        user.mkdir(parents=True)
        good = json.dumps({"model": "opus"})
        text = _TRUNCATED_CONFIG.replace("sonnet", "opus") if broken else good
        (user / "config.json").write_text(text, encoding="utf-8")
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet"}),
            project=None,
            calls="config '.model' 'haiku'\n",
            env_extra=env_extra,
        )
        assert result.returncode == 0, result.stderr
        if broken:
            assert result.stdout.strip() == "sonnet"
            assert ".remember/config.json" in result.stderr, (
                "a broken user config was ignored without a word, so its "
                f"settings silently never applied: stderr={result.stderr!r}")
        else:
            assert result.stdout.strip() == "opus"
            assert result.stderr.strip() == "", result.stderr

    @pytest.mark.parametrize("which_jq", ["real", "apple-shim"])
    def test_a_broken_project_layer_does_not_cost_the_valid_user_layer(self, tmp_path, which_jq):
        """#1168: the project config.json (trusted: external storage, so it is
        merged as is) has a trailing comma, the user-global one is valid. The jq merge fails as a whole, and the fallback used to
        copy the bundled config over everything, so the user's valid setting
        was lost with the broken file's. Only the layer that does not parse is
        left out (as the jq-free merge does), and the warning names only it."""
        if not shutil.which("jq"):
            pytest.skip("no jq on PATH -- the jq-free merge drops one layer on its own")
        env_extra = {}
        if which_jq == "apple-shim":
            shim_dir = _apple_jq_shim(tmp_path)
            env_extra["PATH"] = str(shim_dir) + os.pathsep + os.environ["PATH"]
        user = tmp_path / "home" / ".remember"
        user.mkdir(parents=True)
        ext = tmp_path / "ext"
        ext.mkdir()
        (ext / "config.json").write_text(_TRUNCATED_CONFIG, encoding="utf-8")
        (user / "config.json").write_text(
            json.dumps({"model": "opus", "data_dir": _bash_path(ext)}), encoding="utf-8")
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet", "other": "kept"}),
            project=None,
            calls="config '.model' 'haiku'\nconfig '.other' 'none'\n",
            env_extra=env_extra,
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.split() == ["opus", "kept"], (
            f"the valid user layer was lost with the broken project one: {result.stdout!r}")
        assert "ext/config.json" in result.stderr, result.stderr
        assert "home/.remember/config.json" not in result.stderr, result.stderr

    @pytest.mark.parametrize("which_jq", ["real", "apple-shim"])
    def test_a_non_object_project_layer_does_not_cost_the_valid_user_layer(self, tmp_path, which_jq):
        """#1168: the project config.json holds `[]`, which is valid JSON but
        not an object, so the reduce fails as a whole, and the user-global
        config is valid. The fallback used to copy the bundled config over
        everything. Only the project layer is left out, and the warning names
        only it."""
        if not shutil.which("jq"):
            pytest.skip("no jq on PATH -- the jq-free merge drops one layer on its own")
        env_extra = {}
        if which_jq == "apple-shim":
            shim_dir = _apple_jq_shim(tmp_path)
            env_extra["PATH"] = str(shim_dir) + os.pathsep + os.environ["PATH"]
        user = tmp_path / "home" / ".remember"
        user.mkdir(parents=True)
        ext = tmp_path / "ext"
        ext.mkdir()
        (ext / "config.json").write_text("[]", encoding="utf-8")
        (user / "config.json").write_text(
            json.dumps({"model": "opus", "data_dir": _bash_path(ext)}), encoding="utf-8")
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet", "other": "kept"}),
            project=None,
            calls="config '.model' 'haiku'\nconfig '.other' 'none'\n",
            env_extra=env_extra,
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.split() == ["opus", "kept"], (
            f"the valid user layer was lost with the non-object project one: {result.stdout!r}")
        assert "ext/config.json" in result.stderr, result.stderr
        assert "home/.remember/config.json" not in result.stderr, result.stderr

    @pytest.mark.parametrize("empty", [True, False], ids=["empty-is-reported", "valid-loads"])
    def test_an_empty_merged_config_is_reported(self, tmp_path, empty):
        """A 0-byte merged config used to load as "no keys", silently, and
        that empty result was cached. It is not a JSON document, so it takes
        the same "could not read" path a broken one does. Control: a valid
        file swapped in the same way still loads, quietly."""
        cfg = tmp_path / "swapped.json"
        cfg.write_text("" if empty else json.dumps({"model": "opus"}), encoding="utf-8")
        swap = "REMEMBER_CONFIG=" + shlex.quote(_bash_path(cfg))
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet"}),
            project=None,
            calls=swap + "\n_config_load\nconfig '.model' 'haiku'\n",
        )
        assert result.returncode == 0, result.stderr
        if empty:
            assert result.stdout.strip() == "haiku"
            assert "could not read" in result.stderr, result.stderr
        else:
            assert result.stdout.strip() == "opus"
            assert result.stderr.strip() == "", result.stderr

    def test_an_absent_key_is_not_reported_as_a_failed_read(self, tmp_path):
        """The other half, and the reason the first half is not just `set -x`.

        "the file says nothing about this key" and "the file could not be
        read" must not collapse into the same observable. They produce the
        same VALUE — the caller's default — so the only thing separating them
        is that one of them is reported and the other is not.
        """
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet"}),
            project=None,
            calls="config '.cooldowns.save_seconds' 120\n",
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "120"
        assert result.stderr.strip() == "", (
            "a key that is simply absent was reported as a problem — a "
            "warning that fires on ordinary configs is a warning nobody "
            f"reads: {result.stderr!r}"
        )

    def test_a_boolean_false_survives_the_one_pass_read(self, tmp_path):
        """#159, restated against the new reader.

        `features.ndc_compression: false` must come back as "false", not as
        its default. Every one-pass flattening scheme has a natural way to
        lose exactly this value (drop falsy, drop empty, drop null all look
        alike from a distance), and this repo has already shipped that bug
        once.
        """
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"features": {"ndc_compression": False},
                                "git_backup": {"gpg_sign": False}}),
            project=None,
            calls=("config '.features.ndc_compression' true\n"
                   "config '.git_backup.gpg_sign' true\n"),
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.split() == ["false", "false"], result.stdout

    def test_a_per_project_override_still_wins(self, tmp_path):
        """The one-pass read is of the MERGED config, not of one layer."""
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"cooldowns": {"save_seconds": 99}}),
            project=json.dumps({"cooldowns": {"save_seconds": 999}}),
            calls="config '.cooldowns.save_seconds' 120\n",
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "999"

    def test_the_oauth_token_is_not_left_lying_in_a_shell_variable(self, tmp_path):
        """#230 refused to cache the merged config because it can carry
        `haiku.oauth_token`, a live credential — which is why lib-memory-dir.sh
        creates that file 0600, with an unpredictable mktemp name, one per
        invocation, under an EXIT trap (#429). Reading every key
        up front is the same trade taken through a different door: the token
        would sit in a shell variable in every process that sources log.sh,
        for as long as it lives, in a hook that also runs other people's
        scripts via dispatch().

        Nothing needs it there. pipeline/haiku.py reads the token from the
        merged file in Python; no config() caller asks for `.haiku.*` at all.
        So it stays out of the bulk read, and this pins that.
        """
        token = "sk-ant-oat01-NOT-A-REAL-TOKEN-0123456789"
        dump = tmp_path / "shell-vars.txt"
        # The token is never written into the script itself — bash publishes
        # the whole -c string as BASH_EXECUTION_STRING, so a grep spelled out
        # here would find its own argument and pass for the wrong reason.
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"model": "sonnet",
                                "haiku": {"oauth_token": token}}),
            project=None,
            calls=("config '.model' haiku\n"
                   f'( set -o posix; set ) > "{_bash_path(dump)}"\n'),
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "sonnet"
        assert token not in dump.read_text(encoding="utf-8", errors="replace"), (
            "the OAuth token was read into a shell variable by a config() "
            "call that did not ask for it"
        )

    def test_the_token_is_still_readable_when_it_is_actually_asked_for(self, tmp_path):
        """Keeping it out of the bulk read must not make it unreadable — that
        would be the same silent-degraded-read defect wearing a security
        rationale."""
        token = "sk-ant-oat01-NOT-A-REAL-TOKEN-0123456789"
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"haiku": {"oauth_token": token}}),
            project=None,
            calls="config '.haiku.oauth_token' ''\n",
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == token


class TestConfigRefusesRatherThanGuesses:
    """A flattened table maps `a.b` onto a shell variable name, and there are
    config shapes where that mapping would answer the wrong question with a
    straight face. The reader refuses those and reads them one key at a time
    instead — which is the pre-#232 path, so the answers stay right.

    These are not hypothetical shapes: they are the three ways the mapping can
    lose. Each is asserted by the VALUE it must still return, not by which path
    produced it, so they hold whichever way a future rewrite goes.
    """

    def test_two_keys_that_flatten_to_the_same_name_do_not_shadow_each_other(self, tmp_path):
        """`{"a": {"b": 1}, "a_b": 2}` — both become `a_b` under any
        dot-to-underscore mapping. One of them would silently return the
        other's value."""
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"a": {"b": 1}, "a_b": 2}),
            project=None,
            calls=("config '.a.b' 0\n"
                   "config '.a_b' 0\n"),
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.split() == ["1", "2"], result.stdout

    def test_a_value_containing_a_newline_is_not_truncated(self, tmp_path):
        """reject_pattern is a user-supplied regex. A line-based table would
        keep everything up to the first newline and drop the rest — a gate
        that silently matches less than it was told to."""
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"reject_pattern": "one\ntwo"}),
            project=None,
            calls="config '.reject_pattern' ''\n",
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout == "one\ntwo\n", repr(result.stdout)

    def test_a_refused_shape_is_not_reported_as_a_broken_config(self, tmp_path):
        """The other side of test_a_config_that_does_not_parse_is_reported.

        Declining to flatten a perfectly valid config is a fast-path decision,
        not a fault, and it happens on every single hook invocation for as long
        as the config keeps that shape. A warning there would fire hundreds of
        times a session on a file with nothing wrong with it, and would teach
        people to ignore the one that means something.
        """
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"a": {"b": 1}, "a_b": 2}),
            project=None,
            calls="config '.a.b' 0\n",
        )
        assert result.returncode == 0
        assert result.stderr.strip() == "", result.stderr

    def test_a_key_under_an_array_does_not_break_the_read(self, tmp_path):
        """config() has no syntax for indexing an array, so paths through one
        are skipped — but their presence must not cost the file its fast path
        or its neighbours their values."""
        result = _run_config_calls(
            tmp_path,
            bundled=json.dumps({"notes": ["a", "b"], "model": "sonnet"}),
            project=None,
            calls="config '.model' haiku\n",
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "sonnet"


def _make_fake_date_shim(fake_dir, date_queue_lines, time_queue_lines):
    """A `date` on PATH that pops canned answers off two queues, one per
    format string, and records every call it saw.

    #705's fix must recompute MEMORY_LOG_DATE only when a real day rollover
    is detected, using the same forkless builtin path as everything else on
    this hot path -- so the test forces the fork path with
    REMEMBER_NO_PRINTF_T=1 and puts this shim in front of PATH to control
    what "now" answers on each call, one canned value at a time.
    """
    fake_dir.mkdir(parents=True, exist_ok=True)
    (fake_dir / "date-queue").write_text("\n".join(date_queue_lines) + "\n")
    (fake_dir / "time-queue").write_text("\n".join(time_queue_lines) + "\n")
    (fake_dir / "date-calls.log").write_text("")
    fake_date = fake_dir / "date"
    fake_date.write_text(
        '#!/bin/bash\n'
        'here="$(cd "$(dirname "$0")" && pwd)"\n'
        'echo "$1" >> "$here/date-calls.log"\n'
        'case "$1" in\n'
        '  +%Y-%m-%d) f="$here/date-queue" ;;\n'
        '  +%H:%M:%S) f="$here/time-queue" ;;\n'
        '  *) f="" ;;\n'
        'esac\n'
        'if [ -z "$f" ]; then\n'
        '  exec /usr/bin/env -S date "$@"\n'
        'fi\n'
        'line=$(head -n1 "$f")\n'
        'tail -n +2 "$f" > "$f.tmp" && mv "$f.tmp" "$f"\n'
        'echo "$line"\n'
    )
    fake_date.chmod(0o755)
    # #488 (tests/test_session_end_log_names_488.py): Path.chmod(0o755) run
    # by a native Windows Python only ever toggles the read-only attribute --
    # there is no POSIX execute bit on that platform for it to set, so a shim
    # this process creates may carry none of whatever MSYS2's own exec()/
    # PATH-search checks for, and Git Bash falls through to the REAL `date`
    # on PATH instead of this one. Best-effort second attempt: ask bash
    # itself (already resolved as `_BASH`, real Git Bash on Windows) to
    # chmod the file, which goes through MSYS2's own permission layer
    # instead of Windows Python's. Deliberately best-effort (`check=False`)
    # -- `_assert_date_shim_took_or_skip` below is the second line of
    # defence if this ALSO does not make MSYS treat the file as executable.
    if os.name == "nt" and _BASH is not None:
        subprocess.run(
            [_BASH, "-c", f"chmod +x {shlex.quote(_bash_path(fake_date))}"],
            capture_output=True, timeout=10, check=False,
        )
    return fake_date


def _assert_date_shim_took_or_skip(fake_dir) -> None:
    """Detect whether `_make_fake_date_shim`'s `date` on PATH actually
    intercepted log.sh's `date` calls, and skip the calling test with a
    specific, stated reason if it did not -- rather than asserting a false
    failure against #705's own fix. The shim appends to `date-calls.log` on
    EVERY invocation it receives, real-format or not, so an empty log after
    the subprocess has run means Git Bash resolved the real `date` on PATH
    instead of this one (the #488 class), never that the shim ran and saw
    no calls -- log.sh always calls `date` at least once to build
    MEMORY_LOG_DATE.
    """
    calls_log = fake_dir / "date-calls.log"
    if calls_log.is_file() and calls_log.read_text().strip():
        return
    if os.name != "nt":
        # The #488 class this guards against is specific to a native
        # Windows Python's Path.chmod(0o755) not reliably reaching MSYS2's
        # own executable check -- on POSIX, chmod actually sets the bit and
        # the shim is expected to take every time. Skipping here too would
        # convert a genuine "log.sh/session-start-hook.sh stopped calling
        # date" regression into a silent SKIP with a Windows-flavoured
        # excuse that is simply false on this platform. Returning without
        # skipping lets the caller's own assertions fail loudly instead.
        return
    pytest.skip(
        "the date PATH shim (_make_fake_date_shim) did not intercept "
        "log.sh's `date` calls on this platform -- date-calls.log stayed "
        "empty, consistent with the real `date` binary answering instead "
        "(#488's own class: a chmod'd-by-native-Windows-Python shim is not "
        "always treated as executable by Git Bash/MSYS2's PATH search). "
        "#705's own fix is not what this pins and is unaffected either way."
    )


def test_a_process_alive_across_midnight_files_the_write_under_the_new_day(tmp_path):
    """#705: MEMORY_LOG_DATE was computed once at source time and never
    revisited. A process that sources log.sh before midnight and then calls
    log() after midnight must file that write under the NEW day, not
    whatever day it was when the file was sourced.

    The bar: would this test still pass if the code did nothing? No -- before
    the fix, FILE2 below equals FILE1 (both "2026-01-01"), because nothing
    ever looks at the clock again after source time.
    """
    project = _make_project(tmp_path, None)
    fake_dir = tmp_path / "fakebin"
    _make_fake_date_shim(
        fake_dir,
        date_queue_lines=["2026-01-01", "2026-01-02"],
        time_queue_lines=["23:59:00", "23:59:30", "00:05:00"],
    )
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    export REMEMBER_NO_PRINTF_T=1
    export PATH="{_bash_path(fake_dir)}:$PATH"
    source "{_bash_path(LOG_SH)}"
    log component "before midnight"
    echo "FILE1=$MEMORY_LOG_FILE"
    log component "after midnight"
    echo "FILE2=$MEMORY_LOG_FILE"
    """
    env = {**os.environ}
    result = subprocess.run([_BASH, "-c", script], env=env, capture_output=True, text=True)
    assert result.returncode == 0, f"log.sh failed: {result.stderr}"
    _assert_date_shim_took_or_skip(fake_dir)
    parsed = {}
    for line in result.stdout.strip().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            parsed[k] = v
    assert parsed["FILE1"].endswith("memory-2026-01-01.log"), parsed
    assert parsed["FILE2"].endswith("memory-2026-01-02.log"), (
        f"a log() call after midnight kept writing into yesterday's file: {parsed}"
    )


def test_log_does_not_refork_date_for_the_day_when_nothing_rolled_over(tmp_path):
    """Positive control for the test above: the recompute path must fire
    ONLY on an actual day rollover, never on every log() call -- that would
    reintroduce the exact per-line fork #660/#665 removed. Without this
    control, a naive fix that always re-forks `date +%Y-%m-%d` in log()
    would also pass the midnight test above.
    """
    project = _make_project(tmp_path, None)
    fake_dir = tmp_path / "fakebin"
    _make_fake_date_shim(
        fake_dir,
        date_queue_lines=["2026-01-01"],
        time_queue_lines=["10:00:00", "10:00:05", "10:00:10"],
    )
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    export REMEMBER_NO_PRINTF_T=1
    export PATH="{_bash_path(fake_dir)}:$PATH"
    source "{_bash_path(LOG_SH)}"
    log component "one"
    log component "two"
    echo "FILE=$MEMORY_LOG_FILE"
    """
    env = {**os.environ}
    result = subprocess.run([_BASH, "-c", script], env=env, capture_output=True, text=True)
    assert result.returncode == 0, f"log.sh failed: {result.stderr}"
    _assert_date_shim_took_or_skip(fake_dir)
    file_line = next(l for l in result.stdout.strip().splitlines() if l.startswith("FILE="))
    assert file_line.endswith("memory-2026-01-01.log"), file_line
    calls = (fake_dir / "date-calls.log").read_text().splitlines()
    day_calls = [c for c in calls if c == "+%Y-%m-%d"]
    assert len(day_calls) == 1, (
        f"date was re-forked for the day component when no midnight crossing "
        f"happened -- exactly one call (at source time) is allowed: {calls}"
    )


def _bash_major_version(bash) -> int:
    """0 on any failure -- the caller treats 0 as "skip", never as "bash 0"."""
    if not bash:
        return 0
    result = subprocess.run(
        [bash, "-c", 'echo "${BASH_VERSINFO[0]:-0}"'],
        capture_output=True, text=True,
    )
    try:
        return int(result.stdout.strip())
    except ValueError:
        return 0


@pytest.mark.skipif(
    _bash_major_version(_BASH) < 5,
    reason="the EPOCHSECONDS-based long-gap check only exists on bash >= 5 -- "
    "log.sh's own comment says there is no forkless equivalent below it, so "
    "this class is genuinely untested there, not silently skipped",
)
def test_a_multi_day_idle_gap_recomputes_even_when_time_never_decreases(tmp_path):
    """Self-review finding on the #705 fix itself: the time-decrease check
    ALONE only catches a day change whose NEXT log() call happens to land at
    an EARLIER time-of-day than the one before it (the 23:58-consolidation
    case the issue names). An infrequently-logging process whose next call,
    after a multi-day idle gap, lands at a LATER time-of-day than its last
    call never trips that check -- the string never "goes backward" -- which
    would silently reintroduce #705 under a different timing.

    EPOCHSECONDS cannot be pinned by direct assignment (confirmed: it is a
    live bash builtin, the same trap this repo's own lib-clock.sh docs name
    for EPOCHREALTIME), so this drives the REAL comparison with a real, short
    sleep and `_REMEMBER_LOG_DAY_SECONDS_TEST` standing in for a real 86400s
    day -- REMEMBER_NO_PRINTF_T=1 still forces the `+%Y-%m-%d`/`+%H:%M:%S`
    fork path (shimmed, so the two calendar dates below are fully
    controlled), while $EPOCHSECONDS itself is untouched by that variable
    and ticks for real.

    #715: a 1-second simulated day and a 1.5s sleep raced ordinary shell
    startup jitter -- EPOCHSECONDS has 1-second wall-clock granularity, and
    `_REMEMBER_LOG_LAST_EPOCH` is captured at SOURCE time (log.sh, module
    load), before this script's first `log()` call ("call one") ever runs.
    On a loaded CI runner, sourcing log.sh plus setting up the fake `date`
    shim can itself span a real 1-second tick, so the idle-gap check could
    already read `>= 1` on call one -- a day early, before the deliberate
    sleep below ever executes -- which is exactly the flake CI hit (FILE1
    one day ahead, FILE2 with an empty date component because the shim's
    second queued date was consumed early, on call one, leaving nothing
    queued for call two). Widened to a 5s simulated day and an 8s sleep:
    comfortably above realistic source-to-first-call startup jitter (so
    call one does not roll over spuriously) and comfortably below the real
    elapsed gap the deliberate sleep produces (so call two reliably does).
    """
    project = _make_project(tmp_path, None)
    fake_dir = tmp_path / "fakebin"
    _make_fake_date_shim(
        fake_dir,
        date_queue_lines=["2026-01-01", "2026-01-02"],
        time_queue_lines=["10:00:00", "10:00:05", "10:00:10"],
    )
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    export REMEMBER_NO_PRINTF_T=1
    export _REMEMBER_LOG_DAY_SECONDS_TEST=5
    export PATH="{_bash_path(fake_dir)}:$PATH"
    source "{_bash_path(LOG_SH)}"
    log component "call one"
    echo "FILE1=$MEMORY_LOG_FILE"
    sleep 8
    log component "call two, later time-of-day, same string-compare direction"
    echo "FILE2=$MEMORY_LOG_FILE"
    """
    env = {**os.environ}
    result = subprocess.run([_BASH, "-c", script], env=env, capture_output=True, text=True)
    assert result.returncode == 0, f"log.sh failed: {result.stderr}"
    _assert_date_shim_took_or_skip(fake_dir)
    parsed = {}
    for line in result.stdout.strip().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            parsed[k] = v
    assert parsed["FILE1"].endswith("memory-2026-01-01.log"), parsed
    assert parsed["FILE2"].endswith("memory-2026-01-02.log"), (
        f"an idle-gap rollover where time-of-day never decreased was not "
        f"detected by the EPOCHSECONDS-based check: {parsed}"
    )


@pytest.mark.skipif(
    _bash_major_version(_BASH) < 5,
    reason="the EPOCHSECONDS-based long-gap check only exists on bash >= 5",
)
def test_the_idle_gap_check_does_not_fire_under_a_day_that_has_not_elapsed(tmp_path):
    """POSITIVE CONTROL for the test above, using the same shape of shim
    (only the day-length threshold changed) -- proving the previous test's
    pass is not just "the shim always advances the date regardless of the
    epoch check", the same way
    test_log_does_not_refork_date_for_the_day_when_nothing_rolled_over pairs
    with the plain midnight test above it. Its own real `sleep 1.5` below is
    intentionally UNCHANGED by #715's widening above -- at a 999999s
    threshold it is nowhere near either margin, so it was never part of the
    race that test's docstring describes.
    """
    project = _make_project(tmp_path, None)
    fake_dir = tmp_path / "fakebin"
    _make_fake_date_shim(
        fake_dir,
        date_queue_lines=["2026-01-01"],
        time_queue_lines=["10:00:00", "10:00:05", "10:00:10"],
    )
    script = f"""
    set -e
    export PROJECT_DIR="{_bash_path(project)}"
    export REMEMBER_NO_PRINTF_T=1
    export _REMEMBER_LOG_DAY_SECONDS_TEST=999999
    export PATH="{_bash_path(fake_dir)}:$PATH"
    source "{_bash_path(LOG_SH)}"
    log component "call one"
    sleep 1.5
    log component "call two"
    echo "FILE=$MEMORY_LOG_FILE"
    """
    env = {**os.environ}
    result = subprocess.run([_BASH, "-c", script], env=env, capture_output=True, text=True)
    assert result.returncode == 0, f"log.sh failed: {result.stderr}"
    _assert_date_shim_took_or_skip(fake_dir)
    file_line = next(l for l in result.stdout.strip().splitlines() if l.startswith("FILE="))
    assert file_line.endswith("memory-2026-01-01.log"), (
        f"the epoch-based check fired despite the configured day length "
        f"({999999}s) not having elapsed: {file_line}"
    )
