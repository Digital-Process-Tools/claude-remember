"""The README the plugin directory gets must disclose the promo line.

The directory refused v0.47.0 with "The vendor's own promotion in results, not
stated": `SessionStart` can show a line from `promos.json`, and the listing did
not say so. README.md on main did disclose it, but the release tree swaps
README.release.md in for README.md (`release_readme`, #898), and the notice was
never carried over. Nothing compared the two.

What this asserts: every entry in promos.json, and the off switch, is named in
README.release.md. Like test_readme_discloses_854.py it is a presence check, so
the controls below prove the check reports a gap when there is one.
"""

from __future__ import annotations

import json
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
RELEASE_README = REPO_ROOT / "README.release.md"
OFF_SWITCH = "features.plugin_promos"


def _promos() -> list[dict]:
    return json.loads((REPO_ROOT / "promos.json").read_text(encoding="utf-8"))["promos"]


def _expected_name(entry: dict) -> str:
    """What a reader must find for this entry: a sibling plugin's repo name, or the star ask."""
    if entry.get("installed_id"):
        return entry["url"].rstrip("/").rsplit("/", 1)[-1]
    if entry["url"].endswith("/stargazers"):
        return "GitHub star"
    return entry["text"]


def _undisclosed(promos: list[dict], text: str) -> list[str]:
    flat = " ".join(text.split())
    wanted = [_expected_name(entry) for entry in promos] + [OFF_SWITCH]
    return [name for name in wanted if name not in flat]


def test_release_readme_discloses_every_promo_and_the_off_switch():
    promos = _promos()
    assert promos, "promos.json is empty: drop the notice and this test together"
    assert _undisclosed(promos, RELEASE_README.read_text(encoding="utf-8")) == []


def test_the_off_switch_points_at_the_file_that_survives_updates():
    """The bundled config.json is replaced on update, so an opt-out written there is lost."""
    flat = " ".join(RELEASE_README.read_text(encoding="utf-8").split())
    assert '{"features": {"plugin_promos": false}}' in flat
    assert "~/.remember/config.json" in flat


def test_control_a_readme_without_the_notice_is_reported():
    missing = _undisclosed(_promos(), "Continuous memory for your coding agent.")
    assert missing == ["claude-supertool", "claude-jit-context", "GitHub star", OFF_SWITCH]


def test_control_a_new_promo_nobody_disclosed_is_reported():
    new = {"id": "x", "installed_id": "x@dpt-plugins", "text": "x",
           "url": "https://github.com/Digital-Process-Tools/claude-undisclosed"}
    text = RELEASE_README.read_text(encoding="utf-8")
    assert "claude-undisclosed" in _undisclosed([*_promos(), new], text)
