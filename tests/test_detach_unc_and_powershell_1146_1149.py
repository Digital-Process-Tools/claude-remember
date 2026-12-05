"""#1146 and #1149: the Windows hidden-launch route.

#1146: wscript.exe reads any argument starting with two slashes as one of its
own host options, so a UNC project dir (Git Bash spells it //host/share/...)
made OUTFILE/PIDFILE trip an "Unknown option" dialog. lib-detach.sh now turns
such a path into its backslash form with cygpath -w first.

#1149: VBScript is being phased out, so a PowerShell hidden launcher
(scripts/windows-hidden-run.ps1) backs up the VBScript one.

As in tests/test_windows_hidden_detach_1002.py, wscript.exe, powershell.exe
and cygpath are stubs: CI cannot see a Windows console, so what is pinned is
the DISPATCH DECISION and the argv each launcher receives. That no console
flashes on the PowerShell route is REASONED, not OBSERVED.
"""

from __future__ import annotations

import shlex
import subprocess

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


def _call(tmp_path, outfile, pidfile, stubs, **env_overrides):
    bindir = tmp_path / "bin"
    bindir.mkdir(exist_ok=True)
    for name, body in stubs.items():
        _stub(bindir / name, body)
    overrides = {"TMPDIR": str(tmp_path), "REMEMBER_DETACH_LAUNCHER": "", **env_overrides}
    env = _controlled_env(**overrides)
    script = (
        f'. "{LIB}"; _remember_detach_windows {shlex.quote(outfile)} {shlex.quote(pidfile)} '
        'echo hi; echo "RC=$?"; sleep 0.2'
    )
    return _run(script, env, prepend=str(bindir))


def _lines(path):
    return path.read_text(encoding="utf-8").splitlines()


@_NO_BASH
def test_unc_outfile_is_converted_before_wscript_sees_it_1146(tmp_path):
    cap = tmp_path / "wscript.txt"
    r = _call(tmp_path, UNC_OUT, "/c/Users/x/pid",
              {"wscript.exe": _wscript_rejecting(cap), "cygpath": CYGPATH_BACKSLASH})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    lines = _lines(cap)
    assert lines[4] == UNC_OUT.replace("/", "\\"), lines
    assert not any(a.startswith("//") for a in lines[1:]), lines


@_NO_BASH
def test_unc_pidfile_is_converted_before_wscript_sees_it_1146(tmp_path):
    cap = tmp_path / "wscript.txt"
    r = _call(tmp_path, "/c/Users/x/out.log", UNC_PID,
              {"wscript.exe": _wscript_rejecting(cap), "cygpath": CYGPATH_BACKSLASH})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert _lines(cap)[5] == UNC_PID.replace("/", "\\")


@_NO_BASH
def test_non_unc_paths_are_passed_through_unconverted_1146(tmp_path):
    """Positive control: a drive-letter style path keeps the exact shape
    #1002 shipped, even when cygpath would rewrite it."""
    cap = tmp_path / "wscript.txt"
    r = _call(tmp_path, "/c/Users/x/out.log", "/c/Users/x/pid",
              {"wscript.exe": _wscript_rejecting(cap), "cygpath": CYGPATH_BACKSLASH})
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
def test_powershell_used_when_wsh_is_disabled_1149(tmp_path):
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps),
               "cygpath": IDENTITY, "reg.exe": REG_WSH_DISABLED})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert not ws.exists()
    lines = _lines(ps)
    assert lines[:5] == ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"], lines
    assert lines[5].endswith("windows-hidden-run.ps1"), lines
    assert lines[6].endswith("bash") and lines[7].endswith("lib-detach-pidwrap.sh"), lines
    assert lines[8:] == ["/c/o.log", "/c/pid", "echo", "hi"], lines


@_NO_BASH
def test_powershell_used_when_wscript_launch_fails_1149(tmp_path):
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": f'printf x > "{ws}"; exit 1', "powershell.exe": _recorder(ps),
               "cygpath": IDENTITY})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ws.exists() and ps.exists()


@_NO_BASH
def test_powershell_not_used_when_vbscript_works_1149(tmp_path):
    """Positive control for the two above: a working wscript.exe keeps the
    route #1002 shipped and PowerShell is never started."""
    ws, ps = tmp_path / "ws.txt", tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": _recorder(ws), "powershell.exe": _recorder(ps), "cygpath": IDENTITY})
    assert "RC=0" in r.stdout, r.stdout + r.stderr
    assert ws.exists() and not ps.exists()


@_NO_BASH
def test_launcher_powershell_prefers_powershell_1149(tmp_path):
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


@_NO_BASH
def test_watchdog_kill_does_not_fall_through_to_powershell_1149(tmp_path):
    """A killed launcher may already have started the command; a second
    launch would run it twice."""
    ps = tmp_path / "ps.txt"
    r = _call(tmp_path, "/c/o.log", "/c/pid",
              {"wscript.exe": "sleep 5", "powershell.exe": _recorder(ps), "cygpath": IDENTITY},
              _REMEMBER_DETACH_WIN_WATCHDOG_SECS="1")
    assert "RC=137" in r.stdout, r.stdout + r.stderr
    assert not ps.exists()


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
