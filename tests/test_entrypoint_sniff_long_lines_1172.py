"""#1172: _transcript_is_pluginless_sdk ran `${line#*pattern}` on whole
transcript lines. That expansion is quadratic in bash, so one line of a few
hundred KB kept a detached session-start process busy for minutes.

_run_sniff kills the shell after 30 s. At 500,000 bytes the quadratic version
was still running after 25 s on an M-series Mac, the linear one took 0.04 s, so
the timeout itself is the assertion and no test here measures a duration.
"""

from __future__ import annotations

import pytest

from .test_entrypoint_sniff_bookkeeping_message_803 import (  # noqa: F401
    _run_sniff,
    pytestmark,
)

_LONG = "x" * 500_000
_SDK_LINE = '{"type":"queue-operation","entrypoint":"sdk-py"}\n'
_CLI_LINE = '{"type":"queue-operation","entrypoint":"cli"}\n'

_LONG_LINES = {
    "no-message": '{"content":"' + _LONG + '"}\n',
    "message-after-the-long-text": '{"content":"' + _LONG + '","message":{"role":"user"}}\n',
    "message-before-the-long-text": '{"message":{"role":"user","content":"' + _LONG + '"}}\n',
    "multibyte": '{"content":"' + "\u00e9" * 250_000 + '"}\n',
    "entrypoint-after-the-long-text": '{"content":"' + _LONG + '","entrypoint":"sdk-py"}\n',
}


@pytest.mark.parametrize("shape", list(_LONG_LINES))
@pytest.mark.parametrize("last, expected", [(_SDK_LINE, "0"), (_CLI_LINE, "1")], ids=["sdk", "cli"])
def test_a_long_line_is_passed_over_quickly(tmp_path, shape, last, expected):
    """The short record after the long line still decides the answer, both ways."""
    transcript = tmp_path / "session.jsonl"
    transcript.write_text(_LONG_LINES[shape] + last, encoding="utf-8")
    assert _run_sniff(transcript) == expected


@pytest.mark.parametrize(
    "message, expected",
    [(',"message":{"role":"user"}', "1"), ("", "0")],
    ids=["dialogue-is-skipped", "bookkeeping-is-read"],
)
def test_a_message_past_the_bound_still_marks_dialogue(tmp_path, message, expected):
    """An object "message" that sits past the bound must still keep the line's
    early "entrypoint" from being read. Control: the same line without it."""
    transcript = tmp_path / "session.jsonl"
    transcript.write_text(
        '{"result":{"entrypoint":"sdk-py"},"content":"' + "x" * 10_000 + '"' + message + "}\n",
        encoding="utf-8",
    )
    assert _run_sniff(transcript) == expected


@pytest.mark.parametrize("cut", range(4094, 4100))
def test_a_message_key_cut_at_the_bound_is_dialogue(tmp_path, cut):
    """The bound can fall between the "message" key and its value, where the
    value's shape is unknown. That must not read as bookkeeping."""
    head = '{"entrypoint":"sdk-py","content":"'
    key = '","message":'
    line = head + "x" * (cut - len(head) - len(key)) + key + '{"role":"user"}}\n'
    transcript = tmp_path / "session.jsonl"
    transcript.write_text(line, encoding="utf-8")
    assert _run_sniff(transcript) == "1"
