#!/usr/bin/env bash
# lib-detach.sh - shared "launch detached, no visible console" helpers (#1002)
#
# On Windows 11 with Windows Terminal as the default terminal, a plain
# nohup-and-background launch still allocates a brand-new console --
# Windows Terminal shows it as a visible window flashing for ~1s every time
# one of this plugin's four detached saves/consolidations fires (reporter
# fmatamala, #1002).
#
# This file is the ONE place that knows how to avoid that: _remember_is_windows
# (cheap, no I/O -- safe on every platform's hot path) and
# _remember_detach_windows (the hidden-launch mechanics, Windows-only).
# Every call site keeps its own existing nohup line completely unchanged as
# the fallback/non-Windows path -- this library only offers an alternative
# BEFORE it, so non-Windows behaviour is byte-for-byte what it was before
# #1002, and a Windows launcher that cannot run for any reason falls
# straight back to that same unchanged nohup line rather than skipping the
# launch -- a flashed console beats a silently skipped save.
#
# STATUS: the Windows branch is REASONED, not OBSERVED -- there is no
# Windows box in this project's own hands to confirm no console flashes
# with this route. docs/windows.md says so; #1002's own reporter is asked
# to confirm.
#
# CALLERS: post-tool-hook.sh's save sources this file directly (the one
# site the reporter actually measured flashing a console every few
# minutes). SessionStart's consolidation (#1006) reaches it indirectly,
# through scripts/consolidation-launch.sh -- a separate, non-hook file
# that sources this one in ITS OWN process, so lib-detach.sh's compiled
# body is never inlined into session-start-hook.sh's own output (which
# has no release-tree byte budget left to absorb it; see that file's own
# call-site comment). SessionEnd's self-redetach and the Antigravity Stop
# hook's save remain unwired and tracked in #1006: wiring SessionEnd
# surfaced a real regression under review -- a wscript-launched child
# does not inherit the parent's stdin the way `nohup ... &` does, so
# SessionEnd would lose the hook's own JSON payload on the hidden route.
# Those two keep their unchanged nohup lines, so they still flash a
# console.

# _remember_is_windows: true under MSYS2 or Cygwin on Windows, matching how
# the rest of this plugin already detects Windows (docs/windows.md's
# OSTYPE-based gate, scripts/lib-slug.sh's cygpath probe). OS is checked
# first since Windows itself sets it regardless of which POSIX layer is
# running; uname -s covers MINGW/MSYS/CYGWIN.
_remember_is_windows() {
    local sys
    sys="${OS:-}"
    [ "$sys" = "Windows_NT" ] && return 0
    sys="$(uname -s 2>/dev/null)"
    # #898 round 19: written as prefix tests instead of a `case`, which the
    # directory's scanner mis-parses -- see _check_case_statement.
    [ "${sys#MINGW}" != "$sys" ] || [ "${sys#MSYS}" != "$sys" ] \
        || [ "${sys#CYGWIN}" != "$sys" ]
}

# _remember_detach_windows OUTFILE PIDFILE CMD...
#
# Launches CMD... detached with stdout+stderr appended to OUTFILE (use
# /dev/null to discard) and stdin from /dev/null, via a hidden PowerShell or
# wscript.exe launcher (#1149) so no console is allocated for it. (#1132: MSYS
# rewrites a literal /dev/null argument to "nul" before it reaches
# wscript.exe, so a /dev/null OUTFILE or PIDFILE is handed over as an EMPTY
# string instead -- never converted -- which lib-detach-pidwrap.sh reads as
# "skip this step"; no file named nul is created.) Returns 1
# (do nothing further -- caller falls back to its own nohup line) whenever
# the hidden route cannot be used: neither launcher is reachable (no
# powershell.exe and no usable wscript.exe, or REMEMBER_DETACH_LAUNCHER=vbs
# with wscript.exe unusable), every reachable launcher failed, cygpath is
# missing, the shipped ps1/VBS/pidwrap assets are not where this file
# expects them, or a cached "unusable"/"slow" verdict says so (below).
# Returns 137 when the watchdog killed a launcher.
#
# Because the hidden route adds a wscript.exe-then-cmd-level process in
# front of the real command, bash's own "$!" after launching it is NOT the
# real command's PID -- unlike the plain nohup fallback, where "$!" already
# is. PIDFILE is instead written by lib-detach-pidwrap.sh, which runs as
# the real command's own first act, writes its OWN pid to PIDFILE, then
# execs into the real command so the pid it just wrote stays correct for
# the command's entire life -- the same guarantee the existing
# "echo $! > PID_FILE" line gives today, just sourced from inside the
# child instead of from the parent. Pass PIDFILE as /dev/null at call
# sites with no PID-based liveness guard to read.
# --- Hidden-route verdict cache (#1002 round 3) ---
# With Windows Script Host disabled by policy, every _remember_detach_windows
# call used to pay the full watchdog bound (foreground wscript.exe, killed
# after the bound elapses) before falling back to nohup -- and PostToolUse
# calls this on every tool call, so an affected host stalled every single
# save by that amount, forever, never just once. The verdict (can this host
# reach the hidden route at all, right now) cannot change unless PATH
# changes -- same reasoning as detect-tools.sh's own #668 tool-verdict
# cache, which this mirrors: identity is the whole PATH string, byte for
# byte, since there is no single "source file" whose mtime could track a
# PATH change the way the other #668 caches key on file mtimes.
#
# Lives under the system temp dir (like detect-tools.sh's own cache file),
# machine/PATH-global rather than per-project -- whether this host's WSH is
# usable does not depend on which project a hook is running for.
#
# SECURITY: same convention as detect-tools.sh/lib-env-cache.sh -- read only
# when it is a regular file (never a symlink) owned by the current user; a
# pre-planted file from another user on a shared tmp dir simply fails that
# check and falls through to a real (re-)attempt, exactly as if no cache
# existed.
_REMEMBER_DETACH_WIN_CACHE="${TMPDIR:-/tmp}/remember-detach-windows-cache"

# Only the "unusable" verdict is ever cached. A "usable" verdict is cheap to
# re-earn (the wscript.exe call itself succeeds quickly on a healthy host --
# see the watchdog-bound comment below), and caching it would mean a host
# that becomes unusable mid-session (WSH disabled while a long session is
# open) keeps being told it is fine. Caching only the expensive failure is
# the asymmetry that actually matters: it is the repeated watchdog-bound
# stall this cache exists to remove, never the fast path.
#
# TTL, not a permanent verdict (self-review finding, both spawns independently):
# unlike detect-tools.sh's own #668 cache, where the thing being cached
# (which python/jq resolves on PATH) genuinely CANNOT change unless PATH
# itself changes, "is the hidden route usable" can change with NO PATH
# change at all -- the dominant real trigger is Windows Script Host being
# toggled on/off via registry policy (the same HKCU key
# test_windows_real_wscript_1002.py's _WSH_KEY names), which has nothing
# to do with PATH. Caching that verdict forever, keyed only on PATH, would
# mean a host whose WSH gets re-enabled stays stuck on the nohup fallback
# indefinitely -- silently defeating the console-flash fix #1002 exists to
# deliver, with nothing to notice or self-correct it. A TTL bounds the
# damage to "at most one watchdog-bound stall per TTL window" instead of
# "once per host, forever": the repeated-every-save stall this cache was
# built to remove is still removed, and a host whose condition changes
# recovers on its own within one TTL window rather than never.
_REMEMBER_DETACH_WIN_CACHE_TTL=3600

# #1002 round 4 self-review finding: a watchdog kill (rc=137) earns this
# much shorter TTL instead of either extreme a prior shape tried. Caching it
# for the full hour over-penalizes one transient slow sample. Caching it
# not at all reopens the "stalls every single save, forever" pathology the
# cache exists to remove, for a host that is persistently slower than the
# bound rather than only transiently so. This throttles that host to paying
# the bound at most once per SLOW_TTL, while a one-off slow sample is
# forgotten within minutes rather than remembered for an hour.
_REMEMBER_DETACH_WIN_SLOW_TTL=300

_remember_detach_windows_cache_load() {
    [ "${REMEMBER_DETACH_WIN_CACHE:-1}" = "1" ] || return 1
    local _f="$_REMEMBER_DETACH_WIN_CACHE"
    [ -f "$_f" ] && [ ! -L "$_f" ] && [ -O "$_f" ] && [ -r "$_f" ] || return 1
    local _line _path="" _verdict="" _ts="" _launcher="-"
    # `[ ]` prefix tests, not a `case` with a catch-all `*)` arm inside this
    # loop (#898 round 7 -- that shape is one the plugin directory's
    # scanner holds a submission on; detect-tools.sh's own cache loader
    # uses the identical shape for the identical reason).
    while IFS= read -r _line || [ -n "$_line" ]; do
        _line="${_line%$'\r'}"
        [ -n "$_line" ] || continue
        if [ "${_line#CACHE_PATH=}" != "$_line" ]; then
            _path="${_line#*=}"
        elif [ "${_line#VERDICT=}" != "$_line" ]; then
            _verdict="${_line#*=}"
        elif [ "${_line#CACHE_TS=}" != "$_line" ]; then
            _ts="${_line#*=}"
        elif [ "${_line#CACHE_LAUNCHER=}" != "$_line" ]; then
            _launcher="${_line#*=}"
        else
            # Unknown line: not our file, or not our version of it --
            # distrust the whole thing rather than partially validate it.
            return 1
        fi
    done < "$_f"
    # An EMPTY PATH compares equal to itself just as readily as a real one --
    # never let a process that genuinely has no PATH short-circuit real
    # detection on that coincidence.
    [ -n "$_path" ] && [ "$_path" = "$PATH" ] || return 1
    # #1149 review: the verdict was reached under one launcher choice, so it
    # only holds for that choice -- switching REMEMBER_DETACH_LAUNCHER takes
    # effect at once. A file with no CACHE_LAUNCHER line predates this key.
    [ "$_launcher" = "$_REMEMBER_DETACH_LAUNCHER_MODE" ] || return 1
    local _ttl
    if [ "$_verdict" = "unusable" ] || [ "$_verdict" = "psfail" ]; then
        _ttl="$_REMEMBER_DETACH_WIN_CACHE_TTL"
    elif [ "$_verdict" = "slow" ]; then
        _ttl="$_REMEMBER_DETACH_WIN_SLOW_TTL"
    else
        return 1
    fi
    # A cache written before this TTL field existed carries no CACHE_TS at
    # all -- distrust it outright (same convention as detect-tools.sh's
    # PYFLOOR check) rather than treat a missing timestamp as "always
    # fresh", which would silently resurrect the no-TTL behaviour for
    # exactly the hosts most likely to still have an old cache file lying
    # around.
    [[ "$_ts" =~ ^[0-9]+$ ]] || return 1
    local _now
    _now=$(date +%s 2>/dev/null) || return 1
    (( _now - _ts < _ttl )) || return 1
    _REMEMBER_DETACH_WIN_VERDICT="$_verdict"
    return 0
}

# _remember_detach_windows_cache_publish VERDICT: "unusable" (CACHE_TTL) or
# "psfail" (#1149 review: PowerShell failed and VBScript then worked, so
# later saves skip PowerShell for CACHE_TTL instead of paying for both
# launchers every time). Every verdict records the launcher choice it was
# reached under (CACHE_LAUNCHER), which the loader requires to match.
_remember_detach_windows_cache_publish() {
    [ "${REMEMBER_DETACH_WIN_CACHE:-1}" = "1" ] || return 0
    local _f="$_REMEMBER_DETACH_WIN_CACHE" _t _now
    _now=$(date +%s 2>/dev/null) || return 0
    _t=$(mktemp "${_f}.XXXXXX" 2>/dev/null) || return 0
    printf '%s=%s\n' CACHE_PATH "$PATH" VERDICT "$1" CACHE_TS "$_now" \
        CACHE_LAUNCHER "$_REMEMBER_DETACH_LAUNCHER_MODE" > "$_t" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 0; }
    mv -f "$_t" "$_f" 2>/dev/null || rm -f "$_t" 2>/dev/null
    return 0
}

# #1002 round 4: SLOW_TTL instead of CACHE_TTL. Published only for rc=137,
# the watchdog's own kill -- see this file's own SLOW_TTL comment for why
# that case earns a separate, much shorter-lived verdict rather than
# either caching it like a structural failure or never caching it at all.
_remember_detach_windows_cache_publish_slow() {
    [ "${REMEMBER_DETACH_WIN_CACHE:-1}" = "1" ] || return 0
    local _f="$_REMEMBER_DETACH_WIN_CACHE" _t _now
    _now=$(date +%s 2>/dev/null) || return 0
    _t=$(mktemp "${_f}.XXXXXX" 2>/dev/null) || return 0
    printf '%s=%s\n' CACHE_PATH "$PATH" VERDICT slow CACHE_TS "$_now" \
        CACHE_LAUNCHER "$_REMEMBER_DETACH_LAUNCHER_MODE" > "$_t" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 0; }
    mv -f "$_t" "$_f" 2>/dev/null || rm -f "$_t" 2>/dev/null
    return 0
}

# Public entry point: a cached "unusable" verdict short-circuits straight to
# the caller's own nohup fallback, paying none of the checks below and none
# of the watchdog bound. Everything that used to be the whole function body
# is now _remember_detach_windows_impl; any failure it returns gets cached
# here, in the one place every failing return path already funnels through,
# rather than touching each of its own early "return 1"s individually --
# EXCEPT rc=137 (#1002 round 4): that is this function own watchdog firing
# (128+SIGKILL, from the kill -9 below), never a structural "this host can
# never do this" verdict the early "return 1"s are. One attempt happened
# to be slow -- a loaded host, not necessarily a disabled/missing WSH --
# so it earns the much shorter SLOW_TTL verdict instead (self-review
# finding: caching it the same as a structural failure over-penalizes one
# transient sample, but never caching it at all reopens the
# stall-every-save pathology for a host that is slow on every attempt,
# not just once).
#
# #1149 review: a cached "psfail" verdict does not short-circuit; it only
# tells the impl to skip PowerShell and go straight to VBScript.
_remember_detach_windows() {
    _remember_detach_windows_launcher_mode
    _REMEMBER_DETACH_SKIP_PS=0
    _REMEMBER_DETACH_WIN_VERDICT=""
    if _remember_detach_windows_cache_load; then
        [ "$_REMEMBER_DETACH_WIN_VERDICT" = "psfail" ] || return 1
        _REMEMBER_DETACH_SKIP_PS=1
    fi
    _remember_detach_windows_impl "$@"
    local _rc=$?
    if [ "$_rc" -eq 137 ]; then
        _remember_detach_windows_cache_publish_slow
    elif [ "$_rc" -ne 0 ]; then
        _remember_detach_windows_cache_publish unusable
    fi
    return "$_rc"
}

# _remember_detach_windows_launcher_mode: sets _REMEMBER_DETACH_LAUNCHER_MODE
# to "vbs" when REMEMBER_DETACH_LAUNCHER asks for VBScript only (vbs or
# vbscript, any letter case), else "default". Glob match only: bash 3.2
# has no lowercasing expansion, and #898 rules out a case statement.
_remember_detach_windows_launcher_mode() {
    local _l="${REMEMBER_DETACH_LAUNCHER:-}"
    _REMEMBER_DETACH_LAUNCHER_MODE=default
    if [[ "$_l" == [Vv][Bb][Ss] ]] || [[ "$_l" == [Vv][Bb][Ss][Cc][Rr][Ii][Pp][Tt] ]]; then
        _REMEMBER_DETACH_LAUNCHER_MODE=vbs
    fi
}

# _remember_detach_windows_wsh_disabled: true when Windows Script Host
# itself has been disabled by machine or user policy (HKLM/HKCU
# \Software\Microsoft\Windows Script Host\Settings -> Enabled=0, a
# common hardening setting -- #1104). wscript.exe does NOT fail silently
# in that case: it raises a MODAL dialog ("Windows Script Host access is
# disabled on this machine...") that stays on screen until clicked or
# this file's own watchdog kills it, recurring every 5-60 minutes
# depending on which verdict the cache below ends up publishing. Probing
# the policy first, before ever invoking wscript.exe, avoids the dialog
# outright rather than merely bounding how often it reappears.
#
# reg.exe missing (conceivable on a minimal Git Bash install) is treated
# as "can't tell" -- return 1 (not disabled) immediately and let the
# existing checks decide, same as before this function existed; this is
# a strictly additive probe, never a new way to block the hidden route.
#
# HKLM is checked before HKCU, but this function does NOT implement real
# HKLM/HKCU precedence -- it treats EITHER hive reporting Enabled=0 as
# disabled, unconditionally (#1104 review round 2). A real-world host can
# have HKLM Enabled=0 (machine policy) with HKCU Enabled=1 (the user
# re-enabled WSH for themselves); several independent, long-standing,
# non-Microsoft security/hardening sources (SANS ISC, "The 10
# Commandments for Windows") describe a documented-by-convention
# `IgnoreUserSettings` DWORD under the HKLM key that, when set to 1,
# makes the machine value override a conflicting HKCU one -- implying
# that WITHOUT it, HKCU's Enabled=1 actually wins and WSH still runs for
# that user. CONFIRMED-NOT: no Microsoft-authored documentation (current
# learn.microsoft.com, the TechNet archive Scripting Guide, or the Policy
# CSP ADMX_Scripts reference) states this precedence rule or mentions
# `IgnoreUserSettings` at all -- only that Enabled=0 can be set in either
# hive, for either scope (TechNet archive, "Disabling Windows Script
# Host", https://learn.microsoft.com/previous-versions/tn-archive/ee198684).
# Implementing the community-described precedence on unconfirmed grounds
# risks the opposite failure from #1104's own report: a WSH-working user
# silently losing the hidden route and getting the flashing console every
# save. So this function stays on the CONSERVATIVE side instead: any
# Enabled=0 anywhere skips the hidden route, even in the one case where a
# real host might have actually re-enabled WSH for that user via HKCU.
#
# MSYS2_ARG_CONV_EXCL='*' stops Git Bash's own argv-rewriting from
# turning "/v" into a path before reg.exe ever sees it. Output is
# trimmed of trailing \r (reg.exe is a native Windows tool; its output
# is CRLF) before awk looks for the "Enabled" value line.
#
# ASSUMED, not verified against a real non-English-locale Windows host
# (#1104 audit): the registry value NAME ("Enabled") and reg.exe's own
# type token ("REG_DWORD") and hex-formatted value ("0x0") are stored/
# token strings, not resource-string-translated UI text, so this
# should hold regardless of the host's display language -- but no CI
# leg runs a non-English Windows locale to confirm it.
_remember_detach_windows_wsh_disabled() {
    command -v reg.exe >/dev/null 2>&1 || return 1
    local _wsh_path _wsh_val
    for _wsh_path in 'HKLM\Software\Microsoft\Windows Script Host\Settings' \
                      'HKCU\Software\Microsoft\Windows Script Host\Settings'; do
        # #1104 review (MEDIUM): tolower($1) rather than a bare /Enabled/
        # substring match -- reg.exe value NAMES are case-insensitive, so
        # an admin-created lowercase "enabled" value still reports the
        # policy. The accepted VALUES below cover both the REG_DWORD
        # shape reg.exe prints ("0x0") and the REG_SZ shape a hardening
        # guide commonly uses instead ("0") -- WSH itself honours either
        # type for this value, so the probe must too.
        _wsh_val=$(MSYS2_ARG_CONV_EXCL='*' reg.exe query "$_wsh_path" /v Enabled 2>/dev/null \
            | tr -d '\r' | awk 'tolower($1) == "enabled" {print $NF}')
        # if/[ ] rather than a case statement: this repo's own release-tree
        # scanner (#898/#900) mis-parses `case` and blocks a release on it.
        if [ "$_wsh_val" = "0x0" ] || [ "$_wsh_val" = "0" ]; then
            return 0
        fi
    done
    return 1
}

_remember_detach_windows_impl() {
    local outfile pidfile
    outfile="$1"
    pidfile="$2"
    shift 2

    # #1132: MSYS rewrites a literal /dev/null argument to "nul" on its way
    # into wscript.exe, and lib-detach-pidwrap.sh then created a real file
    # called nul. An empty argument is never converted (and the VBS QuoteArg
    # passes it through as ""), and pidwrap treats empty as skip.
    [ "$outfile" = "/dev/null" ] && outfile=""
    [ "$pidfile" = "/dev/null" ] && pidfile=""

    local lib_dir
    lib_dir="${BASH_SOURCE[0]%/*}"
    [ "$lib_dir" = "${BASH_SOURCE[0]}" ] && lib_dir="$(pwd)"

    local vbs ps1 pidwrap
    vbs="$lib_dir/windows-hidden-run.vbs"
    ps1="$lib_dir/windows-hidden-run.ps1"
    pidwrap="$lib_dir/lib-detach-pidwrap.sh"
    [ -f "$pidwrap" ] || return 1
    command -v cygpath >/dev/null 2>&1 || return 1

    # #1149: which hidden launchers this host can reach. PowerShell goes
    # first: every wscript.exe run logs a VBScriptDeprecationAlert event,
    # and the VBSCRIPT capability is off by default from about 2027. The
    # reporter OBSERVED no console window and no Event 4096 on this route
    # (Windows 11, ~82 h, 330 launches). VBScript, the route #1002 was built
    # on, is the fallback when PowerShell is missing or its launch fails.
    # REMEMBER_DETACH_LAUNCHER: "vbs" or "vbscript", any letter case =
    # VBScript only (the opt-back); anything else or unset = PowerShell
    # first, then VBScript. A cached "psfail" verdict (see the wrapper)
    # skips PowerShell for an hour on a host where it keeps failing.
    local launcher="${_REMEMBER_DETACH_LAUNCHER_MODE:-default}"
    local have_vbs=0 have_ps=0
    if [ -f "$vbs" ] && command -v wscript.exe >/dev/null 2>&1 \
        && ! _remember_detach_windows_wsh_disabled; then
        have_vbs=1
    fi
    if [ "$launcher" != "vbs" ] && [ "${_REMEMBER_DETACH_SKIP_PS:-0}" = 0 ] \
        && [ -f "$ps1" ] && command -v powershell.exe >/dev/null 2>&1; then
        have_ps=1
    fi

    # #1146: wscript.exe reads ANY argument starting with two slashes as one
    # of its own host options (//B, //Nologo ...), rejects an unknown one and
    # shows a modal "Unknown option" dialog. Under Git Bash a UNC project dir
    # is spelled //host/share/..., so OUTFILE and PIDFILE can start with two
    # slashes. cygpath -w turns that into the backslash form, which no host
    # reads as an option. Only that form is converted: drive-letter and
    # relative paths keep the exact shape #1002 shipped. A path that cannot
    # be converted means no hidden route (the caller's nohup line runs).
    if [ "${outfile#//}" != "$outfile" ]; then
        outfile="$(cygpath -w "$outfile" 2>/dev/null)" || return 1
        [ -n "$outfile" ] || return 1
    fi
    if [ "${pidfile#//}" != "$pidfile" ]; then
        pidfile="$(cygpath -w "$pidfile" 2>/dev/null)" || return 1
        [ -n "$pidfile" ] || return 1
    fi

    local vbs_win="" ps1_win=""
    if [ "$have_vbs" = 1 ]; then
        vbs_win="$(cygpath -w "$vbs" 2>/dev/null)" || have_vbs=0
        [ -n "$vbs_win" ] || have_vbs=0
    fi
    if [ "$have_ps" = 1 ]; then
        ps1_win="$(cygpath -w "$ps1" 2>/dev/null)" || have_ps=0
        [ -n "$ps1_win" ] || have_ps=0
    fi
    [ "$have_vbs" = 1 ] || [ "$have_ps" = 1 ] || return 1

    local bash_path bash_win
    bash_path="$(command -v bash)" || return 1
    bash_win="$(cygpath -w "$bash_path" 2>/dev/null)" || return 1
    [ -n "$bash_win" ] || return 1

    # #1002 review: a call site may hand us a bare "bash" as the real
    # command's own argv[0] (session-end-hook.sh and agy-stop-hook.sh both
    # re-invoke themselves as `bash SCRIPT`, rather than exec'ing SCRIPT
    # directly the way post-tool-hook.sh does). That bareword then travels
    # through one more layer (lib-detach-pidwrap.sh's `exec "$@"`) before
    # it is ever resolved (#1002 round 2: the bash -c driver this comment
    # once described no longer exists, see the wscript.exe call below) --
    # an extra place a bare "bash" could resolve to the wrong
    # interpreter on a Windows host with WSL installed (its own bash.exe
    # launcher stub lives in System32, ahead of Git's own bin directories
    # on some PATH orderings). Resolve it ONCE, here, to the same absolute
    # path $bash_path already is, rather than trust three more PATH
    # lookups deep in a process chain this function cannot observe.
    local real_cmd=("$@")
    if [ "${real_cmd[0]}" = "bash" ]; then
        real_cmd[0]="$bash_path"
    fi

    # #1002 round 2 (release-audit v0.42.3 gate 3, trap A): the previous
    # shape built a bash -c SCRIPT whose script string embedded literal
    # double quotes (exec bash "$0" "$@" >>OUTFILE 2>&1) and handed that
    # whole string to wscript.exe as ONE argv entry. Whether a quote
    # embedded that way survives the exec->CreateProcess argv-to-command-
    # line conversion and WSH's own command-line parse was never settled
    # on a real Windows host -- CI only ever exercised a bash stub
    # standing in for wscript.exe (tests/test_windows_hidden_detach_1002.py),
    # which cannot see either side of that parse. Removing the embedded
    # quotes removes the question: OUTFILE and PIDFILE are now each their
    # own separate WScript.Arguments entry, quoted (if at all) by
    # windows-hidden-run.vbs's own QuoteArg -- the same tested,
    # CreateProcess-convention quoting every other argv entry already
    # gets -- and lib-detach-pidwrap.sh does its own redirection from
    # OUTFILE directly, rather than via a second nested bash -c. No
    # argument on this call ever carries a literal quote any more.
    #
    # #1002 round 2 (trap B): the previous shape backgrounded wscript.exe
    # itself with a trailing "&" and then unconditionally returned 0, so
    # a wscript.exe launch failure (e.g. Windows Script Host disabled)
    # was invisible to the caller -- post-tool-hook.sh's own nohup
    # fallback only fires on a non-zero return. WshShell.Run's own wait
    # flag is already False (async: it returns as soon as the real
    # command is spawned, not when it finishes), so wscript.exe's own
    # process exits almost immediately either way -- backgrounding it
    # here was never needed for responsiveness, only hid its exit
    # status. Run it in the FOREGROUND instead and let its exit status
    # become this function's own return value: non-zero when WSH itself
    # could not run the script at all, reaching the caller and
    # triggering the nohup fallback instead of a silent skip.
    #
    # #1002 round 2, live CI finding: a bare foreground call hung this
    # exact CI job on windows-latest -- WSH disabled is not guaranteed to
    # fail wscript.exe silently; it can surface as a blocking UI prompt
    # that never resolves on a headless runner, and would hang the real
    # PostToolUse hook the same way. A hard bound closes that hole.
    #
    # Implemented as a plain bash background-job-plus-watchdog pair,
    # never the external `timeout` binary: that coreutils tool is on the
    # real Windows target's own PATH (it ships with every supported
    # Windows shell this doc names), but is NOT guaranteed on the hosts
    # this function's own stub-based test suite simulates Windows on --
    # observed absent on a bare macos-latest CI image, which turned
    # "WSH is fine" into "always return 1" for every stub test on that
    # platform. `wait` and `kill` are bash builtins with no such gap.
    #
    # Bound was cut to 5s in round 3 off a 5-run sample (max 0.422s); CI
    # on this very PR showed that was not representative of a loaded
    # runner -- run #38062128176, job #114242348418 observed a HEALTHY
    # hidden-route call take 5.13s (passed) next to a sibling call that
    # took 6.03s and got killed by this watchdog (RC=137, OBSERVED, not
    # reasoned). Raised to 15s: a REASONED margin over those two data
    # points, not re-measured at this width. A disabled WSH still stalls
    # for the full bound regardless of its value -- the watchdog caps the
    # worst case, it does not represent real completion time -- and round
    # 3's own TTL cache (above) already keeps a genuinely unusable host
    # from paying this more than once per hour. #1002 round 4: a watchdog
    # kill no longer risks a double save (post-tool-hook.sh's own
    # fallback now checks PID_FILE first) or an hour of console-flashing
    # (the rc=137 cache exception above), which is what widens the room
    # to prefer a bound a loaded host can beat over a tight one.
    #
    # Overridable via _REMEMBER_DETACH_WIN_WATCHDOG_SECS so a test can
    # force a real watchdog kill deterministically, in well under a
    # second, rather than waiting out the production bound.
    local _watchdog_secs="${_REMEMBER_DETACH_WIN_WATCHDOG_SECS:-15}"
    # #1149: run each reachable launcher under the same bound, in order. A
    # non-zero exit (launcher could not run at all) moves on to the next
    # one; rc=137 (this watchdog fired) does NOT -- a killed launcher may
    # already have started the command, and a second launch would double it.
    # PowerShell is handed a placeholder for an empty OUTFILE/PIDFILE because
    # an empty argv entry is not guaranteed to survive its -File parsing;
    # lib-detach-pidwrap.sh reads the placeholder as "skip", same as empty.
    local _order="ps vbs" _step _rc=1 _ps_failed=0
    for _step in $_order; do
        if [ "$_step" = "vbs" ]; then
            [ "$have_vbs" = 1 ] || continue
            _remember_detach_windows_bounded "$_watchdog_secs" \
                wscript.exe //B "$vbs_win" "$bash_win" "$pidwrap" "$outfile" "$pidfile" "${real_cmd[@]}"
        else
            [ "$have_ps" = 1 ] || continue
            local _o="$outfile" _p="$pidfile"
            [ -n "$_o" ] || _o="@@null@@"
            [ -n "$_p" ] || _p="@@null@@"
            _remember_detach_windows_bounded "$_watchdog_secs" \
                powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$ps1_win" \
                "$bash_win" "$pidwrap" "$_o" "$_p" "${real_cmd[@]}"
        fi
        _rc=$?
        if [ "$_rc" -eq 0 ]; then
            # #1149 review: PowerShell failed and VBScript then worked --
            # remember it, so the next save does not pay for both.
            [ "$_ps_failed" = 1 ] && _remember_detach_windows_cache_publish psfail
            return 0
        fi
        [ "$_rc" -eq 137 ] && return 137
        [ "$_step" = "ps" ] && _ps_failed=1
    done
    return "$_rc"
}

# _remember_detach_windows_bounded SECS CMD...: run CMD in the foreground
# bounded by a bash watchdog (see the long comment above its caller for why
# a hard bound and why not `timeout`), returning its exit status, or 137 if
# the watchdog killed it.
_remember_detach_windows_bounded() {
    local _watchdog_secs="$1"
    shift
    "$@" >/dev/null 2>&1 &
    local wscript_pid=$!
    # The watchdog's own stdout/stderr must be redirected away from
    # whatever this function's own caller inherited (a pipe, in the test
    # suite's own subprocess.run) -- otherwise a caller reading that pipe
    # for EOF keeps blocking on it for as long as the watchdog's `sleep`
    # is still alive, even after wscript.exe itself has already exited
    # and this function has already returned the right value (observed:
    # a positive-control test timed out at exactly the watchdog's own
    # bound despite RC=0 already being in the buffered output).
    ( sleep "$_watchdog_secs"; kill -9 "$wscript_pid" 2>/dev/null ) >/dev/null 2>&1 &
    local watchdog_pid=$!
    wait "$wscript_pid" 2>/dev/null
    local wscript_rc=$?
    kill "$watchdog_pid" 2>/dev/null
    wait "$watchdog_pid" 2>/dev/null
    return "$wscript_rc"
}
