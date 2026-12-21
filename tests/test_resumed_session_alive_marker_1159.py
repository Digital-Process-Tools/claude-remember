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
`tmp/capture-alive-transcript.d`, NOT `capture-alive.d`. The marker means
"PostToolUse ran for this transcript", not "A was saved", so it affects ONLY the
notice (`capture_was_seen`); recovery behaves exactly as before.

Positive controls throughout: a transcript no PostToolUse serviced gets no
marker and still gets the notice; recovery still force-saves an id vouched under
its own name, and still skips one that only has the transcript marker.

The hook is a bash script, so none of this runs without bash: the module skips
on win32 like its siblings (docs/windows-skip-triage.md carries its row).
"""

from __future__ import annotations

import json
import os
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
    PREV,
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

ORIG_A = "aaaaaaaa-1111-4111-8111-00000000000a"
RESUMED_B = "bbbbbbbb-2222-4222-8222-00000000000b"
SILENT_C = "cccccccc-3333-4333-8333-00000000000c"
DASH_NAME = "-dash-name"
CODEX_NAME = "rollout-2026-01-01T00-00-00-" + ORIG_A


def _stdin(session_id: str, transcript: Path) -> bytes:
    return json.dumps(
        {"session_id": session_id, "transcript_path": str(transcript)}
    ).encode("utf-8")


def _names(remember: Path, folder: str):
    d = remember / "tmp" / folder
    return sorted(p.name for p in d.iterdir()) if d.is_dir() else []


def _post_tool(tmp_path, transcript_id, stdin_id):
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id=transcript_id)
    env = _env(tmp_path, home, project)
    _prime(env)
    transcript = next(
        (home / ".claude" / "projects").glob("*/" + transcript_id + ".jsonl"))
    result = _run(env, stdin=_stdin(stdin_id, transcript))
    _reap(remember)
    assert result.returncode == 0, repr(result.stderr[:400])
    return remember


def test_a_resumed_session_marks_the_transcript_basename_in_its_own_folder(tmp_path):
    remember = _post_tool(tmp_path, ORIG_A, RESUMED_B)

    assert _names(remember, "capture-alive.d") == [RESUMED_B], (
        "the stdin-id marker must be alone in capture-alive.d: the recovery "
        "guard reads that folder as 'this id was captured under its own name'"
    )
    assert _names(remember, "capture-alive-transcript.d") == [ORIG_A]


def test_an_ordinary_session_writes_exactly_one_marker(tmp_path):
    remember = _post_tool(tmp_path, ORIG_A, ORIG_A)

    assert _names(remember, "capture-alive.d") == [ORIG_A]  # control: it ran
    assert _names(remember, "capture-alive-transcript.d") == []


@pytest.mark.parametrize("name", [DASH_NAME, CODEX_NAME])
def test_a_name_that_is_not_a_session_id_is_not_marked(tmp_path, name):
    """Only a UUID-shaped basename counts: a Codex rollout-<date>-<uuid> name or a
    leading-dash name is never a session id, whatever directory it lives in."""
    remember = _post_tool(tmp_path, name, RESUMED_B)

    assert _names(remember, "capture-alive.d") == [RESUMED_B]  # control: it ran
    assert _names(remember, "capture-alive-transcript.d") == []


def test_a_session_whose_hooks_never_ran_gets_no_marker(tmp_path):
    """The notice exists to catch silent capture failure: a sibling transcript
    in the same folder that no PostToolUse serviced must stay unmarked."""
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id=ORIG_A)
    session_dir = next((home / ".claude" / "projects").iterdir())
    (session_dir / (SILENT_C + ".jsonl")).write_text("{}", encoding="utf-8")
    env = _env(tmp_path, home, project)
    _prime(env)

    result = _run(env, stdin=_stdin(RESUMED_B, session_dir / (ORIG_A + ".jsonl")))
    _reap(remember)

    assert result.returncode == 0, repr(result.stderr[:400])
    names = _names(remember, "capture-alive-transcript.d")
    assert ORIG_A in names  # control: the run did write markers
    # Documentation of intent, not a guard: the hook only ever names the
    # transcript it was handed, so this line cannot fail by itself. The guard
    # is the end-to-end control below (a silent transcript still gets the notice).
    assert SILENT_C not in names, repr(names)


def test_the_primary_marker_survives_an_unmakeable_transcript_folder(tmp_path):
    """A failure to create the transcript folder must not cost the primary
    capture-alive.d/<id> marker (the two are created independently)."""
    home, project, remember = _project(
        tmp_path, cooldown_ts=int(time.time()), session_id=ORIG_A)
    # A regular FILE where the folder should be: mkdir -p cannot succeed.
    (remember / "tmp" / "capture-alive-transcript.d").write_text("")
    env = _env(tmp_path, home, project)
    _prime(env)
    transcript = next(
        (home / ".claude" / "projects").glob("*/" + ORIG_A + ".jsonl"))

    result = _run(env, stdin=_stdin(RESUMED_B, transcript))
    _reap(remember)

    assert result.returncode == 0, repr(result.stderr[:400])
    assert (remember / "tmp" / "capture-alive-transcript.d").is_file()
    assert _names(remember, "capture-alive.d") == [RESUMED_B]


# -- End to end: the real SessionStart after a resumed session ---------------

CURRENT = "cccccccc-0000-4000-8000-000000000003"
SKIP_LINE = "no capture-alive.d marker or legacy capture-alive slot"


def _mark_transcript(remember: Path, session_id: str):
    folder = remember / "tmp" / "capture-alive-transcript.d"
    folder.mkdir(parents=True, exist_ok=True)
    (folder / session_id).write_text("")


def _start(tmp_path, *, with_store_record=True):
    home, project, remember, _ = _startup_project(tmp_path)
    if with_store_record:
        (remember / "tmp" / "last-save.json").write_text(
            json.dumps({"sessions": {}}))
    record = tmp_path / "save-argv.txt"
    root = _plugin_root_with_stub_save(tmp_path, record)
    return home, project, remember, record, root


def _go(home, project, remember, root):
    result = _start_run(
        _start_env(home, project, remember, plugin_root=root),
        _payload(CURRENT),
        script=root / "scripts" / "session-start-hook.sh",
    )
    assert result.returncode == 0, repr(result.stderr[:400])


def _saved(record: Path) -> str:
    return record.read_text().strip() if record.exists() else ""


def _everything_logged(remember: Path) -> str:
    chunks = []
    for p in remember.rglob("*"):
        if p.is_file() and p.stat().st_size < 2_000_000:
            try:
                chunks.append(p.read_text(errors="replace"))
            except OSError:
                pass
    return "\n".join(chunks)


def test_transcript_marker_only_silences_the_notice_and_leaves_recovery_alone(tmp_path):
    """The resumed A has ONLY the transcript marker: no notice, and recovery is
    exactly what main does for an id with no capture-alive.d entry -- skipped,
    with the old #1046 log line."""
    home, project, remember, record, root = _start(tmp_path)
    _mark_transcript(remember, PREV)

    _go(home, project, remember, root)

    assert not _notice(remember).exists(), "false alarm on a resumed session"
    assert _saved(record) == "", "recovery force-saved without a vouching marker"
    assert SKIP_LINE in _everything_logged(remember), (
        "recovery no longer logs the unchanged #1046 skip line"
    )


def test_both_markers_still_force_save_and_stay_quiet(tmp_path):
    """A vouched under its own name AND carrying a transcript marker: recovery
    is unchanged from main (force-saved), and there is no notice."""
    home, project, remember, record, root = _start(tmp_path)
    _vouch(remember, PREV)
    _mark_transcript(remember, PREV)

    _go(home, project, remember, root)

    assert not _notice(remember).exists()
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline and not _saved(record):
        time.sleep(0.05)
    assert PREV in _saved(record)


def test_control_a_silent_transcript_still_gets_the_notice(tmp_path):
    """Same fixture as the marker-only test above (store record present), with
    ONLY the transcript marker removed: a session whose hooks truly did not run
    must still be reported."""
    home, project, remember, _record, root = _start(tmp_path)

    _go(home, project, remember, root)

    assert _notice(remember).exists(), (
        "a transcript with no capture evidence at all no longer raises the notice"
    )


def test_the_transcript_marker_folder_is_pruned(tmp_path):
    home, project, remember, _record, root = _start(tmp_path)
    _mark_transcript(remember, PREV)
    folder = remember / "tmp" / "capture-alive-transcript.d"
    now = time.time()
    for i in range(260):
        f = folder / f"old-{i:03d}"
        f.write_text("")
        os.utime(f, (now - 10000 + i * 10, now - 10000 + i * 10))

    _go(home, project, remember, root)

    kept = sorted(p.name for p in folder.iterdir())
    # 261 entries (260 old + PREV, written just now) pruned to exactly 200,
    # keeping the newest: not emptied, not left to grow.
    assert len(kept) == 200, len(kept)
    assert PREV in kept and "old-259" in kept
    assert "old-000" not in kept and "old-060" not in kept
