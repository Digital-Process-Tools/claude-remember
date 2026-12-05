"""#1002: Windows Terminal flashes a visible console for ~1s because a plain
nohup-and-background launch still allocates a console on Windows regardless --
Windows Terminal flashes for ~1s on Windows, every time one of this plugin's
four detached saves/consolidations fires (reporter fmatamala). CI cannot see
a Windows console, so what is tested here is the DISPATCH DECISION added by
scripts/lib-detach.sh: Windows detected + hidden launcher available => the
hidden launcher is invoked with the right arguments; Windows not detected =>
the existing nohup path runs unchanged; hidden launcher unavailable even on
Windows => falls back to nohup rather than silently skipping the launch.

Whether no console actually flashes on the hidden route is REASONED, not
OBSERVED -- there is no Windows box in this project's own hands to confirm
it. docs/windows.md says so; the reporter is asked to confirm in the PR.
"""

from __future__ import annotations

import os
import shlex
import stat
import subprocess
import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from pipeline.slug import session_dir_slug as _slug
from tests._bash_runner import resolve_bash

REPO_ROOT = Path(__file__).resolve().parent.parent
# #1002 CI round 7: .as_posix(), not a bare Path -- every use below
# interpolates this into a bash script string via an f-string, which
# calls str() implicitly. On Windows that is backslash-separated, and
# `_remember_detach_windows`'s own `lib_dir="${BASH_SOURCE[0]%/*}"` is a
# pure string pattern-match on "/" with no filesystem call behind it: a
# backslash-only BASH_SOURCE[0] has no "/" to strip at, so it silently
# falls through to lib-detach.sh's own `pwd` fallback (this pytest
# process's cwd -- the real repo root, not any tmp dir) and every
# subsequent `$lib_dir/windows-hidden-run.vbs` lookup inside the function
# resolves to the wrong directory, failing the `[ -f "$vbs" ]` guard and
# returning 1 -- confirmed via CI diagnostics, not reasoned (#1002 CI
# round 7).
LIB = (REPO_ROOT / "scripts" / "lib-detach.sh").as_posix()
ONE_MESSAGE_LINE = "{\"type\":\"assistant\",\"message\":{\"content\":\"x\"}}\n"

# #1002 CI: a bare "bash" resolves to the WSL launcher stub
# (C:/Windows/System32/bash.exe) on windows-latest, not Git Bash, because
# CreateProcess searches System32 before PATH for an unqualified name --
# tests/_bash_runner.py's resolve_bash() (#432) exists for exactly this.
# Every subprocess.run call in this file must go through BASH, never the
# literal string "bash" -- a harness bug, not a product bug: this file's
# own docstring already says the hidden-launch route is tested through
# stubs because CI cannot observe a real Windows console either way.
BASH = resolve_bash()
_NO_BASH = pytest.mark.skipif(BASH is None, reason="no real POSIX bash resolvable on this platform")


def _stub(path: Path, body: str) -> None:
    # #1002 CI round 5: Path.write_text() does universal-newline
    # translation on write -- on a real Windows runner it turns every
    # "\n" into "\r\n", corrupting the shebang line to "#!/bin/sh\r".
    # MSYS/Git Bash's own exec-by-shebang lookup then either fails to
    # resolve "/bin/sh\r" as an interpreter or does not recognise the
    # file as a valid script at all, so `command -v` silently skips this
    # stub and PATH resolution falls through to whatever real binary of
    # the same name sits later on PATH -- exactly the "stub never found,
    # real one collides" symptom this suite's own stubs hit on Windows
    # CI. This repo hit the identical CRLF-via-write_text() class once
    # already in scripts/ code (#994); `newline=""` here is the same fix,
    # applied to this test file's own stub writer.
    with path.open("w", encoding="utf-8", newline="") as f:
        f.write("#!/bin/sh\n" + body + "\n")
    path.chmod(path.stat().st_mode | stat.S_IEXEC | stat.S_IXGRP | stat.S_IXOTH)


def _to_msys_path(value) -> str:
    """Convert a native Windows path (``C:\\Users\\X``) to its Git Bash/MSYS
    mount form (``/c/Users/X``) -- no embedded colon, so it can be safely
    ':'-joined with other PATH entries and re-asserted at bash runtime
    without the drive-letter-vs-separator ambiguity a raw Windows path
    creates (#1002 CI rounds 5-8: a naive ':'-join split "C:\\Users\\X"
    into "C" and "\\Users\\X" at the drive letter's own colon, silently
    dropping the entry from PATH). A value with no drive letter (already
    POSIX, or empty) passes through with backslashes normalised and
    nothing else changed."""
    s = str(value)
    if len(s) >= 2 and s[1] == ":" and s[0].isalpha():
        return f"/{s[0].lower()}{s[2:].replace(chr(92), '/')}"
    return s.replace(chr(92), "/")


def _run(script: str, env: dict, prepend: str = "") -> subprocess.CompletedProcess:
    # #1002 CI round 7: Git Bash/MSYS unconditionally prepends its own
    # standard directories (observed on CI: /mingw64/bin, /usr/bin, a
    # user bin dir) to PATH at process STARTUP, regardless of what PATH
    # value is supplied via the subprocess env -- confirmed by printing
    # the actual $PATH a sourced script saw on real Windows CI: the real
    # /usr/bin (with the real uname/cygpath) came ahead of a test's own
    # stub directory even though the env dict's PATH value put the stub
    # first. Re-asserting PATH via an explicit `export` INSIDE the
    # script, which runs AFTER that startup injection, is the only way a
    # test's own directory can actually win.
    #
    # #1002 CI round 8: that `export` must PREPEND onto the already-
    # correct `$PATH` bash has at that point, never REPLACE it -- a
    # wholesale replacement (round 7's own first attempt) discarded
    # /mingw64/bin, where this image's `sleep`/`tr`/etc. actually live
    # (not /usr/bin), breaking plain utility calls the function and its
    # stubs both still need. And the prepended entry must go through
    # _to_msys_path() first: a manual runtime `export PATH=...` is parsed
    # by bash using pure POSIX ':' semantics, with none of MSYS's own
    # semicolon-based startup conversion applied to it -- unlike the
    # subprocess env's own PATH value, which IS converted once at
    # startup. Confirmed on CI: round 7's os.pathsep(';')-joined value,
    # re-exported this way, was parsed as one single useless PATH
    # component by the drive letter's own colon.
    prefix = f'export PATH={shlex.quote(_to_msys_path(prepend))}:"$PATH"; ' if prepend else ""
    return subprocess.run([BASH, "-c", prefix + script], env=env, capture_output=True, text=True, timeout=10, check=False)


def _run_real_script(path: Path, env: dict, *args: str, prepend: str = "", input_text: str = "") -> subprocess.CompletedProcess:
    """Run a REAL script FILE (not an inline -c string) with the same
    post-startup PATH prepend _run() does for inline scripts, and with
    the path itself passed as .as_posix() for the same
    BASH_SOURCE[0]/backslash reason LIB above is (#1002 CI round 7)."""
    prefix = f'export PATH={shlex.quote(_to_msys_path(prepend))}:"$PATH"; ' if prepend else ""
    quoted_args = " ".join(shlex.quote(a) for a in args)
    script = f'{prefix}exec "{path.as_posix()}" {quoted_args}'.rstrip()
    return subprocess.run([BASH, "-c", script], env=env, input=input_text,
                           capture_output=True, text=True, timeout=15, check=False)


def _controlled_env(path=None, **overrides) -> dict:
    """Inherit the REAL environment (SystemRoot, TEMP, ComSpec,
    USERPROFILE, PATH, etc.) rather than replacing it wholesale --
    #1002 CI round 6 found that starting from `{}` dropped vars
    MSYS/Git Bash's own fork+exec emulation can need just to function at
    all. `path`, when given, still fully REPLACES PATH for the rare test
    that needs a real system directory (like System32, with its own real
    wscript.exe) to be genuinely absent rather than merely outranked --
    every other test controls precedence instead, via _run()'s/
    _run_real_script()'s own `prepend` argument, which preserves the
    rest of the real PATH (see their own comments for why that is a
    separate mechanism from this dict's PATH value)."""
    env = dict(os.environ)
    # #1149: these tests pin the VBScript route; a real powershell.exe on a
    # Windows leg must not turn their expected rc=1 into a PowerShell launch.
    env["REMEMBER_DETACH_LAUNCHER"] = "vbs"
    if path is not None:
        env["PATH"] = path
    env.update(overrides)
    return env


@_NO_BASH
def test_is_windows_true_via_os_env_var():
    r = _run(f'. "{LIB}"; _remember_is_windows && echo YES || echo NO', _controlled_env(OS="Windows_NT"))
    assert r.stdout.strip() == "YES", r.stderr


@_NO_BASH
def test_is_windows_true_via_uname_mingw(monkeypatch, tmp_path):
    fake_uname = tmp_path / "uname"
    _stub(fake_uname, 'echo MINGW64_NT-10.0')
    env = _controlled_env(OS="")
    r = _run(f'. "{LIB}"; _remember_is_windows && echo YES || echo NO', env, prepend=str(tmp_path))
    assert r.stdout.strip() == "YES", r.stderr


@_NO_BASH
def test_is_windows_false_on_plain_linux_env(tmp_path):
    """Positive control for the two tests above: a NON-Windows environment
    must NOT be detected as Windows, or every one of this plugin's four
    nohup fallbacks would be dead code nothing ever exercises. This stubs
    `uname` to a deterministic non-Windows answer rather than trusting the
    host's own real `uname` -- on an actual Windows CI runner, the real
    `uname` genuinely reports MINGW*/MSYS*/CYGWIN* regardless of the OS
    env var, which made this exact assertion fail on the one platform it
    exists to guard (#1002 CI round 5: the premise was wrong, not the
    product)."""
    fake_uname = tmp_path / "uname"
    _stub(fake_uname, 'echo Linux')
    env = _controlled_env(OS="")
    r = _run(f'. "{LIB}"; _remember_is_windows && echo YES || echo NO', env, prepend=str(tmp_path))
    assert r.stdout.strip() == "NO", r.stderr


@_NO_BASH
def test_detach_windows_returns_1_when_wscript_missing(tmp_path):
    """Hidden launcher unavailable (the common case on this CI, which has no
    wscript.exe at all) -- must return non-zero so the caller falls back to
    its own nohup line, never to silently skipping the launch. PATH is
    fully replaced here (via _controlled_env's `path=`), not merely
    outranked, so a real wscript.exe elsewhere on PATH cannot accidentally
    make this test's own premise false."""
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    # #1002 round 3 self-review finding: _remember_detach_windows now
    # publishes a cache file on ANY non-zero return (scripts/lib-detach.sh's
    # own _remember_detach_windows_cache_publish_unusable), and this is the
    # one call in this suite guaranteed to fail that way. Without an
    # isolated TMPDIR this writes a real file into the actual host's real
    # temp directory on every test run, on every platform -- outside
    # pytest's own tmp_path sandbox and outside this file's existing
    # repo-mutation guard (which only watches the repo tree, not $TMPDIR).
    env = _controlled_env(path="/usr/bin:/bin", TMPDIR=str(tmp_path))
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r.stdout, r.stdout + r.stderr


@_NO_BASH
def test_detach_windows_cache_short_circuits_a_now_healthy_route(tmp_path):
    """#1002 round 3 self-review finding: the "hidden route unusable" cache
    (scripts/lib-detach.sh's _remember_detach_windows_cache_load/_publish_
    unusable) must actually be exercised by a test, not merely trusted by
    reading the diff -- no test anywhere referenced those two functions
    before this one. First call fails (missing wscript.exe/cygpath stubs)
    and must publish the cache; a SECOND call on the identical PATH --
    with the missing stubs now added to the same already-on-PATH
    directory, so this call would succeed if the cache were not consulted
    -- must still return 1, proving the cache genuinely short-circuits
    rather than merely existing as an unread file."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    # path= here is bindir PLUS a real system PATH, not bindir alone: the
    # cache publish path (mktemp/mv/date) needs real coreutils resolvable,
    # same reasoning as test_detach_windows_returns_1_when_wscript_missing's
    # own "/usr/bin:/bin" above -- an empty custom PATH silently breaks the
    # publish via its own `|| return 0` fallbacks, which would make this
    # test's assertions pass for the wrong reason (#1002 round 3 self-review:
    # caught locally when the cache file never appeared with a bare bindir).
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r1 = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r1.stdout, r1.stdout + r1.stderr
    cache_file = tmp_path / "remember-detach-windows-cache"
    assert cache_file.exists(), "first failure must publish the cache file"
    assert "VERDICT=unusable" in cache_file.read_text(encoding="utf-8")

    # Add the previously-missing stubs to the SAME directory already on
    # PATH -- PATH itself (the cache key) is unchanged, so without the
    # cache this second call would now succeed.
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    r2 = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r2.stdout, (
        "second call on the identical PATH did not short-circuit -- the "
        f"cache is not being consulted\n{r2.stdout}{r2.stderr}"
    )
    assert not captured.exists(), (
        "wscript.exe was invoked despite a cached 'unusable' verdict for "
        "this exact PATH"
    )


@_NO_BASH
def test_detach_windows_cache_ignores_a_stale_entry(tmp_path):
    """The cache carries a TTL (#1002 round 3 self-review finding -- WSH's
    own enablement is a registry policy setting, independent of PATH, so a
    verdict cached forever would leave a host that recovers stuck on the
    slow/nohup path indefinitely). A cache entry older than the TTL must be
    ignored, not trusted, even though its PATH matches exactly."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    # path= here is bindir PLUS a real system PATH -- same reasoning as
    # the short-circuit test above: `sleep` (the watchdog) and the cache
    # publish path's own coreutils need real binaries on PATH, and an
    # empty custom PATH silently breaks them instead of proving anything
    # about the cache.
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    # Pre-seed a stale "unusable" cache for this exact PATH -- older than
    # _REMEMBER_DETACH_WIN_CACHE_TTL (3600s).
    cache_file = tmp_path / "remember-detach-windows-cache"
    cache_file.write_text(
        f"CACHE_PATH={bindir}\nVERDICT=unusable\nCACHE_TS=1\n",
        encoding="utf-8",
    )
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"; sleep 0.2',
        env,
    )
    assert "RC=0" in r.stdout, (
        "a stale cache entry was trusted instead of re-attempted\n"
        f"{r.stdout}{r.stderr}"
    )
    assert captured.exists(), "the real route never ran despite the stale cache"


@_NO_BASH
def test_detach_windows_invokes_hidden_launcher_with_expected_args(tmp_path):
    """Positive control for the test above: when wscript.exe AND cygpath
    AND bash are all resolvable, the hidden route is taken and wscript.exe
    is invoked with the vbs path, the bash path, the pidwrap script, the
    outfile, the pidfile, and the real command -- in that order (#1002
    round 2: no more "-c SCRIPT" hop -- see lib-detach.sh's own comment at
    the wscript.exe call site)."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    # TMPDIR isolation (#1002 round 3 self-review): this call succeeds
    # (RC=0), so it never publishes a cache entry today, but isolating it
    # defensively costs nothing and removes the question for any future
    # change to what gets cached.
    env = _controlled_env(TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"; sleep 0.2',
        env,
        prepend=str(bindir),
    )
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    lines = captured.read_text(encoding="utf-8").splitlines()
    assert lines[0] == "//B", lines
    assert lines[1].endswith("windows-hidden-run.vbs"), lines
    assert lines[2].endswith("bash"), lines
    assert lines[3].endswith("lib-detach-pidwrap.sh"), lines
    # #1002 round 2: OUTFILE and PIDFILE are now each their own argv
    # entry -- no more embedded "-c" bash script string, no more %q
    # escaping, so these compare against the bare paths directly.
    assert lines[4] == str(out), lines
    assert lines[5] == str(pid), lines
    assert lines[6:] == ["echo", "hi"], lines


@_NO_BASH
def test_detach_windows_wsh_disabled_skips_hidden_launcher_without_invoking_it(tmp_path):
    """#1104: when Windows Script Host itself is disabled by policy,
    wscript.exe does not fail silently -- it raises a MODAL dialog that
    stays on screen until clicked or this file's own watchdog kills it.
    A reg.exe stub reporting Enabled=0x0 (the registry shape #1104's own
    reporter observed under HKLM policy) must make
    _remember_detach_windows skip the hidden route WITHOUT ever invoking
    wscript.exe -- the whole point is to never risk the dialog, not just
    to recover quickly after it appears."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    # reg.exe is a native Windows tool: its real output is CRLF, and
    # lib-detach.sh's own probe explicitly strips the trailing \\r before
    # awk looks for the value line (#1104 audit finding: a stub emitting
    # bare \\n would never exercise that `tr -d '\\r'` stage at all, so a
    # later regression there would stay green here). printf, not echo --
    # echo's own \\r handling is not portable across shells.
    _stub(bindir / "reg.exe", 'printf "    Enabled    REG_DWORD    0x0\\r\\n"')
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r.stdout, r.stdout + r.stderr
    assert not captured.exists(), (
        "wscript.exe was invoked despite WSH being reported disabled -- "
        "the modal dialog this check exists to avoid would have fired"
    )
    cache_file = tmp_path / "remember-detach-windows-cache"
    assert cache_file.exists(), "a WSH-disabled skip must still publish the verdict cache"
    assert "VERDICT=unusable" in cache_file.read_text(encoding="utf-8")


@_NO_BASH
def test_detach_windows_wsh_enabled_still_uses_hidden_launcher(tmp_path):
    """Positive control for the test above: a reg.exe stub reporting
    Enabled=0x1 (WSH NOT disabled) must NOT be treated as a reason to
    skip the hidden route -- otherwise the test above would also pass on
    a harness that always skips, regardless of what reg.exe actually
    reports."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    _stub(bindir / "reg.exe", 'echo "    Enabled    REG_DWORD    0x1"')
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"; sleep 0.2',
        env,
    )
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert captured.exists(), "the hidden route never ran despite WSH being reported enabled"


@_NO_BASH
def test_detach_windows_wsh_disabled_via_reg_sz_zero(tmp_path):
    """#1104 review finding (MEDIUM): a hardening guide commonly creates
    this value as REG_SZ "0" rather than REG_DWORD 0x0 -- and WSH itself
    honours that shape, not just the hex-formatted DWORD. The probe's own
    string match must accept it too."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    _stub(bindir / "reg.exe", 'printf "    Enabled    REG_SZ    0\\r\\n"')
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r.stdout, r.stdout + r.stderr
    assert not captured.exists(), (
        "wscript.exe was invoked despite a REG_SZ Enabled=0 reporting WSH disabled"
    )


@_NO_BASH
def test_detach_windows_wsh_disabled_value_name_case_insensitive(tmp_path):
    """#1104 review finding (MEDIUM): reg.exe value names are
    case-insensitive -- an admin who created the value as lowercase
    `enabled` rather than the canonical `Enabled` must still be detected
    as disabling WSH."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    _stub(bindir / "reg.exe", 'printf "    enabled    REG_DWORD    0x0\\r\\n"')
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r.stdout, r.stdout + r.stderr
    assert not captured.exists(), (
        "wscript.exe was invoked despite a lowercase 'enabled' value name reporting WSH disabled"
    )


@_NO_BASH
def test_detach_windows_hklm_disabled_hkcu_enabled_still_skips_conservatively(tmp_path):
    """#1104 review round 2 (LOW, reasoned not observed): several
    independent, long-standing, non-Microsoft hardening sources describe
    an `IgnoreUserSettings` HKLM value that, when absent, lets a per-user
    HKCU Enabled=1 actually override a machine-wide HKLM Enabled=0 and WSH
    still runs for that user -- but no Microsoft-authored documentation
    confirms that precedence rule (see lib-detach.sh's own comment at
    _remember_detach_windows_wsh_disabled). Rather than implement an
    unconfirmed precedence rule, this function deliberately stays
    conservative: HKLM is queried first and, if IT alone reports
    Enabled=0, the loop returns disabled immediately and never even
    queries HKCU -- so a host with this exact conflicting shape still
    gets the hidden route skipped, even in the one case where WSH itself
    might actually still work for that user. This test pins that
    documented choice as real, observed behavior, not merely a comment
    that could silently drift from the code."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    _stub(bindir / "reg.exe", (
        'case "$2" in\n'
        '    *HKLM*) printf "    Enabled    REG_DWORD    0x0\\r\\n" ;;\n'
        '    *HKCU*) printf "    Enabled    REG_DWORD    0x1\\r\\n" ;;\n'
        'esac'
    ))
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r.stdout, r.stdout + r.stderr
    assert not captured.exists(), (
        "wscript.exe was invoked despite HKLM reporting WSH disabled -- "
        "the conservative any-hive-disabled choice must win over a "
        "conflicting HKCU Enabled=1, per this file's own documented, "
        "unconfirmed-precedence reasoning"
    )


@_NO_BASH
def test_detach_windows_reg_exe_missing_is_unaffected(tmp_path):
    """reg.exe absent entirely (a minimal Git Bash install, or any
    non-Windows CI host) must be treated as "can't tell", never as a new
    reason to skip the hidden route -- this probe is strictly additive.
    PATH here deliberately excludes any real reg.exe (which on a real
    Windows host lives in System32, not on this replaced PATH), proving
    the absence case rather than merely outranking a real binary."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    env = _controlled_env(path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"; sleep 0.2',
        env,
    )
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert captured.exists(), "a missing reg.exe must not block the hidden route"


@_NO_BASH
def test_detach_windows_resolves_bare_bash_argv_to_absolute_path(tmp_path):
    """#1002 review: session-end-hook.sh and agy-stop-hook.sh both hand
    _remember_detach_windows a bare "bash" as the real command's own
    argv[0] (re-invoking themselves as `bash SCRIPT`, rather than exec'ing
    SCRIPT directly the way post-tool-hook.sh does). That bareword must
    come out resolved to an absolute path -- the same one $bash_path
    already resolved for the function's own -c wrapper above -- rather
    than pass through as the literal string "bash" for three more nested
    PATH lookups to get right on their own. Whether an unresolved "bash"
    would actually mis-resolve on real Windows is REASONED, not OBSERVED
    (no Windows box here), but resolving it once, locally, removes the
    question rather than betting on it."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    env = _controlled_env(TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" bash /some/script.sh arg1; echo "RC=$?"; sleep 0.2',
        env,
        prepend=str(bindir),
    )
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    # #1002 round 2: argv shifted by one -- outfile and pidfile are each
    # now their own entry, with no "-c" marker preceding them -- so the
    # real command starts at index 6, not 7.
    real_cmd = captured.read_text(encoding="utf-8").splitlines()[6:]
    assert real_cmd[0] != "bash", real_cmd
    assert real_cmd[0].endswith("bash"), real_cmd
    assert real_cmd[1:] == ["/some/script.sh", "arg1"], real_cmd


@_NO_BASH
def test_detach_windows_leaves_a_non_bash_command_untouched(tmp_path):
    """Positive control for the test above: a real command whose argv[0]
    is NOT the literal string "bash" (the post-tool-hook.sh shape, and
    the existing test_detach_windows_invokes_hidden_launcher_with_expected_args
    above, both pass a script path or "echo" directly) must reach
    wscript.exe completely unchanged -- the new resolution step must be
    conditional on the exact bareword, not a blanket rewrite of argv[0]."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    env = _controlled_env(TMPDIR=str(tmp_path))
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" /some/script.sh arg1; echo "RC=$?"; sleep 0.2',
        env,
        prepend=str(bindir),
    )
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    real_cmd = captured.read_text(encoding="utf-8").splitlines()[6:]
    assert real_cmd == ["/some/script.sh", "arg1"], real_cmd


def _post_tool_plugin_root(tmp_path: Path, save_body: str) -> Path:
    """The real plugin root, with scripts/save-session.sh replaced by a
    stub so the PostToolUse save trigger's real dispatch logic (the code
    under test) runs unmodified against a fast, observable child."""
    root = tmp_path / "plugin-root"
    (root / "scripts").mkdir(parents=True)
    for entry in REPO_ROOT.iterdir():
        if entry.name != "scripts":
            (root / entry.name).symlink_to(entry)
    for entry in (REPO_ROOT / "scripts").iterdir():
        if entry.name != "save-session.sh":
            (root / "scripts" / entry.name).symlink_to(entry)
    _stub(root / "scripts" / "save-session.sh", save_body)
    return root


def _post_tool_env(tmp_path, root):
    import json as _json

    home = tmp_path / "home"
    project = tmp_path / "project"
    remember = project / ".remember"
    session_dir = home / ".claude" / "projects" / _slug(str(project))
    session_dir.mkdir(parents=True)
    (remember / "tmp").mkdir(parents=True)
    (session_dir / "sess-1.jsonl").write_text(ONE_MESSAGE_LINE * 60)
    (remember / "config.json").write_text(_json.dumps({"thresholds": {"delta_lines_trigger": 50}}))
    env = _controlled_env(
        HOME=str(home), CLAUDE_PROJECT_DIR=str(project),
        CLAUDE_PLUGIN_ROOT=str(root), REMEMBER_DIR=str(remember),
        _LIB_MEMORY_DIR_LOADED="1",
    )
    return env, remember


@_NO_BASH
def test_post_tool_save_uses_hidden_launcher_on_windows(tmp_path):
    """Dispatch decision at the REAL call site (post-tool-hook.sh), not a
    reimplementation of it: with Windows detected and a hidden launcher
    available, the save goes through wscript.exe, never through nohup."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", 'printf "%s\n" "$@" > "' + str(captured) + '"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    root = _post_tool_plugin_root(tmp_path, "#!/usr/bin/env bash\nexit 0\n")
    env, _remember = _post_tool_env(tmp_path, root)
    env["OS"] = "Windows_NT"
    env["TMPDIR"] = str(tmp_path)
    # #1002 CI round 5/7: _run_real_script passes the script's own path as
    # POSIX-forward-slash (see LIB's own comment above for why -- the
    # same BASH_SOURCE[0]/backslash mechanism) and prepends PATH after
    # MSYS's own startup injection (see _run's own comment).
    r = _run_real_script(root / "scripts" / "post-tool-hook.sh", env, prepend=str(bindir))
    time.sleep(0.3)  # the hidden route's own "wscript.exe &" is detached -- give it a beat
    assert captured.exists(), "wscript.exe stub was never invoked -- hidden route not taken\n" + r.stderr


@_NO_BASH
def test_post_tool_save_uses_nohup_without_windows(tmp_path):
    """Positive control for the test above: with no Windows signal at all
    (the environment this suite actually runs under), the save must go
    through the unchanged nohup line, and the wscript.exe stub -- present
    on PATH here too -- must NEVER be invoked."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", 'printf "%s\n" "$@" > "' + str(captured) + '"')
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    # #1002 CI round 7: OS="" alone does not prove "not Windows" to
    # _remember_is_windows on a REAL Windows runner -- it falls through to
    # `uname -s`, and the real uname genuinely answers MINGW*/MSYS*/
    # CYGWIN* there regardless of OS. Without this stub, the hidden route
    # was actually being attempted (and from _remember_detach_windows's
    # own perspective, successfully dispatched -- it does not wait for or
    # verify the backgrounded wscript.exe launch), so post-tool-hook.sh
    # skipped its nohup fallback entirely: neither PID_FILE nor
    # captured.txt was ever written, both failing silently (#1002 CI
    # round 7, confirmed by CI diagnostics on the sibling
    # _remember_is_windows unit test).
    _stub(bindir / "uname", 'echo Linux')
    root = _post_tool_plugin_root(tmp_path, "#!/usr/bin/env bash\nexit 0\n")
    env, remember = _post_tool_env(tmp_path, root)
    env["OS"] = ""
    env["TMPDIR"] = str(tmp_path)
    r = _run_real_script(root / "scripts" / "post-tool-hook.sh", env, prepend=str(bindir))
    assert not captured.exists(), "wscript.exe stub was invoked even though Windows was not detected\n" + r.stderr
    pid_file = remember / "tmp" / "save-session.pid"
    assert pid_file.exists(), "PID_FILE must still be created on the nohup fallback branch"


def test_every_nohup_detach_site_guards_with_the_shared_helper():
    """Regression guard for the issue's own ask: 'ideally via one shared
    launcher helper so the next detached spawn cannot regress'. Every nohup
    detach line outside lib-detach.sh itself must have a call to
    _remember_detach_windows (or the inline is-windows check that gates it)
    within a few lines above it, so a future spawn copying the OLD
    unguarded shape gets caught here rather than shipping unnoticed."""
    # session-start-hook.sh itself is deliberately NOT in this list (#1006):
    # it never sources lib-detach.sh or calls _remember_detach_windows
    # directly -- that would inline lib-detach.sh's whole compiled body
    # into session-start-hook.sh's own output, over its 120 KiB release
    # budget (check_release_tree.py's HOOK_SCRIPT_MAX_BYTES). Instead it
    # calls scripts/consolidation-launch.sh, a separate, non-hook file
    # that sources lib-detach.sh and calls _remember_detach_windows in ITS
    # OWN process -- that file is the real guarded site, so it is what
    # this list names.
    #
    # session-end-hook.sh and agy-stop-hook.sh are ALSO deliberately not in
    # this list, as of #1002 CI round 5's own scope narrowing: those two
    # sites are reverted byte-for-byte to main and tracked in #1006
    # instead, because wscript-launching session-end-hook.sh's own
    # self-redetach loses the hook's stdin JSON payload (a wscript-launched
    # child does not inherit it the way `nohup ... &` does), a real product
    # regression caught by the pre-existing test_windows_native_hook_cwd_448.py
    # test going red on this PR's own Windows CI legs.
    sites = [
        REPO_ROOT / "scripts" / "post-tool-hook.sh",
        REPO_ROOT / "scripts" / "consolidation-launch.sh",
    ]
    for site in sites:
        text = site.read_text(encoding="utf-8")
        assert "_remember_detach_windows" in text, (
            f"{site.name}: no reference to the shared hidden-launch helper -- "
            "a nohup detach here would flash a console on Windows (#1002) "
            "with nothing guarding it."
        )
        active_lines = [
            line for line in text.splitlines()
            if "_remember_detach_windows" in line and not line.strip().startswith("#")
        ]
        assert active_lines, (
            f"{site.name}: _remember_detach_windows is only mentioned inside a "
            "comment, never on an active line -- the string-presence check "
            "above has no positive control distinguishing a real call from a "
            "stray comment (#1002 review)."
        )


BACKSLASH = chr(92)
DQUOTE = chr(34)


def _vbs_quotearg_port(arg):
    """Line-for-line port of scripts/windows-hidden-run.vbs's QuoteArg,
    kept in sync by hand so a future edit to either side that breaks the
    pairing fails this test rather than shipping silently (#1002 review:
    the original doubled-quote escape silently dropped every embedded
    quote under the MS-CRT/CreateProcess convention subprocess.list2cmdline
    already implements correctly in the stdlib, on every platform, since
    it is pure string manipulation -- no Windows box needed to run it)."""
    need_quote = (" " in arg) or ("\t" in arg) or (arg == "")
    result = []
    bs_count = 0
    for c in arg:
        if c == BACKSLASH:
            bs_count += 1
        elif c == DQUOTE:
            result.append(BACKSLASH * (bs_count * 2 + 1))
            result.append(DQUOTE)
            bs_count = 0
        else:
            if bs_count:
                result.append(BACKSLASH * bs_count)
                bs_count = 0
            result.append(c)
    if need_quote:
        result.append(BACKSLASH * (bs_count * 2))
        return DQUOTE + "".join(result) + DQUOTE
    result.append(BACKSLASH * bs_count)
    return "".join(result)


_QUOTEARG_CASES = [
    "plain",
    "with space",
    "with\ttab",
    "",
    "has\"quote",
    "ends with backslash\\",
    "backslash before quote\\\"end",
    "exec bash \"$0\" \"$@\" >>/tmp/out space.log 2>&1",
    "C:\\Users\\John Doe\\save-session.sh",
]


@pytest.mark.parametrize("arg", _QUOTEARG_CASES)
def test_vbs_quotearg_matches_the_stdlib_createprocess_convention(arg):
    """Pins the VBS escaping algorithm against Python's own
    subprocess.list2cmdline -- the same MS-CRT/CreateProcess convention,
    correct on every platform since it is pure string manipulation. The
    original escape (doubling embedded quotes) failed this for any
    argument containing a literal quote; #1002 review caught it."""
    import subprocess

    assert _vbs_quotearg_port(arg) == subprocess.list2cmdline([arg])


@_NO_BASH
def test_detach_windows_watchdog_kill_caches_as_slow_not_unusable(tmp_path):
    """#1002 round 4 (PR #1010's own CI, run #38062128176, job
    #114242348418): RC=137 -- this function's OWN watchdog firing, never a
    structural "WSH is unusable" verdict -- earns a SHORT-lived "slow"
    cache verdict rather than the hour-long "unusable" one a genuine
    early-return failure gets. wscript.exe here never responds at all,
    forcing the watchdog; the override env var lets this resolve in well
    under a second rather than the real production bound.

    Self-review finding (both Explore and oss:auditor): this fix's own
    FIRST shape never cached rc=137 at all, which reopens the "stalls
    every single save, forever" pathology the cache exists to remove, for
    a host that is persistently -- not just transiently -- slower than the
    watchdog bound. This test exercises the throttle that replaced it:
    a second call in quick succession must be short-circuited exactly
    like a structural failure would be, not re-attempted."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    _stub(bindir / "wscript.exe", "sleep 999")
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    env = _controlled_env(
        path=f"{bindir}:/usr/bin:/bin", TMPDIR=str(tmp_path),
        _REMEMBER_DETACH_WIN_WATCHDOG_SECS="0.3",
    )
    out = tmp_path / "out.log"
    pid = tmp_path / "pid"
    r1 = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=137" in r1.stdout, r1.stdout + r1.stderr
    cache_file = tmp_path / "remember-detach-windows-cache"
    assert cache_file.exists(), "a watchdog-kill must still publish a cache entry, just a short-lived one"
    cache_text = cache_file.read_text(encoding="utf-8")
    assert "VERDICT=slow" in cache_text, (
        f"a watchdog-kill must publish VERDICT=slow, not VERDICT=unusable -- got: {cache_text!r}"
    )

    # Throttle check: swap in a FAST wscript.exe stub on the SAME PATH
    # (same cache key) and confirm the SECOND call, made immediately, is
    # short-circuited by the fresh "slow" verdict rather than reaching the
    # real route -- proving a persistently slow host no longer pays the
    # full watchdog bound on every single call.
    captured = tmp_path / "captured.txt"
    _stub(bindir / "wscript.exe", f'printf "%s\\n" "$@" > "{captured}"')
    r2 = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"',
        env,
    )
    assert "RC=1" in r2.stdout, (
        "a second call shortly after a watchdog-kill reached the real route "
        f"instead of being throttled by the fresh 'slow' verdict\\n{r2.stdout}{r2.stderr}"
    )
    assert not captured.exists(), (
        "wscript.exe was invoked despite a fresh 'slow' verdict for this exact PATH"
    )

    # Positive control for the throttle above: once the "slow" verdict's
    # own (much shorter) TTL has elapsed, the real route must be reachable
    # again -- same technique as
    # test_detach_windows_cache_ignores_a_stale_entry, a backdated CACHE_TS
    # written directly rather than waiting out the real TTL.
    cache_file.write_text(
        f"CACHE_PATH={bindir}\\nVERDICT=slow\\nCACHE_TS=1\\n",
        encoding="utf-8",
    )
    r3 = _run(
        f'. "{LIB}"; _remember_detach_windows "{out}" "{pid}" echo hi; echo "RC=$?"; sleep 0.2',
        env,
    )
    assert "RC=0" in r3.stdout, (
        "a stale 'slow' cache entry was trusted instead of re-attempted\\n"
        f"{r3.stdout}{r3.stderr}"
    )
    assert captured.exists(), "the real route never ran despite the stale 'slow' cache entry"


@_NO_BASH
def test_post_tool_fallback_skips_when_hidden_route_already_claimed_pid_file(tmp_path):
    """#1002 round 4: the race this branch is named for. wscript.exe hangs
    (forcing the watchdog, RC=137) but -- exactly like the real
    WshShell.Run, which detaches the real command from wscript.exe's own
    process -- a separate process has ALREADY written its own live pid to
    PID_FILE and is still running by the time the watchdog fires. Before
    the fix, post-tool-hook.sh's nohup fallback fired unconditionally on
    any non-zero return, racing a second, independent save against the
    first (two saves of the same session). After the fix it must see the
    live PID_FILE and skip the fallback."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    # #1002 round 4 self-test finding: bash's own "$$" inside a backgrounded
    # subshell reports the PARENT shell's pid, not the subshell's own forked
    # one -- using "$$" here would write the exact pid the watchdog is about
    # to kill, defeating the premise. "$!" of a freshly backgrounded job is
    # the real forked pid, and -- like the real WshShell.Run child -- a
    # plain "CMD &" backgrounded process is not killed when this script's
    # own top-level pid is (SIGKILL targets one pid, not its children).
    _stub(
        bindir / "wscript.exe",
        'pidfile="$6"\nsleep 999 &\nprintf "%s" "$!" > "$pidfile"\nsleep 999',
    )
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    marker = tmp_path / "nohup_save_ran.marker"
    save_body = f'#!/usr/bin/env bash\ntouch "{marker}"\n'
    root = _post_tool_plugin_root(tmp_path, save_body)
    env, remember = _post_tool_env(tmp_path, root)
    env["OS"] = "Windows_NT"
    env["TMPDIR"] = str(tmp_path)
    env["_REMEMBER_DETACH_WIN_WATCHDOG_SECS"] = "0.3"
    pid_file = remember / "tmp" / "save-session.pid"
    leftover_pid = None
    try:
        _run_real_script(root / "scripts" / "post-tool-hook.sh", env, prepend=str(bindir))
        time.sleep(0.8)  # watchdog (0.3s) + a beat for the detached child to settle
        assert not marker.exists(), (
            "nohup fallback ran even though PID_FILE already named a live "
            "pid the hidden route itself wrote -- this is a double save of "
            "the same session"
        )
        assert pid_file.exists(), "PID_FILE must still name the hidden route's own live pid"
        leftover_pid = int(pid_file.read_text(encoding="utf-8").strip())
        assert _pid_alive(leftover_pid), (
            "PID_FILE's pid is not actually alive -- the test's own premise "
            "(a live hidden-route pid) does not hold"
        )
    finally:
        if leftover_pid:
            try:
                os.kill(leftover_pid, 9)
            except OSError:
                pass


def _pid_alive(pid: int) -> bool:
    """Portable liveness probe (#1002 round 4, oss:auditor self-review
    finding) -- NOT os.kill(pid, 0) on its own, and (#1012 CI round) NOT
    tasklist either. On Windows, CPython maps signal 0 to CTRL_C_EVENT and
    calls GenerateConsoleCtrlEvent(0, pid), a console-control-event
    broadcast to a PROCESS GROUP rather than a clean existence probe of one
    PID, which is why the prior fix moved to tasklist. But the pid this
    test's own `_stub` captures is bash's own "$!" -- an MSYS/Cygwin pid,
    not a Windows WINPID -- and `tasklist` only ever resolves WINPIDs: an
    MSYS pid looked up there always reads as dead, which is exactly what
    CI round 1012 showed on all four Windows legs ("PID_FILE's pid is not
    actually alive", jobs 114255174670/114255174596/etc). The product
    itself never makes this mistake: post-tool-hook.sh checks PID_FILE's
    liveness with a plain `kill -0 "$pid"` run inside the same MSYS bash
    that wrote it (post-tool-hook.sh's ALREADY_RUNNING and
    #1002-round-4 checks both do this), so the write and the read stay in
    the same pid namespace. This probe now mirrors that instead of
    reaching for a native Windows tool."""
    if os.name == "posix":
        try:
            os.kill(pid, 0)
        except OSError:
            return False
        return True
    if BASH is None:
        return False
    try:
        result = subprocess.run(
            [BASH, "-c", f"kill -0 {pid} 2>/dev/null"],
            capture_output=True, timeout=5, check=False,
        )
    except OSError:
        return False
    return result.returncode == 0


@_NO_BASH
def test_post_tool_fallback_still_fires_when_hidden_route_claimed_nothing(tmp_path):
    """Positive control for the test above: when the hidden route's
    watchdog fires and NOTHING was ever spawned (PID_FILE never claimed by
    anything), the nohup fallback must still run -- the fix above must not
    be so eager to call a watchdog-kill harmless that it ends up losing
    the save entirely."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    _stub(bindir / "wscript.exe", "sleep 999")
    _stub(bindir / "cygpath", 'shift; printf "%s" "$1"')
    marker = tmp_path / "nohup_save_ran.marker"
    save_body = f'#!/usr/bin/env bash\ntouch "{marker}"\n'
    root = _post_tool_plugin_root(tmp_path, save_body)
    env, _remember = _post_tool_env(tmp_path, root)
    env["OS"] = "Windows_NT"
    env["TMPDIR"] = str(tmp_path)
    env["_REMEMBER_DETACH_WIN_WATCHDOG_SECS"] = "0.3"
    _run_real_script(root / "scripts" / "post-tool-hook.sh", env, prepend=str(bindir))
    time.sleep(0.8)
    assert marker.exists(), (
        "nohup fallback did not run even though the hidden route claimed "
        "nothing -- the save was lost entirely"
    )
