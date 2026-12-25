"""#1146 and #1149: the Windows hidden-launch route.

#1146: wscript.exe reads any argument starting with two slashes as one of its
own host options, so a UNC project dir (Git Bash spells it //host/share/...)
made OUTFILE/PIDFILE trip an "Unknown option" dialog. lib-detach.sh now turns
such a path into its backslash form with cygpath -w first.

#1149: VBScript is being phased out, so a PowerShell hidden launcher
(scripts/windows-hidden-run.ps1) was added behind the VBScript one, and is now
the default first choice: every wscript.exe run logs a VBScriptDeprecationAlert
(Event 4096). VBScript stays as the fallback when PowerShell cannot run, and
REMEMBER_DETACH_LAUNCHER=vbs (or vbscript) opts back to VBScript only.

As in tests/test_windows_hidden_detach_1002.py, wscript.exe, powershell.exe
and cygpath are stubs: CI cannot see a Windows console, so what is pinned is
the DISPATCH DECISION and the argv each launcher receives. That no console
flashes on the PowerShell route was OBSERVED by #1149's reporter on one real
Windows 11 machine, not by this suite.
"""

from __future__ import annotations

import shlex
import shutil
import subprocess

import pytest

from tests.test_windows_hidden_detach_1002 import (
    _NO_BASH,
    BASH,
    LIB,
    REPO_ROOT,
    _controlled_env,
    _run,
    _stub,
)

UNC_OUT = "//wsl.localhost/Ubuntu/p/.remember/logs/save.log"
UNC_PID = "//wsl.localhost/Ubuntu/p/.remember/pid"
IDENTITY = 'shift; printf "%s" "$1"'
# Turns every "/" into a backslash, like cygpath -w does for a UNC path.
CYGPATH_BACKSLASH = r'shift; printf "%s" "$1" | tr "/" "\\"'
REG_WSH_DISABLED = r'printf "    Enabled    REG_DWORD    0x0\r\n"'
REG_WSH_ENABLED = r'printf "    Enabled    REG_DWORD    0x1\r\n"'
CACHE = "remember-detach-windows-cache"


def _wscript_rejecting(cap) -> str:
    """Stand-in for real WSH: refuses any argument after the first that
    starts with two slashes, as wscript.exe does with a host option."""
    return (
        'out="' + str(cap) + '"; : > "$out"; first=1\n'
        'for a in "$@"; do\n'
        '  printf "%s\\n" "$a" >> "$out"\n'
        '  if [ "$first" = 1 ]; then first=0; continue; fi\n'
        '  if [ "${a#//}" != "$a" ]; then exit 9; fi\n'
        'done\n'
    )


def _recorder(cap) -> str:
    return f'printf "%s\\n" "$@" > "{cap}"'


def _call(tmp_path, outfile, pidfile, stubs, lib=LIB, **env_overrides):
    bindir = tmp_path / "bin"
    bindir.mkdir(exist_ok=True)
    for name, body in stubs.items():
        _stub(bindir / name, body)
    overrides = {"TMPDIR": str(tmp_path), "REMEMBER_DETACH_LAUNCHER": "", **env_overrides}
    env = _controlled_env(**overrides)
    script = (
        f'. "{lib}"; _remember_detach_windows {shlex.quote(outfile)} {shlex.quote(pidfile)} '
        'echo hi; echo "RC=$?"; sleep 0.2'
    )
    return _run(script, env, prepend=str(bindir))


def _lib_copy(tmp_path, with_ps1: bool) -> str:
    """lib-detach.sh and the assets it looks for next to itself, copied into
    their own directory, with or without windows-hidden-run.ps1. A missing
    .ps1 is the one "PowerShell route unavailable" state every platform can
    produce: a real powershell.exe on a Windows CI leg's PATH cannot be
    hidden by prepending a stub directory."""
    d = tmp_path / "lib"
    d.mkdir()
    names = ["lib-detach.sh", "lib-detach-pidwrap.sh", "windows-hidden-run.vbs"]
    if with_ps1:
        names.append("windows-hidden-run.ps1")
    for name in names:
        shutil.copy2(REPO_ROOT / "scripts" / name, d / name)
    return (d / "lib-detach.sh").as_posix()


def _lines(path):
    return path.read_text(encoding="utf-8").splitlines()


@_NO_BASH
def test_unc_outfile_is_converted_before_wscript_sees_it_1146(tmp_path):
    cap = tmp_path / "wscript.txt"
    r = _call(tmp_path, UNC_OUT, "/c/Users/x/pid",
              {"wscript.exe": _wscript_rejecting(cap), "cygpath": CYGPATH_BACKSLASH},
              REMEMBER_DETACH_LAUNCHER="vbs")
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    lines = _lines(cap)
    assert lines[4] == UNC_OUT.replace("/", "\\"), lines
    assert not any(a.startswith("//") for a in lines[1:]), lines


@_NO_BASH
def test_unc_pidfile_is_converted_before_wscript_sees_it_1146(tmp_path):
    cap = tmp_path / "wscript.txt"
    r = _call(tmp_path, "/c/Users/x/out.log", UNC_PID,
              {"wscript.exe": _wscript_rejecting(cap), "cygpath": CYGPATH_BACKSLASH},
              REMEMBER_DETACH_LAUNCHER="vbs")
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert _lines(cap)[5] == UNC_PID.replace("/", "\\")


@_NO_BASH
def test_non_unc_paths_are_passed_through_unconverted_1146(tmp_path):
    """Positive control: a drive-letter style path keeps the exact shape
    #1002 shipped, even when cygpath would rewrite it."""
    cap = tmp_path / "wscript.txt"
    r = _call(tmp_path, "/c/Users/x/out.log", "/c/Users/x/pid",
              {"wscript.exe": _wscript_rejecting(cap), "cygpath": CYGPATH_BACKSLASH},
              REMEMBER_DETACH_LAUNCHER="vbs")
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    lines = _lines(cap)
    assert lines[4] == "/c/Users/x/out.log" and lines[5] == "/c/Users/x/pid", lines


@_NO_BASH
def test_wscript_stub_really_rejects_a_leading_double_slash_1146(tmp_path):
    """Positive control for the stub itself: a // argument must fail, or the
    UNC tests above could pass with a stub that rejects nothing."""
    stub = tmp_path / "w.sh"
    _stub(stub, _wscript_rejecting(tmp_path / "w.txt"))
    r = subprocess.run([BASH, stub.as_posix(), "//B", "x.vbs", "//host/share"],
                       capture_output=True, text=True, check=False)
    assert r.returncode == 9


@_NO_BASH
def test_unc_path_that_cannot_be_converted_means_no_hidden_route_1146(tmp_path):
    cap = tmp_path / "wscript.txt"
    r = _call(tmp_path, UNC_OUT, "/c/Users/x/pid",
              {"wscript.exe": _wscript_rejecting(cap),
               "cygpath": 'if [ "${2#//}" != "$2" ]; then exit 1; fi; shift; printf "%s" "$1"'})
    assert "RC=1" in r.stdout, r.stdout + r.stderr
    assert not cap.exists()


@_NO_BASH
def test_wscript_not_started_when_wsh_is_disabled_1149(tmp_path):
    """PowerShell fails, so VBScript would be next -- but WSH is disabled by
    policy, so wscript.exe must not be started at all (#1104's dialog)."""
    ws = tmp_path / "ws.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": "exit 1",
               "cygpath": IDENTITY, "reg.exe": REG_WSH_DISABLED})
    assert "RC=1" in r.stdout, r.stdout + r.stderr
    assert not ws.exists()


@_NO_BASH
def test_wscript_started_when_wsh_is_enabled_1149(tmp_path):
    """Positive control for the test above: the same failing PowerShell with
    WSH enabled does reach wscript.exe."""
    ws = tmp_path / "ws.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": "exit 1",
               "cygpath": IDENTITY, "reg.exe": REG_WSH_ENABLED})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ws.exists()


@_NO_BASH
def test_powershell_argv_shape_1149(tmp_path):
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps), "cygpath": IDENTITY})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert not ws.exists()
    lines = _lines(ps)
    assert lines[:5] == ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"], lines
    assert lines[5].endswith("windows-hidden-run.ps1"), lines
    assert lines[6].endswith("bash") and lines[7].endswith("lib-detach-pidwrap.sh"), lines
    assert lines[8:] == ["/c/o.log", "/c/pid", "echo", "hi"], lines


@_NO_BASH
def test_default_prefers_powershell_1149(tmp_path):
    """The default: with both launchers reachable, PowerShell launches and
    wscript.exe is never started, so no VBScriptDeprecationAlert is logged."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps), "cygpath": IDENTITY})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ps.exists() and not ws.exists()


@_NO_BASH
@pytest.mark.parametrize("value", ["vbs", "vbscript", "VBS", "VBScript"])
def test_launcher_vbs_opts_back_to_vbscript_1149(tmp_path, value):
    """The opt-back, and the positive control for the default test above: the
    same two stubs, and this time wscript.exe launches and PowerShell never
    starts, so the default test is not passing on a wscript stub that could
    never be reached."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps), "cygpath": IDENTITY},
              REMEMBER_DETACH_LAUNCHER=value)
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ws.exists() and not ps.exists()


@_NO_BASH
def test_vbscript_used_when_powershell_launch_fails_1149(tmp_path):
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"powershell.exe": f'printf x > "{ps}"; exit 1', "wscript.exe": _recorder(ws),
               "cygpath": IDENTITY})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ps.exists() and ws.exists()


@_NO_BASH
def test_vbscript_used_when_powershell_route_is_unavailable_1149(tmp_path):
    """PowerShell cannot run at all (here: its launcher file is absent), so
    VBScript launches: the fallback, not a skipped save."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps), "cygpath": IDENTITY},
              lib=_lib_copy(tmp_path, with_ps1=False))
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ws.exists() and not ps.exists()


@_NO_BASH
def test_lib_copy_with_ps1_still_prefers_powershell_1149(tmp_path):
    """Positive control for the test above: the same copied library WITH the
    .ps1 takes the PowerShell route, so the fallback seen above comes from
    the missing file and not from the copy itself."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps), "cygpath": IDENTITY},
              lib=_lib_copy(tmp_path, with_ps1=True))
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ps.exists() and not ws.exists()


@_NO_BASH
def test_launcher_powershell_prefers_powershell_1149(tmp_path):
    """The value #1151 shipped keeps working for anyone who already set it."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps), "cygpath": IDENTITY},
              REMEMBER_DETACH_LAUNCHER="powershell")
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ps.exists() and not ws.exists()


@_NO_BASH
def test_launcher_vbs_never_starts_powershell_1149(tmp_path):
    ps = tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": "exit 1", "powershell.exe": _recorder(ps), "cygpath": IDENTITY},
              REMEMBER_DETACH_LAUNCHER="vbs")
    assert "RC=1" in r.stdout, r.stdout + r.stderr
    assert not ps.exists()


@_NO_BASH
def test_no_launcher_reachable_returns_1_1149(tmp_path):
    """The third state: nothing can launch, so the caller's nohup runs."""
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": "exit 1", "powershell.exe": "exit 1", "cygpath": IDENTITY})
    assert "RC=1" in r.stdout, r.stdout + r.stderr


def _appender(cap) -> str:
    return f'echo x >> "{cap}"'


@_NO_BASH
def test_powershell_failure_is_cached_so_the_next_save_skips_it_1149(tmp_path):
    """A host where PowerShell always fails (an AllSigned policy, say) must not
    pay for both launchers on every save: once PowerShell failed and VBScript
    worked, the next save goes straight to VBScript."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    stubs = {"powershell.exe": _appender(ps) + "; exit 1", "wscript.exe": _appender(ws),
             "cygpath": IDENTITY}
    r1 = _call(tmp_path, "/c/o.log", "/c/pid", stubs)
    r2 = _call(tmp_path, "/c/o.log", "/c/pid", stubs)
    assert "RC=0" in r1.stdout and "RC=0" in r2.stdout, r1.stdout + r2.stdout + r2.stderr
    assert len(_lines(ps)) == 1, "PowerShell was tried again despite failing a moment ago"
    assert len(_lines(ws)) == 2
    assert "VERDICT=psfail" in (tmp_path / CACHE).read_text(encoding="utf-8")


@_NO_BASH
def test_no_cache_entry_when_powershell_succeeds_1149(tmp_path):
    """Control for the test above: a working PowerShell caches nothing, and
    the next save tries PowerShell again."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    stubs = {"powershell.exe": _appender(ps), "wscript.exe": _appender(ws), "cygpath": IDENTITY}
    _call(tmp_path, "/c/o.log", "/c/pid", stubs)
    r = _call(tmp_path, "/c/o.log", "/c/pid", stubs)
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert not (tmp_path / CACHE).exists()
    assert len(_lines(ps)) == 2 and not ws.exists()


@_NO_BASH
def test_switching_to_vbs_ignores_a_verdict_cached_for_the_default_1149(tmp_path):
    """The verdict cache is keyed on the launcher choice too: after both
    launchers failed under the default, setting REMEMBER_DETACH_LAUNCHER=vbs
    takes effect at once instead of waiting out the hour-long verdict."""
    ws = tmp_path / "ws.txt"
    r1 = _call(tmp_path, "/c/o.log", "/c/pid",
               {"powershell.exe": "exit 1", "wscript.exe": "exit 1", "cygpath": IDENTITY})
    assert "RC=1" in r1.stdout and (tmp_path / CACHE).exists(), r1.stdout + r1.stderr
    r2 = _call(tmp_path, "/c/o.log", "/c/pid", {"wscript.exe": _recorder(ws)},
               REMEMBER_DETACH_LAUNCHER="vbs")
    assert "RC=0" in r2.stdout, r2.stdout + r2.stderr
    assert ws.exists()


@_NO_BASH
def test_same_launcher_still_honours_the_cached_verdict_1149(tmp_path):
    """Control for the test above: with the launcher choice unchanged, the
    cached verdict still short-circuits and wscript.exe is not started."""
    ws = tmp_path / "ws.txt"
    _call(tmp_path, "/c/o.log", "/c/pid",
          {"powershell.exe": "exit 1", "wscript.exe": "exit 1", "cygpath": IDENTITY})
    r2 = _call(tmp_path, "/c/o.log", "/c/pid", {"wscript.exe": _recorder(ws)})
    assert "RC=1" in r2.stdout, r2.stdout + r2.stderr
    assert not ws.exists()


@_NO_BASH
def test_watchdog_kill_does_not_fall_through_to_vbscript_1149(tmp_path):
    """A killed launcher may already have started the command; a second
    launch would run it twice. PowerShell goes first by default, so it is
    the one the watchdog kills here."""
    ws = tmp_path / "ws.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"powershell.exe": "sleep 5", "wscript.exe": _recorder(ws), "cygpath": IDENTITY},
              _REMEMBER_DETACH_WIN_WATCHDOG_SECS="1")
    assert "RC=137" in r.stdout, r.stdout + r.stderr
    assert not ws.exists()


@_NO_BASH
def test_powershell_gets_a_placeholder_for_dev_null_1149(tmp_path):
    ps = tmp_path / "ps.txt"
    r = _call(tmp_path, "/dev/null", "/dev/null",
              {"powershell.exe": _recorder(ps), "cygpath": IDENTITY,
               "reg.exe": REG_WSH_DISABLED, "wscript.exe": "exit 1"})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert _lines(ps)[8:] == ["@@null@@", "@@null@@", "echo", "hi"]


@_NO_BASH
def test_pidwrap_skips_the_placeholder_and_still_honours_real_files_1149(tmp_path):
    pidwrap = REPO_ROOT / "scripts" / "lib-detach-pidwrap.sh"
    env = _controlled_env()
    r = subprocess.run([BASH, pidwrap.as_posix(), "@@null@@", "@@null@@", "echo", "hi"],
                       cwd=tmp_path, env=env, capture_output=True, text=True, check=False)
    assert r.returncode == 0 and r.stdout.strip() == "hi", r.stdout + r.stderr
    assert not (tmp_path / "@@null@@").exists()
    # positive control: a real OUTFILE/PIDFILE is still written
    subprocess.run([BASH, pidwrap.as_posix(), "o.log", "p.pid", "echo", "hi"],
                   cwd=tmp_path, env=env, capture_output=True, text=True, check=False)
    assert (tmp_path / "o.log").read_text().strip() == "hi"
    assert (tmp_path / "p.pid").read_text().strip().isdigit()


def test_ps1_launcher_is_shipped_and_hides_the_window_1149():
    text = (REPO_ROOT / "scripts" / "windows-hidden-run.ps1").read_text(encoding="utf-8")
    assert "Start-Process" in text and "-WindowStyle Hidden" in text
