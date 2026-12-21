"""#1159: a resumed session appends to its ORIGINAL transcript under a NEW id.

An SDK-driven client resumes a long session `<A>`: Claude Code keeps writing to
`<A>.jsonl` but stamps a new session id `<B>` on stdin. PostToolUse wrote its
capture-alive marker as `capture-alive.d/<B>` only, while the SessionStart
capture-gap check derives the previous session's id from the transcript FILENAME
(`<A>`), so `capture_was_seen "<A>"` failed for a healthy, fully-captured session
and the "not captured live" notice fired as a false alarm.

The fix is on the write side (builtin-only, no scan of the transcript at
SessionStart): PostToolUse also marks the transcript's own basename when it
differs from the stdin session id.

Positive controls: a transcript no PostToolUse serviced gets no marker (the
marker must not vouch for a session whose hooks did not run), and the ordinary
case (id == basename) writes exactly one marker.
"""

from __future__ import annotations

import json
import sys
import time
from pathlib import Path

import pytest

from tests.test_post_tool_fast_path_350 import (
    _env,
    _prime,
    _project,
    _reap,
    _run,
)

pytestmark = pytest.mark.skipif(
    sys.platform == "win32",
    reason="bash hook subprocess + POSIX semantics -- not portable to Windows runners",
)


def _stdin(session_id: str, transcript: Path) -> bytes:
    return json.dumps(
        {"session_id": session_id, "transcript_path": str(transcript)}
    ).encode("utf-8")


def _markers(remember: Path):
    d = remember / "tmp" / "capture-alive.d"
    return sorted(p.name for p in d.iterdir()) if d.is_dir() else []


def test_a_resumed_session_marks_the_transcript_basename_too(tmp_path):
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id="orig-A")
    env = _env(tmp_path, home, project)
    _prime(env)
    transcript = next((home / ".claude" / "projects").glob("*/orig-A.jsonl"))

    result = _run(env, stdin=_stdin("resumed-B", transcript))
    _reap(remember)

    assert result.returncode == 0, repr(result.stderr[:400])
    names = _markers(remember)
    assert "resumed-B" in names, "stdin-id marker lost: " + repr(names)  # control
    assert "orig-A" in names, (
        "no marker named for the transcript file the resumed session writes to; "
        "the capture-gap check reads that name as the previous session id and "
        "reports a healthy session as not captured. Present: " + repr(names)
    )


def test_an_ordinary_session_writes_exactly_one_marker(tmp_path):
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id="same-id")
    env = _env(tmp_path, home, project)
    _prime(env)
    transcript = next((home / ".claude" / "projects").glob("*/same-id.jsonl"))

    _run(env, stdin=_stdin("same-id", transcript))
    _reap(remember)

    assert _markers(remember) == ["same-id"]


def test_a_session_whose_hooks_never_ran_gets_no_marker(tmp_path):
    """The notice exists to catch silent capture failure: a sibling transcript
    in the same folder that no PostToolUse serviced must stay unmarked."""
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id="orig-A")
    session_dir = next((home / ".claude" / "projects").iterdir())
    (session_dir / "silent-C.jsonl").write_text("{}", encoding="utf-8")
    env = _env(tmp_path, home, project)
    _prime(env)
    transcript = session_dir / "orig-A.jsonl"

    _run(env, stdin=_stdin("resumed-B", transcript))
    _reap(remember)

    names = _markers(remember)
    assert "orig-A" in names  # control: the run did write markers
    assert "silent-C" not in names, repr(names)
