"""#1159: a resumed session appends to its ORIGINAL transcript under a NEW id.

An SDK-driven client resumes a long session `<A>`: Claude Code keeps writing to
`<A>.jsonl` but stamps a new session id `<B>` on stdin. PostToolUse wrote its
capture-alive marker as `capture-alive.d/<B>` only, while the SessionStart
capture-gap check derives the previous session's id from the transcript FILENAME
(`<A>`), so `capture_was_seen "<A>"` failed for a healthy, fully-captured session
and the "not captured live" notice fired as a false alarm.

The fix is on the write side (builtin-only, no scan of the transcript at
SessionStart): PostToolUse also records the transcript's own basename when it
differs from the stdin session id -- in its OWN directory,
`tmp/capture-alive-transcript.d`, NOT `capture-alive.d`. The #1046 recovery
guard reads `capture-alive.d` as "this store captured that id", and A's content
was already saved under B: a marker there would make a later session force-save
A again (a duplicate, or a snapshot of a transcript B is still appending to).
The notice accepts the new marker; recovery skips the force-save.

Positive controls throughout: a transcript no PostToolUse serviced gets no
marker and still gets the notice; an id vouched under its own name is still
force-saved.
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
from tests.test_session_start_prev_session_270 import (
    OLDER,
    PREV,
    TOOL_USE_LINE,
    _await_record,
    _notice,
    _payload,
    _plugin_root_with_stub_save,
    _startup_project,
    _vouch,
)
from tests.test_session_start_prev_session_270 import _env as _start_env
from tests.test_session_start_prev_session_270 import _run as _start_run

pytestmark = pytest.mark.skipif(
    sys.platform == "win32",
    reason="bash hook subprocess + POSIX semantics -- not portable to Windows runners",
)

CURRENT = "cccccccc-0000-4000-8000-000000000003"


def _stdin(session_id: str, transcript: Path) -> bytes:
    return json.dumps(
        {"session_id": session_id, "transcript_path": str(transcript)}
    ).encode("utf-8")


def _names(remember: Path, folder: str):
    d = remember / "tmp" / folder
    return sorted(p.name for p in d.iterdir()) if d.is_dir() else []


def _post_tool(tmp_path, transcript_id, stdin_id, *, move_to=None):
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id=transcript_id)
    env = _env(tmp_path, home, project)
    _prime(env)
    transcript = next((home / ".claude" / "projects").glob("*/" + transcript_id + ".jsonl"))
    if move_to is not None:
        move_to.parent.mkdir(parents=True, exist_ok=True)
        transcript = transcript.rename(move_to)
    result = _run(env, stdin=_stdin(stdin_id, transcript))
    _reap(remember)
    assert result.returncode == 0, repr(result.stderr[:400])
    return remember


def test_a_resumed_session_marks_the_transcript_basename_in_its_own_folder(tmp_path):
    remember = _post_tool(tmp_path, "orig-A", "resumed-B")

    assert _names(remember, "capture-alive.d") == ["resumed-B"], (
        "the stdin-id marker must be alone in capture-alive.d: the recovery "
        "guard reads that folder as 'this id was captured under its own name'"
    )
    assert _names(remember, "capture-alive-transcript.d") == ["orig-A"]


def test_an_ordinary_session_writes_exactly_one_marker(tmp_path):
    remember = _post_tool(tmp_path, "same-id", "same-id")

    assert _names(remember, "capture-alive.d") == ["same-id"]  # control: it ran
    assert _names(remember, "capture-alive-transcript.d") == []


def test_a_transcript_outside_the_session_dir_is_not_marked(tmp_path):
    """Codex names its transcript rollout-<date>-<uuid> and keeps it outside
    SESSION_DIR; it never equals a session id, so writing it on every call
    would only fill the pruning cap."""
    remember = _post_tool(
        tmp_path, "orig-A", "resumed-B",
        move_to=tmp_path / "codex" / "rollout-2026-01-01-abc.jsonl",
    )

    assert _names(remember, "capture-alive.d") == ["resumed-B"]  # control: it ran
    assert _names(remember, "capture-alive-transcript.d") == []


def test_a_leading_dash_name_is_refused_like_the_session_id_guard(tmp_path):
    remember = _post_tool(tmp_path, "-dash-A", "resumed-B")

    assert _names(remember, "capture-alive.d") == ["resumed-B"]  # control: it ran
    assert _names(remember, "capture-alive-transcript.d") == []


def test_a_session_whose_hooks_never_ran_gets_no_marker(tmp_path):
    """The notice exists to catch silent capture failure: a sibling transcript
    in the same folder that no PostToolUse serviced must stay unmarked."""
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id="orig-A")
    session_dir = next((home / ".claude" / "projects").iterdir())
    (session_dir / "silent-C.jsonl").write_text("{}", encoding="utf-8")
    env = _env(tmp_path, home, project)
    _prime(env)

    _run(env, stdin=_stdin("resumed-B", session_dir / "orig-A.jsonl"))
    _reap(remember)

    names = _names(remember, "capture-alive-transcript.d")
    assert "orig-A" in names  # control: the run did write markers
    assert "silent-C" not in names, repr(names)


# -- End to end: the real SessionStart after a resumed session ---------------

def _resumed_prev(tmp_path):
    """PREV is the transcript a resumed session B kept appending to: only the
    transcript-name marker exists for it, nothing under its own id."""
    home, project, remember, _ = _startup_project(tmp_path)
    folder = remember / "tmp" / "capture-alive-transcript.d"
    folder.mkdir(parents=True)
    (folder / PREV).write_text("")
    (remember / "tmp" / "last-save.json").write_text(json.dumps({"sessions": {}}))
    record = tmp_path / "save-argv.txt"
    root = _plugin_root_with_stub_save(tmp_path, record)
    return home, project, remember, record, root


def _start(home, project, remember, root):
    return _start_run(
        _start_env(home, project, remember, plugin_root=root),
        _payload(CURRENT),
        script=root / "scripts" / "session-start-hook.sh",
    )


def test_session_start_after_a_resumed_session_neither_warns_nor_force_saves(tmp_path):
    home, project, remember, record, root = _resumed_prev(tmp_path)

    result = _start(home, project, remember, root)

    assert result.returncode == 0, repr(result.stderr[:400])
    assert not _notice(remember).exists(), (
        "the capture-gap notice fired for a session captured live under "
        "another id (the resumed one)"
    )
    saved = record.read_text() if record.exists() else ""
    assert saved.strip() == "", (
        "recovery force-saved a transcript a resumed session already captured "
        "(duplicate summary, or a snapshot of a file still being appended to): "
        + repr(saved)
    )
    assert OLDER not in saved


def test_control_a_silent_transcript_still_gets_the_notice(tmp_path):
    """Same fixture, no marker anywhere for PREV and no store record: a session
    whose hooks truly did not run must still be reported."""
    home, project, remember, _ = _startup_project(tmp_path)
    root = _plugin_root_with_stub_save(tmp_path, tmp_path / "save-argv.txt")

    result = _start(home, project, remember, root)

    assert result.returncode == 0, repr(result.stderr[:400])
    assert _notice(remember).exists(), (
        "a transcript with no capture evidence at all no longer raises the notice"
    )


def test_control_recovery_still_force_saves_an_id_vouched_under_its_own_name(tmp_path):
    home, project, remember, _ = _startup_project(tmp_path)
    _vouch(remember, PREV)
    (remember / "tmp" / "last-save.json").write_text(json.dumps({"sessions": {}}))
    record = tmp_path / "save-argv.txt"
    root = _plugin_root_with_stub_save(tmp_path, record)

    _start(home, project, remember, root)

    assert PREV in _await_record(record)


def test_the_transcript_marker_folder_is_pruned(tmp_path):
    home, project, remember, _record, root = _resumed_prev(tmp_path)
    folder = remember / "tmp" / "capture-alive-transcript.d"
    for i in range(260):
        (folder / f"old-{i:03d}").write_text("")

    _start(home, project, remember, root)

    assert len(list(folder.iterdir())) <= 200, "the folder grows without bound"
    assert TOOL_USE_LINE  # imported fixture constant kept referenced
