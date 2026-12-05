"""#1145: the save-session prompt must not name a single example language.

"e.g. Chinese conversation -> Chinese entry" made small models follow the example
and flip English sessions to Chinese; the previous entry then kept them there.
"""

from pathlib import Path

PROMPT = (
    Path(__file__).resolve().parent.parent / "prompts" / "save-session.prompt.txt"
).read_text(encoding="utf-8")
LOW = PROMPT.lower()


def test_no_chinese_example_in_prompt():
    assert "chinese" not in LOW
    assert "same language as the conversation" not in LOW


def test_language_rule_follows_the_human_with_english_default():
    # positive control: the multilingual rule (#593) is still stated
    assert "language the human writes in" in LOW
    assert "english unless the human writes another language" in LOW


def test_language_never_taken_from_previous_entry_or_quoted_output():
    assert "never take the language from the previous entry" in LOW
    assert "quoted web or tool output" in LOW


def test_identifiers_stay_original():
    assert "file names, identifiers, and technical terms in their original form" in LOW


def test_previous_entry_block_is_labelled_not_a_language_signal():
    head = PROMPT.split("{{LAST_ENTRY}}")[0].splitlines()[-3:]
    assert any("not a language signal" in line.lower() for line in head)
