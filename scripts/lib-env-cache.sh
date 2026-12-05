#!/usr/bin/env bash
# ============================================================================
# lib-env-cache.sh — replay a completed path resolution instead of redoing it
# ============================================================================
#
# DESCRIPTION
#   `user-prompt-hook.sh` needs exactly two facts to print its line: where the
#   memory store is (REMEMBER_DIR, for the #200 capture-gap notice) and which
#   timezone to print (REMEMBER_TZ, from config.json). Deriving those runs
#   resolve-paths.sh → bootstrap-dirs.sh → log.sh: `git rev-parse`, a slug, a
#   three-layer config merge, ~19 processes measured on macOS and 27 on the
#   Windows/QEMU box in #227, where it cost a p50 of 8.7s on every prompt.
#
#   Neither fact can change while the config files that produce them do not. So
#   the hook that already paid for the answer writes it down, and the next one
#   reads it — no second resolver, and that distinction is the whole design.
#   #158 is the scar: a hook that re-derived REMEMBER_DIR its own way resolved a
#   DIFFERENT store than every other, which is split-brain memory rather than a
#   clean failure. This file never computes anything. It replays what
#   lib-memory-dir.sh and log.sh produced, or it declines and the caller runs
#   the real chain.
#
#   Every check below is a bash builtin — `[ -f ]`, `[ -O ]`, `[ -nt ]`,
#   parameter expansion, `read`. A validation step that forked would spend the
#   savings it exists to protect. The one exception (#504) is
#   `_remember_env_cache_normalize_into`'s Windows drive-letter uppercasing,
#   which forks `tr` -- but only on `OSTYPE=msys|cygwin`, and only once a
#   drive-letter pattern has actually matched, the same carve-out
#   resolve-paths.sh's own copy of this logic already makes. Everywhere else,
#   including that same function's own substitution site, `printf -v` is used
#   specifically so the key computation itself never forks a subshell.
#
# USAGE
#   source "$_HOOK_DIR/lib-env-cache.sh"
#   if _remember_env_cache_load; then
#       : # REMEMBER_DIR / REMEMBER_TZ / PROJECT_DIR / PIPELINE_DIR are set
#   else
#       source resolve-paths.sh; source bootstrap-dirs.sh; source log.sh
#       _remember_env_cache_publish
#   fi
#
# INVALIDATION
#   The cache is refused unless it is newer than all three config layers, and
#   unless CLAUDE_PROJECT_DIR / CLAUDE_PLUGIN_ROOT / HOME are the same values it
#   was written for. Editing config.json therefore takes effect on the next
#   prompt, exactly as it does today when every hook re-reads it. `-nt` against
#   a file that does not exist is true, which is the right answer: a config
#   layer that is still absent cannot have changed. Creating one makes it newer
#   than the cache, so the cache loses.
#
#   #843: `-nt` alone cannot see a layer that EXISTED at publish time and was
#   since DELETED -- deleting a file changes no mtime a `-nt` check looks at,
#   so that case would otherwise read as "fresh" forever. Each `CACHE_CONFIG`
#   value therefore carries a `1:`/`0:` prefix recording whether that layer
#   existed at publish time, and the loader rejects the cache outright if
#   today's existence does not match, regardless of what `-nt` says.
#
#   Not covered: a project that becomes (or stops being) a linked git worktree
#   while a cache is live, which would move REMEMBER_DIR. SessionStart
#   republishes unconditionally, so the window is one session.
#
# ENVIRONMENT
#   REMEMBER_ENV_CACHE=0   Disable entirely — every hook resolves from scratch.
#
# SECURITY
#   The file lives in the system temp dir, which is world-writable on Linux, and
#   it names a directory this plugin then writes memory into. It is therefore
#   read only when it is a regular file, not a symlink, and owned by the current
#   user; every line must match one known `KEY=value`, and one that does not
#   rejects the whole file rather than the line. Written 0600 via a private temp
#   file and renamed, so a reader never sees a half-written resolution.
#
# ============================================================================

[ -n "${_REMEMBER_LIB_ENV_CACHE_LOADED:-}" ] && return 0
_REMEMBER_LIB_ENV_CACHE_LOADED=1

# Sets _REMEMBER_ENV_CACHE_FILE and _REMEMBER_ENV_CACHE_PROJECT_DIR. Returns 1 when
# there is no project to key on.
#
# Keyed on the RAW CLAUDE_PROJECT_DIR when it is set, falling back to
# REMEMBER_HOOK_CWD (#469): Codex sets neither CLAUDE_PROJECT_DIR nor any
# variable this cache could key on before resolve-paths.sh runs (live-
# confirmed, #463); Gemini CLI's own bundled docs now say it DOES set
# CLAUDE_PROJECT_DIR as a compatibility alias (#456, unverified live --
# #532), so on Gemini this cache is expected to key on that directly and
# never need the fallback at all. That absence was the entire premise of
# #407/#411/#444 for Codex -- the same hosts #411/#444 gave every hook a
# REMEMBER_HOOK_CWD fallback for -- and the fallback stays correct and
# needed for Codex and any other host that genuinely leaves
# CLAUDE_PROJECT_DIR unset. Without this,
# resolve-paths.sh:270 still exports the RESOLVED CLAUDE_PROJECT_DIR before
# _remember_env_cache_publish runs, so a cache file is written every time and
# never found by _remember_env_cache_load, which runs in a fresh process
# before that export exists. The per-process pin inside the function below is
# what keeps the key stable across a call that runs before resolve-paths.sh's
# normalisation and one that runs after, WITHIN one process -- but #504 found
# that pin is not enough on its own: user-prompt-hook.sh's fast path calls
# this BEFORE resolve-paths.sh has run, in a FRESH process, so it pins the RAW
# CLAUDE_PROJECT_DIR the host set (unnormalised on Windows/Git-Bash --
# forward-slash or POSIX drive form); session-start-hook.sh's publish call
# runs AFTER resolve-paths.sh, in ITS OWN process, and pins the NORMALISED
# form resolve-paths.sh re-exported. Two different processes, two different
# strings for the same project, two different cache files -- the fast path
# can never hit what the slow path wrote. _remember_env_cache_normalize_into
# below closes that: same normalisation resolve-paths.sh's own
# _remember_normalize_win_path applies, scoped to the same `case "$OSTYPE" in
# msys|cygwin)` guard, so its BODY is a genuine no-op (no `tr` fork, no
# regex work) on every platform except the one where raw and resolved can
# actually disagree. Written into a named variable via `printf -v`, not
# printed for a caller to capture with `$( )` -- self-review on this same
# change (#511/#504, reviewed together) caught that `$(...)` forks a
# subshell for the SUBSTITUTION ITSELF regardless of what the function body
# does, which would have paid exactly the per-fork cost #511 exists to
# remove, on the fast path, on every single invocation, unconditionally on
# every platform -- not scoped to msys/cygwin the way the function body is.
# `_remember_normalize_win_path` in resolve-paths.sh keeps the older
# print-and-capture shape because that file's own callers are cold-path
# (once per hook invocation, after resolve-paths.sh has already forked far
# more than this); lib-env-cache.sh's copy exists specifically because this
# one runs on the hot path, so it gets the `_into` treatment from the start.
_remember_env_cache_normalize_into() {
    # bracket ranges below are byte-wise, not collated (#695)
    local LC_ALL=C
    local _var="$1" _in="$2" _drive="" _rest=""
    local _re='^([a-zA-Z]):[/\](.*)$'
    if [ "$OSTYPE" = msys ] || [ "$OSTYPE" = cygwin ]; then
        # First match wins and fills BASH_REMATCH: Cygwin's mount prefix
        # first (/cygdrive/c/... cannot match the MSYS form, "cygdrive" is
        # not one character), then MSYS /c/..., then C:\ or C:/.
        if [[ "$_in" =~ ^/cygdrive/([a-zA-Z])/(.*)$ ]] || [[ "$_in" =~ ^/([a-zA-Z])/(.*)$ ]] \
            || [[ "$_in" =~ $_re ]]; then
            _drive="${BASH_REMATCH[1]}"
            _rest="${BASH_REMATCH[2]}"
        fi
        if [ -n "$_drive" ]; then
            # `LC_ALL=C` on the command, not just the function's `local`:
            # `local` on a name the environment never exported leaves it
            # unexported, so the child keeps the caller's locale. On a host
            # whose language is set through LANG alone -- what setting a
            # system language actually produces -- Turkish case rules then
            # map `i` to the dotted `İ`, two bytes in a slot that holds one
            # ASCII drive letter. The `local` above still does its own job:
            # the bracket ranges bash matches itself (#695).
            _drive=$(printf '%s' "$_drive" | LC_ALL=C tr '[:lower:]' '[:upper:]')
            _rest="${_rest//\//\\}"
            printf -v "$_var" '%s:\\%s' "$_drive" "$_rest"
            return 0
        fi
    fi
    printf -v "$_var" '%s' "$_in"
}

_remember_env_cache_path() {
    # bracket ranges below are byte-wise, not collated (#695)
    local LC_ALL=C
    # Pinned once per process (#469): this function runs both BEFORE
    # resolve-paths.sh (from _remember_env_cache_load, when CLAUDE_PROJECT_DIR
    # is still unset on Codex -- and on any other host that genuinely never
    # sets it -- and REMEMBER_HOOK_CWD is the only signal; Gemini CLI's own
    # docs now say it DOES set CLAUDE_PROJECT_DIR, #456, unverified live --
    # #532, so this branch is not expected to be reached on Gemini at all)
    # and AFTER it (from _remember_env_cache_publish, by which point
    # resolve-paths.sh has exported the RESOLVED -- and on Windows/Git-Bash,
    # NORMALIZED -- CLAUDE_PROJECT_DIR). Recomputing on the second call would
    # let the now-set CLAUDE_PROJECT_DIR win over the raw REMEMBER_HOOK_CWD
    # this same invocation's earlier (failed) load call already keyed on --
    # on a platform where normalization actually changes the string (drive-
    # letter rewriting; a no-op on macOS/Linux, where raw and resolved always
    # agree), write and read would target different files, permanently,
    # exactly the #469 symptom relocated to Windows. resolve-paths.sh only
    # resolves once per hook invocation, so once a key is known in THIS
    # process it is reused rather than asked of the environment again.
    if [ -n "${_REMEMBER_ENV_CACHE_PROJECT_DIR:-}" ]; then
        return 0
    fi
    local _slug="${CLAUDE_PROJECT_DIR:-}"
    [ -n "$_slug" ] || _slug="${REMEMBER_HOOK_CWD:-}"
    [ -n "$_slug" ] || return 1
    # #504: normalise BEFORE pinning, so a raw (pre-resolve-paths.sh) and an
    # already-normalised (post-resolve-paths.sh) spelling of the same project
    # collapse to the same key. Idempotent on an already-normalised string --
    # the drive-letter regex matches a backslash-separated input just as
    # readily as a forward-slash one, and re-uppercasing an already-uppercase
    # drive letter is a no-op. `_into` (writes `_slug` directly via
    # `printf -v`), not `_slug=$(_remember_env_cache_normalize "$_slug")` --
    # see the comment above the function for why that distinction matters
    # here specifically.
    _remember_env_cache_normalize_into _slug "$_slug"
    _REMEMBER_ENV_CACHE_PROJECT_DIR="$_slug"
    _slug="${_slug//[!a-zA-Z0-9]/-}"
    # Filename length limits are real (255 bytes on most filesystems) and a deep
    # project path exceeds them. Keep the TAIL: the end of a path is what
    # distinguishes it from its siblings, and a collision only ever costs a
    # rejected cache, because the full path is stored inside and compared.
    [ "${#_slug}" -gt 120 ] && _slug="${_slug: -120}"
    _REMEMBER_ENV_CACHE_FILE="${TMPDIR:-/tmp}/remember-env-${_slug}"
    return 0
}

# _remember_env_cache_load
# On success: REMEMBER_DIR, REMEMBER_TZ, REMEMBER_PROMPT_STAMP,
# REMEMBER_SAVE_COOLDOWN, REMEMBER_DELTA_THRESHOLD, MEMORY_PROJECT_DIR,
# PROJECT_DIR, PIPELINE_DIR and REMEMBER_STORE_ROOT are set and exported,
# and the caller can skip the chain.
# On failure: nothing is set and the caller must resolve normally.
_remember_env_cache_load() {
    [ "${REMEMBER_ENV_CACHE:-1}" = "1" ] || return 1
    _remember_env_cache_path || return 1
    local _f="$_REMEMBER_ENV_CACHE_FILE"
    [ -f "$_f" ] && [ ! -L "$_f" ] && [ -O "$_f" ] && [ -r "$_f" ] || return 1

    local _line _dir="" _tz="" _mem="" _proj="" _pipe="" _stamp=""
    local _cooldown="" _delta="" _cfg_exists_raw="" _cfg_raw=""
    local _env_proj="" _env_pipe="" _env_home="" _recovery=""
    local _store_root_len="" _dir_raw="" _dir_lenpart=""
    local _cfgs=()
    while IFS= read -r _line || [ -n "$_line" ]; do
        # Python on Windows writes \r\n and a stray CR would end up inside a
        # path — the #84 class of bug, and invisible in every error message.
        _line="${_line%$'\r'}"
        [ -n "$_line" ] || continue
        # `[ ]` prefix tests, not a `case` with a catch-all `*)` arm inside
        # this loop (#898 round 7 -- that shape, nested one included, is one
        # the plugin directory's scanner holds a submission on).
        if [ "${_line#REMEMBER_DIR=}" != "$_line" ]; then
            # #1086 review (item 4): piggy-backed `<len>:` prefix recording
            # REMEMBER_STORE_ROOT's length -- see the publish side's own
            # comment for why a length, not a separate value or line.
            # Backward compatible with a cache published before this
            # existed: that shape has NO colon at all (the all-digits test
            # below also protects a Windows REMEMBER_DIR that itself starts
            # with a drive-letter colon, e.g. "C:/Users/...", where the
            # segment before the first colon is "C", not digits).
            _dir_raw="${_line#*=}"
            _dir_lenpart="${_dir_raw%%:*}"
            if [ -n "$_dir_lenpart" ] && [ "$_dir_lenpart" != "$_dir_raw" ] \
                && [[ "$_dir_lenpart" != *[!0-9]* ]]; then
                _store_root_len="$_dir_lenpart"
                _dir="${_dir_raw#*:}"
            else
                _store_root_len=""
                _dir="$_dir_raw"
            fi
        elif [ "${_line#REMEMBER_TZ=}" != "$_line" ]; then
            _tz="${_line#*=}"
        elif [ "${_line#REMEMBER_PROMPT_STAMP=}" != "$_line" ]; then
            # #1086 review: REMEMBER_RECOVERY_ENABLED used to be its OWN
            # line here -- a line every reader of this cache pays for with
            # one more `read` builtin on EVERY load, including post-tool-
            # hook.sh and user-prompt-hook.sh, neither of which ever needed
            # it (CI: ubuntu-latest 3.9, test_hot_path_cost_pin_330.py's
            # SIDECAR_READ_BUILTIN_BUDGET tripped by exactly one). Piggy-
            # backed onto this line instead, as `stamp:recovery` -- a
            # colon-delimited suffix a plain reader does not pay an extra
            # `read` for. REMEMBER_PROMPT_STAMP's own values (full/stable/
            # off, see log.sh) never contain a colon, so the split below is
            # unambiguous; a cache from a release before this suffix
            # existed has no colon at all, and the `case` below reads that
            # as "no answer" (empty _recovery) rather than misreading the
            # whole stamp value as the recovery flag.
            _stamp="${_line#*=}"
            if [ "${_stamp#*:}" != "$_stamp" ]; then
                _recovery="${_stamp#*:}"
                _stamp="${_stamp%%:*}"
            else
                _recovery=""
            fi
        elif [ "${_line#REMEMBER_SAVE_COOLDOWN=}" != "$_line" ]; then
            _cooldown="${_line#*=}"
        elif [ "${_line#REMEMBER_DELTA_THRESHOLD=}" != "$_line" ]; then
            _delta="${_line#*=}"
        elif [ "${_line#MEMORY_PROJECT_DIR=}" != "$_line" ]; then
            _mem="${_line#*=}"
        elif [ "${_line#PROJECT_DIR=}" != "$_line" ]; then
            _proj="${_line#*=}"
        elif [ "${_line#PIPELINE_DIR=}" != "$_line" ]; then
            _pipe="${_line#*=}"
        elif [ "${_line#CACHE_ENV_PROJECT_DIR=}" != "$_line" ]; then
            _env_proj="${_line#*=}"
        elif [ "${_line#CACHE_ENV_PLUGIN_ROOT=}" != "$_line" ]; then
            _env_pipe="${_line#*=}"
        elif [ "${_line#CACHE_ENV_HOME=}" != "$_line" ]; then
            _env_home="${_line#*=}"
        elif [ "${_line#CACHE_CONFIG=}" != "$_line" ]; then
            # #843: the value carries a "1:" or "0:" prefix recording whether
            # this layer existed AT PUBLISH time, before the path -- not a
            # separate header line, which would cost one more `read` builtin
            # on every load and was measured to blow the #330/#395 hot-path
            # read budget by exactly one. Splitting on the FIRST `:` is safe
            # even for a Windows path with its own drive-letter colon
            # (`C:\path`), since the prefix colon always comes first. Any
            # other shape (a cache from a release before this prefix existed,
            # or anything else unrecognised) is rejected outright -- same
            # "distrust the whole thing" rule the final `else` below applies
            # to any other unknown line.
            _cfg_raw="${_line#*=}"
            if [ "${_cfg_raw#1:}" != "$_cfg_raw" ]; then
                _cfgs[${#_cfgs[@]}]="${_cfg_raw#1:}"
                _cfg_exists_raw="${_cfg_exists_raw}1"
            elif [ "${_cfg_raw#0:}" != "$_cfg_raw" ]; then
                _cfgs[${#_cfgs[@]}]="${_cfg_raw#0:}"
                _cfg_exists_raw="${_cfg_exists_raw}0"
            else
                return 1
            fi
        else
            # An unknown line means this is not our file, or not our version
            # of it. Distrust the whole thing; the cost of being wrong is one
            # slow prompt, and the cost of guessing is memory in the wrong
            # place.
            return 1
        fi
    done < "$_f"

    [ -n "$_dir" ] && [ -n "$_proj" ] && [ -n "$_pipe" ] || return 1
    # Required, not defaulted, and that is the point (#301). The cache is
    # invalidated by config mtime, never by plugin version — so a file written
    # by the release before this key existed carries no answer for it, and
    # reading that absence as "the default" would serve a resolution that never
    # considered the option. Writers always write a value, so an empty one means
    # an older writer. Costs one slow prompt, once, at upgrade.
    [ -n "$_stamp" ] || return 1
    # Same rule, same reason (#350). post-tool-hook.sh feeds both of these
    # straight into `$(( ))` and `[ -lt ]`, so a value that is not digits is
    # not a slow answer, it is a broken one -- and log.sh, the only writer,
    # already refuses to publish anything else. A cache from a release before
    # these keys existed carries no answer for them and loses to the chain,
    # once, at upgrade.
    if [ -z "$_cooldown" ] || [[ "$_cooldown" == *[!0-9]* ]]; then return 1; fi
    if [ -z "$_delta" ] || [[ "$_delta" == *[!0-9]* ]]; then return 1; fi
    # NOT required, unlike the two scalars above (#1079): post-tool-hook.sh
    # and user-prompt-hook.sh also publish this cache file but never resolve
    # .features.recovery themselves, so a cache they wrote legitimately
    # carries no answer for it. capture-gap-check.sh's own fast path already
    # treats an empty REMEMBER_RECOVERY_ENABLED as "this cache cannot answer
    # that" and falls back to the full chain -- refusing the WHOLE cache
    # here over one field only session-start-hook.sh ever resolves would
    # break the two callers that do not.
    # Compared against the SAME identity _remember_env_cache_path just keyed
    # on (CLAUDE_PROJECT_DIR, falling back to REMEMBER_HOOK_CWD, #469) rather
    # than raw CLAUDE_PROJECT_DIR directly -- on Codex (live-confirmed,
    # #463) CLAUDE_PROJECT_DIR is unset in the fresh process reading this
    # cache, so comparing against it directly would reject every cache this
    # fallback lets the path function find, defeating the fix at this one
    # remaining line. Gemini CLI's own docs now say it DOES set
    # CLAUDE_PROJECT_DIR (#456, unverified live -- #532), in which case the
    # comparison above is against that value directly and this fallback path
    # is simply never exercised on Gemini.
    [ "$_env_proj" = "${_REMEMBER_ENV_CACHE_PROJECT_DIR:-}" ] || return 1
    [ "$_env_pipe" = "${CLAUDE_PLUGIN_ROOT:-}" ] || return 1
    [ "$_env_home" = "${HOME:-}" ] || return 1
    [ -d "$_pipe" ] || return 1

    local _cfg _cfg_exists_now=""
    for _cfg in ${_cfgs[@]+"${_cfgs[@]}"}; do
        [ -n "$_cfg" ] || continue
        # #843: -nt is only meaningful for a layer that exists right now --
        # true against an absent one, which is the right answer for a layer
        # that NEVER existed, but says nothing about a layer that existed at
        # publish time and has since been DELETED (deleting a file changes
        # no mtime -nt looks at). Build the current existence manifest here;
        # it is compared against the one recorded at publish time below,
        # after the loop, so a layer appearing or vanishing is always a miss.
        if [ -e "$_cfg" ]; then
            _cfg_exists_now="${_cfg_exists_now}1"
            # Newer config than cache — including a layer created since — wins.
            [ "$_f" -nt "$_cfg" ] || return 1
        else
            _cfg_exists_now="${_cfg_exists_now}0"
        fi
    done
    [ "$_cfg_exists_raw" = "$_cfg_exists_now" ] || return 1

    PROJECT_DIR="$_proj"
    PIPELINE_DIR="$_pipe"
    REMEMBER_DIR="$_dir"
    REMEMBER_TZ="$_tz"
    REMEMBER_PROMPT_STAMP="$_stamp"
    REMEMBER_SAVE_COOLDOWN="$_cooldown"
    REMEMBER_DELTA_THRESHOLD="$_delta"
    REMEMBER_RECOVERY_ENABLED="$_recovery"
    MEMORY_PROJECT_DIR="$_mem"
    [ -n "$MEMORY_PROJECT_DIR" ] || MEMORY_PROJECT_DIR="$_proj"
    # #1086 review (item 4): empty unless the parsed prefix named a positive
    # length -- the common case (no {slug}) publishes length 0 and this
    # stays empty, matching _set_store_root's own "emptiness is the
    # interface" contract (#297).
    REMEMBER_STORE_ROOT=""
    if [ -n "$_store_root_len" ] && [ "$_store_root_len" -gt 0 ]; then
        REMEMBER_STORE_ROOT="${_dir:0:_store_root_len}"
    fi
    export PROJECT_DIR PIPELINE_DIR REMEMBER_DIR REMEMBER_TZ MEMORY_PROJECT_DIR
    export REMEMBER_PROMPT_STAMP REMEMBER_SAVE_COOLDOWN REMEMBER_DELTA_THRESHOLD
    export REMEMBER_RECOVERY_ENABLED REMEMBER_STORE_ROOT
    return 0
}

# _remember_env_cache_publish
# Record a resolution that just completed. Never fails the caller: a hook that
# could not write a cache file has still done its actual job.
_remember_env_cache_publish() {
    [ "${REMEMBER_ENV_CACHE:-1}" = "1" ] || return 0
    # Same fallback as the key itself (#469): by the time any real caller
    # reaches here, resolve-paths.sh has already exported the resolved
    # CLAUDE_PROJECT_DIR (resolve-paths.sh:270), so this is normally
    # redundant with that export -- but requiring it directly, rather than
    # accepting REMEMBER_HOOK_CWD alone, would silently refuse to publish a
    # cache whose only identity source is REMEMBER_HOOK_CWD, defeating the
    # fix on any future caller that publishes before that export runs.
    [ -n "${CLAUDE_PROJECT_DIR:-}${REMEMBER_HOOK_CWD:-}" ] || return 0
    [ -n "${REMEMBER_DIR:-}" ] || return 0
    [ -n "${PROJECT_DIR:-}" ] || return 0
    [ -n "${PIPELINE_DIR:-}" ] || return 0
    # log.sh returns early — before it ever sets these two — on a store whose
    # logs/ dir it cannot create (#358). Two of this function's three callers
    # (user-prompt-hook.sh, post-tool-hook.sh's slow path) source log.sh with
    # stderr suppressed and call this unconditionally, so an early return left
    # both variables unset here, not merely absent from config. Defaulting them
    # below in that case would publish 120/50 as though config had said so, and
    # the load side cannot tell that apart from a real answer — both are
    # digits. Required here, not defaulted, same rule _remember_env_cache_load
    # already applies to the same two keys and for the same reason (#301):
    # skip the whole publish rather than write a cache the load side would
    # accept but is really a stand-in for a chain that never ran. A cache one
    # write cycle stale is the ordinary case anywhere in this file; a cache
    # that lies about config is the thing #358 exists to refuse.
    [ -n "${REMEMBER_SAVE_COOLDOWN:-}" ] || return 0
    [ -n "${REMEMBER_DELTA_THRESHOLD:-}" ] || return 0
    # REMEMBER_RECOVERY_ENABLED is NOT required here (#1079): only
    # session-start-hook.sh resolves .features.recovery before publishing;
    # post-tool-hook.sh and user-prompt-hook.sh publish this same cache file
    # without ever touching it, and requiring it here would silently refuse
    # every publish from those two callers. Written below piggy-backed onto
    # the REMEMBER_PROMPT_STAMP line -- empty included -- and the load side
    # already treats an empty suffix as "this cache cannot answer that
    # question" rather than as a value.
    _remember_env_cache_path || return 0

    local _f="$_REMEMBER_ENV_CACHE_FILE" _t
    # mktemp, not a PID-suffixed literal path (#429): $_f itself is built from
    # CLAUDE_PROJECT_DIR (predictable to anyone who knows the project path),
    # and appending "$$" to it is no better -- both name a path in a SHARED
    # tmp dir before this process has created anything there. The shell's `>`
    # follows a symlink when opening its target and truncates on open, before
    # a byte is written, so a symlink pre-seeded at that name would receive
    # whatever this function goes on to write. mktemp creates the file
    # atomically at an unpredictable name and already 0600 on every mktemp
    # this repo relies on (GNU and BSD/macOS alike) -- no umask needed, and no
    # trailing suffix after the X's (BSD mktemp only substitutes a run of X's
    # at the very end of the template; anything after is left literal).
    # #1079 CI evidence (windows-latest): this publish intermittently wrote
    # nothing at all even though every precondition above was satisfied and
    # a SIBLING mktemp in the same process (log.sh's own #668 flatten cache,
    # same shared tmp dir) succeeded moments earlier. A transient filesystem
    # hiccup was the REASONED (not confirmed) guess, so a short, bounded
    # retry was added here -- CI DISPROVED that guess: the next round, with
    # this retry in place, showed the IDENTICAL failure (same assertion,
    # same `systmp listing: []`). This is therefore NOT the fix for that
    # failure and must not be read as one; the real mechanism is still
    # unknown and needs a real Windows host to find. Left in place because
    # it is harmless and free on the overwhelmingly common first-try-
    # succeeds path (and a no-op on any platform that never fails here).
    _t=""
    for _ecp_try in 1 2 3; do
        _t=$(mktemp "${_f}.XXXXXX" 2>/dev/null) && break
        _t=""
    done
    [ -n "$_t" ] || return 0
    local _ecp_mem_proj="${MEMORY_PROJECT_DIR:-}" _c _e
    [ -n "$_ecp_mem_proj" ] || _ecp_mem_proj="$PROJECT_DIR"
    # #1086 review (item 4): REMEMBER_STORE_ROOT (lib-memory-dir.sh's
    # _set_store_root) was never carried by this cache at all, so
    # capture-gap-check.sh's own fast path -- the one that reads THIS cache,
    # not the one that inherits PROJECT_DIR/REMEMBER_DIR by export -- left it
    # unset, and _remember_write_slug_index's own `[ -n
    # "$REMEMBER_STORE_ROOT" ]` guard then silently no-ops for every external
    # {slug} store on a direct/standalone invocation. NOT a new line (the
    # #330/#395 hot-path read-budget reason the REMEMBER_PROMPT_STAMP
    # piggyback below already documents): by construction (_set_store_root's
    # own comment, "the data_dir template truncated at {slug}"),
    # REMEMBER_STORE_ROOT is either empty (no {slug} -- the common case this
    # cache is on the hot path for) or an exact STRING PREFIX of REMEMBER_DIR,
    # so recording its LENGTH is enough to recover it with a substring slice
    # on load, with no separate value and no delimiter that could collide
    # with the path itself -- a length is pure digits, so splitting on the
    # FIRST colon is unambiguous even for a Windows REMEMBER_DIR that itself
    # starts with a drive-letter colon ("C:/Users/..."). See
    # _remember_env_cache_load's own matching comment for the backward-
    # compatibility read of a cache published before this existed.
    local _ecp_store_root="${REMEMBER_STORE_ROOT:-}"
    {
        # One printf, which reuses its format for each KEY value pair (#898).
        # CACHE_ENV_PROJECT_DIR is the same identity the file is keyed and
        # validated on (#469), not raw CLAUDE_PROJECT_DIR: on a caller whose
        # only identity source was REMEMBER_HOOK_CWD, printing
        # CLAUDE_PROJECT_DIR here would record a value
        # _remember_env_cache_load's later comparison can never match.
        # No `:-120`/`:-50` fallback for the two thresholds -- the guard above
        # already refused to reach this line unless both were actually set by
        # log.sh, and a default at the point of writing is exactly the silent
        # stand-in #358 was filed about.
        printf '%s=%s\n' \
            CACHE_ENV_PROJECT_DIR "$_REMEMBER_ENV_CACHE_PROJECT_DIR" \
            CACHE_ENV_PLUGIN_ROOT "${CLAUDE_PLUGIN_ROOT:-}" \
            CACHE_ENV_HOME "${HOME:-}" \
            PROJECT_DIR "$PROJECT_DIR" \
            PIPELINE_DIR "$PIPELINE_DIR" \
            REMEMBER_DIR "${#_ecp_store_root}:${REMEMBER_DIR}" \
            REMEMBER_TZ "${REMEMBER_TZ:-}" \
            REMEMBER_PROMPT_STAMP "${REMEMBER_PROMPT_STAMP:-full}:${REMEMBER_RECOVERY_ENABLED:-}" \
            REMEMBER_SAVE_COOLDOWN "$REMEMBER_SAVE_COOLDOWN" \
            REMEMBER_DELTA_THRESHOLD "$REMEMBER_DELTA_THRESHOLD" \
            MEMORY_PROJECT_DIR "$_ecp_mem_proj"
        # #843: each CACHE_CONFIG value carries a "1:" or "0:" prefix
        # recording whether that layer existed RIGHT NOW (at publish time),
        # so the loader can reject a cache whose manifest no longer matches
        # -- a deleted layer changes no mtime the loader's -nt loop looks
        # at, so without this a deleted layer's value would stay in effect
        # forever. Embedded in the existing line rather than a new one: a
        # separate header line costs one more `read` builtin on every load,
        # which blew the #330/#395 hot-path read budget by exactly one when
        # tried first.
        for _c in "${PIPELINE_DIR}/config.json" "${HOME:-}/.remember/config.json" \
                  "${REMEMBER_DIR}/config.json"; do
            _e=0
            [ -e "$_c" ] && _e=1
            printf 'CACHE_CONFIG=%s:%s\n' "$_e" "$_c"
        done
    } > "$_t" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 0; }
    # Rename, so no reader ever parses a partial file and rejects a resolution
    # that was merely mid-write.
    mv -f "$_t" "$_f" 2>/dev/null || rm -f "$_t" 2>/dev/null
    return 0
}
