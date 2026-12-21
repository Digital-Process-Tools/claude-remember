"""#1157 review: a hook-errors.log nobody can open must be visible in doctor.

The fix for #1157 makes every hook swallow a failed open of hook-errors.log
(stderr goes to /dev/null instead). Without this, a store whose log is broken
reads "No hook errors logged" in doctor's Recent errors section: the absence of
errors would be an absence of the ability to record them. Doctor is the one
place a quiet hook is allowed to be loud.
"""

from __future__ import annotations

import os
import sys
import pytest

sys.path.insert(0, os.path.dirname(__file__))
from test_doctor_oversized_store_348 import _project, _run

pytestmark = pytest.mark.skipif(
    sys.platform == "win32",
    reason="bash subprocess + POSIX semantics -- not portable to Windows runners",
)

FLAG = "not a writable regular file"


def _recent_errors(stdout: str) -> str:
    return stdout.split("-- Recent errors --", 1)[1].split(chr(10) + "-- ", 1)[0]


def test_a_log_that_is_a_directory_is_flagged(tmp_path):
    home, project, remember = _project(tmp_path)
    (remember / "logs" / "hook-errors.log").mkdir(parents=True)
    section = _recent_errors(_run(home, project, remember).stdout)
    assert FLAG in section, section
    assert "WARN" in section, section
    assert "No hook errors logged" not in section, section


def test_positive_control_a_healthy_log_is_not_flagged(tmp_path):
    home, project, remember = _project(tmp_path)
    (remember / "logs").mkdir(parents=True)
    (remember / "logs" / "hook-errors.log").write_text("", encoding="utf-8")
    section = _recent_errors(_run(home, project, remember).stdout)
    assert FLAG not in section, section
    assert "No hook errors logged" in section, section


needs_non_root = pytest.mark.skipif(
    hasattr(os, "geteuid") and os.geteuid() == 0,
    reason="root ignores the mode bits these cases depend on",
)
FOLDER_FLAG = "logs is not writable"


def _chmod_run(tmp_path, *, log_text, log_mode, dir_mode):
    home, project, remember = _project(tmp_path)
    logs = remember / "logs"
    logs.mkdir(parents=True)
    log = logs / "hook-errors.log"
    if log_text is not None:
        log.write_text(log_text, encoding="utf-8")
        os.chmod(log, log_mode)
    os.chmod(logs, dir_mode)
    try:
        return _recent_errors(_run(home, project, remember).stdout)
    finally:
        os.chmod(logs, 0o755)
        if log_text is not None:
            os.chmod(log, 0o644)


@needs_non_root
def test_a_writable_log_in_a_read_only_folder_is_not_flagged(tmp_path):
    """Appending needs write permission on the FILE, not on its folder."""
    section = _chmod_run(tmp_path, log_text="", log_mode=0o644, dir_mode=0o555)
    assert FOLDER_FLAG not in section, section
    assert FLAG not in section, section
    assert "No hook errors logged" in section, section


@needs_non_root
def test_an_unwritable_non_empty_log_is_flagged_and_still_shows_its_tail(tmp_path):
    section = _chmod_run(tmp_path, log_text="boom-1157-tail" + chr(10), log_mode=0o444, dir_mode=0o755)
    assert FLAG in section, section
    assert "boom-1157-tail" in section, section


@needs_non_root
def test_a_missing_log_in_a_read_only_folder_is_flagged(tmp_path):
    """Positive control for the folder branch: no log to append to, no way to create one."""
    section = _chmod_run(tmp_path, log_text=None, log_mode=0, dir_mode=0o555)
    assert FOLDER_FLAG in section, section
    assert "No hook errors logged" not in section, section


def test_positive_control_a_non_empty_healthy_log_still_shows_its_tail(tmp_path):
    home, project, remember = _project(tmp_path)
    (remember / "logs").mkdir(parents=True)
    (remember / "logs" / "hook-errors.log").write_text("boom-1157" + chr(10), encoding="utf-8")
    section = _recent_errors(_run(home, project, remember).stdout)
    assert "boom-1157" in section, section
    assert FLAG not in section, section
