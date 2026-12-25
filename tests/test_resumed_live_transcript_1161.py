"""#1161: a resumed session's OWN live transcript is never "the previous session".

An SDK-driven client resumes session A as B, then as C: Claude Code keeps
appending to A.jsonl under each new id. At C's SessionStart the
previous-transcript lookup skipped only the file NAMED after C -- which does
not exist -- so the newest transcript, A.jsonl, the very file C is writing to
right now, was picked as the previous session. With A vouched (PostToolUse ran
under its own id once) and no save recorded under A (the saves were recorded
under B), recovery then force-saved a live transcript.

The fix: the lookup also passes over the transcript the SessionStart payload's
own transcript_path names, compared by file identity (bash `-ef`: same device
and inode), so a symlinked or differently spelled path to the same file still
counts.

Positive controls, one per negative assertion:
* same files, payload naming a transcript that does not exist: the newest
  transcript is still picked and still force-saved (the lookup is not simply
  skipping the newest file);
* the genuinely previous transcript (older, not live) IS picked and
  force-saved in the resumed fixture itself.

The end-to-end half runs the real bash hook and imports the fixtures of
tests/test_session_start_prev_session_270.py, so those two tests skip on win32
like that module does (per test, not module-wide). The lookup-only half runs
everywhere a bash is found, Git Bash on Windows included.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

from ._bash_runner import resolve_bash
from .test_previous_transcript_selection_898 import _lookup_script, _make, _norm
from .test_session_start_prev_session_270 import (
    CURRENT,
    OLDER,
    PREV,
    _await_record,
    _env,
    _plugin_root_with_stub_save,
    _run,
    _startup_project,
    _vouch,
)

BASH = resolve_bash()


# -- The lookup alone (the 898 harness, with the payload's transcript_path) ----


def _lookup(sessions: Path, current_id: str, own_path: str) -> tuple[str, str]:
    env = dict(os.environ, REMEMBER_TRANSCRIPT_PATH=own_path)
    result = subprocess.run(
        [BASH, "-s", "--", str(sessions), current_id],
        input=_lookup_script(),
        capture_output=True, text=True, timeout=60, check=False, env=env,
    )
    assert result.returncode == 0, result.stderr
    assert "command not found" not in result.stderr, result.stderr
    lines = dict(
        line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
    )
    return lines.get("PREV_JSONL", ""), lines.get("PREV_ID", "")


@pytest.mark.skipif(BASH is None, reason="no usable bash on this host (#432)")
def test_lookup_passes_over_the_live_transcript_named_by_the_payload(tmp_path):
    _make(tmp_path, {OLDER: 10, PREV: 20})
    live = tmp_path / f"{PREV}.jsonl"

    jsonl, sid = _lookup(tmp_path, CURRENT, str(live))

    assert sid == OLDER, f"picked {sid!r}: the resumed session's own live file"
    assert _norm(jsonl).endswith(f"/{OLDER}.jsonl")


@pytest.mark.skipif(BASH is None, reason="no usable bash on this host (#432)")
def test_lookup_control_a_payload_path_that_is_not_there_changes_nothing(tmp_path):
    """Positive control: same files, the payload names a transcript that does
    not exist (an ordinary startup) -- the newest file is still the previous
    session, so the test above is not passing because the newest is skipped."""
    _make(tmp_path, {OLDER: 10, PREV: 20})

    _jsonl, sid = _lookup(tmp_path, CURRENT, str(tmp_path / f"{CURRENT}.jsonl"))

    assert sid == PREV


NEWEST = "dddddddd-0000-4000-8000-000000000004"


@pytest.mark.skipif(BASH is None, reason="no usable bash on this host (#432)")
def test_lookup_without_an_id_skips_only_the_live_file(tmp_path):
    """No session_id in the payload, but transcript_path names the newest file:
    that file is ours, identified exactly, so the positional "newest is ours"
    guess must not ALSO pass over the next one (review of #1165)."""
    _make(tmp_path, {OLDER: 10, PREV: 20, NEWEST: 30})

    _jsonl, sid = _lookup(tmp_path, "", str(tmp_path / f"{NEWEST}.jsonl"))

    assert sid == PREV, f"skipped two transcripts, picked {sid!r}"


@pytest.mark.skipif(BASH is None, reason="no usable bash on this host (#432)")
def test_lookup_control_without_an_id_or_path_still_assumes_newest_is_ours(tmp_path):
    """Positive control: no id and no usable path -- today's positional guess
    is unchanged, the newest is passed over as ours."""
    _make(tmp_path, {OLDER: 10, PREV: 20, NEWEST: 30})

    _jsonl, sid = _lookup(tmp_path, "", "")

    assert sid == PREV
    _jsonl, sid = _lookup(tmp_path, "", str(tmp_path / "missing.jsonl"))
    assert sid == PREV


@pytest.mark.skipif(BASH is None, reason="no usable bash on this host (#432)")
@pytest.mark.skipif(sys.platform == "win32", reason="symlinks need privileges on Windows")
def test_lookup_matches_the_live_transcript_through_a_symlinked_path(tmp_path):
    """Resolved-path comparison: the payload spells the path through a
    symlinked directory, the lookup globs the real one -- still the same file."""
    real = tmp_path / "real"
    real.mkdir()
    _make(real, {OLDER: 10, PREV: 20})
    alias = tmp_path / "alias"
    alias.symlink_to(real, target_is_directory=True)

    _jsonl, sid = _lookup(real, CURRENT, str(alias / f"{PREV}.jsonl"))

    assert sid == OLDER


# -- End to end: the real SessionStart of a resumed session -------------------

posix_only = pytest.mark.skipif(
    sys.platform == "win32",
    reason="bash hook subprocess + POSIX semantics -- not portable to Windows runners",
)


def _payload(session_id: str, transcript: Path) -> str:
    return json.dumps({
        "session_id": session_id,
        "transcript_path": str(transcript),
        "hook_event_name": "SessionStart",
        "source": "resume",
        "cwd": "/does/not/matter",
    })


def _resumed_start(tmp_path, transcript_name: str) -> str:
    """OLDER (genuinely previous) and PREV (newest) both vouched and unsaved.
    CURRENT starts with transcript_path naming `transcript_name` in the
    sessions dir. Returns the argv recovery's stub save-session.sh recorded."""
    home, project, remember, session_dir = _startup_project(tmp_path)
    (remember / "tmp" / "last-save.json").write_text(json.dumps({"sessions": {}}))
    _vouch(remember, OLDER)
    _vouch(remember, PREV)
    record = tmp_path / "save-argv.txt"
    root = _plugin_root_with_stub_save(tmp_path, record)

    result = _run(
        _env(home, project, remember, plugin_root=root),
        _payload(CURRENT, session_dir / transcript_name),
        script=root / "scripts" / "session-start-hook.sh",
    )
    assert result.returncode == 0, repr(result.stderr[:400])
    return _await_record(record)


@posix_only
def test_a_resumed_session_does_not_force_save_its_own_live_transcript(tmp_path):
    saved = _resumed_start(tmp_path, f"{PREV}.jsonl")

    assert PREV not in saved, (
        f"recovery force-saved the transcript this session is writing to: {saved!r}"
    )
    # Positive control in the same run: the genuinely previous one IS rescued.
    assert OLDER in saved, f"the real previous session was not recovered: {saved!r}"


@posix_only
def test_control_an_ordinary_start_still_force_saves_the_newest(tmp_path):
    """Same fixture, the payload names CURRENT's own (not yet created) file:
    PREV is the previous session and recovery still force-saves it."""
    saved = _resumed_start(tmp_path, f"{CURRENT}.jsonl")

    assert PREV in saved, f"recovery no longer rescues the previous session: {saved!r}"
