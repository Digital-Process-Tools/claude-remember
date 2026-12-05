"""#1148: shipped scripts must not hardcode /bin/bash in their shebang.

post-tool-hook.sh execs save-session.sh directly, session-start-hook.sh execs
consolidation-launch.sh -> run-consolidation.sh directly, and the hooks.d
dispatcher execs each hook directly. The kernel reads the shebang for all of
those, so `#!/bin/bash` fails with "bad interpreter" on hosts without
/bin/bash (NixOS). `#!/usr/bin/env bash` resolves bash from PATH.
"""

from __future__ import annotations

from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
SHIPPED = sorted(
    list((REPO_ROOT / "scripts").glob("*.sh"))
    + list((REPO_ROOT / "hooks.d").glob("*/*.sh"))
)
HARDCODED = "#!/bin/bash"


def first_line(path: Path) -> str:
    with open(path, "rb") as fh:
        return fh.readline().decode("utf-8", "replace").strip()


def hardcodes_bin_bash(line: str) -> bool:
    return line.split()[:1] == [HARDCODED]


def test_the_scan_sees_the_shipped_scripts_1148():
    # Positive control: an empty glob would make the parametrized test below
    # pass by collecting nothing.
    names = {p.name for p in SHIPPED}
    assert "save-session.sh" in names
    assert "run-consolidation.sh" in names
    assert "50-git-backup.sh" in names


@pytest.mark.parametrize("path", SHIPPED, ids=lambda p: p.name)
def test_shipped_script_does_not_hardcode_bin_bash_1148(path):
    line = first_line(path)
    assert line.startswith("#!"), f"{path.name} has no shebang"
    assert not hardcodes_bin_bash(line), (
        f"{path.relative_to(REPO_ROOT)} starts with {line!r}; use "
        "#!/usr/bin/env bash (no /bin/bash on NixOS)"
    )


def test_detector_fires_on_the_hardcoded_form_1148():
    # Positive control for the negative assertion above.
    assert hardcodes_bin_bash("#!/bin/bash")
    assert hardcodes_bin_bash("#!/bin/bash -e")
    assert not hardcodes_bin_bash("#!/usr/bin/env bash")
