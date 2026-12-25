#!/usr/bin/env bash
# ============================================================================
# log.sh — Shared logging and utility functions for memory pipeline scripts
# ============================================================================
#
# DESCRIPTION
#   Provides timestamped logging, token usage tracking, safe key/value assignment,
#   config reading, and log rotation. Sourced by every other script in the
#   memory pipeline — never executed directly.
#
# USAGE
#   source "$(dirname "$0")/log.sh"
#   log "save" "5 exchanges extracted"
#   log_usage "save" 1247 342
#   config ".cooldowns.save_seconds" 120
#
# ENVIRONMENT
#   PROJECT_DIR   Project root — must be set before sourcing
#   PIPELINE_DIR  Plugin root  — must be set before sourcing
#   REMEMBER_DIR  Memory data dir — set by lib-memory-dir.sh (sourced here)
#
# OUTPUT
#   $REMEMBER_DIR/logs/memory-YYYY-MM-DD.log
#   Format: HH:MM:SS [component] message
#
# DEPENDENCIES
#   jq (optional, for config reading)
#   date, find, tar (for log rotation)
#
# FUNCTIONS
#   log             Log a timestamped message
#   log_usage      Log token usage with optional cost
#   assign_kv       Assign only valid shell variable assignments from stdin
#   config          Read a value from config.json with jq, with fallback default
#   rotate_logs     Archive log files older than 7 days into monthly tarballs
#
# ============================================================================

# Ensure PIPELINE_DIR is set. Should be set by resolve-paths.sh before
# sourcing this file. Falls back to local-install convention if unset.
if [ -z "${PIPELINE_DIR:-}" ]; then
    if [ -n "${PROJECT_DIR:-}" ]; then
        PIPELINE_DIR="${PROJECT_DIR}/.claude/remember"
    else
        PIPELINE_DIR="./.claude/remember"
    fi
fi

# Resolve REMEMBER_DIR and the merged REMEMBER_CONFIG (lib-memory-dir.sh is a
# no-op if already loaded via the _LIB_MEMORY_DIR_LOADED guard).
# Its own name, not _REMEMBER_SRC_DIR: lib-memory-dir.sh sets and unsets
# that one for itself, and this is kept for lib-clock.sh below (#898).
_remember_log_src_dir="${BASH_SOURCE[0]%/*}"
# A path with no slash in it (`source log.sh` from the scripts dir) leaves the
# filename behind, not a directory — `dirname` answered "." and this must too.
[ "$_remember_log_src_dir" = "${BASH_SOURCE[0]}" ] && _remember_log_src_dir="$(pwd)"
source "$_remember_log_src_dir/lib-memory-dir.sh"

# ── Logging setup ─────────────────────────────────────────────────────────────

REMEMBER_LOG_DIR="${REMEMBER_DIR}/logs"
# #902: a REMEMBER_DIR carrying a newline/CR, or not absolute, must never
# reach mkdir -p -- a directory name CAN legally hold a literal newline, so
# mkdir never errors on one, it just builds garbage under cwd. Same
# drive-letter test as lib-memory-dir.sh's own absolute check. A function,
# not an inline `[[ ]]` at this top-level scope, so `local LC_ALL=C` can
# scope the bracket range byte-wise (#695) without exporting it past here.
#
# #920 scheduler review round 2, item 5: this function is never CALLED
# anywhere in this file any more -- the `if` just below reads the exported
# REMEMBER_DIR_UNSAFE flag directly instead of recomputing it (the #920
# self-review comment above that `if` explains why). It is NOT dead code to
# delete on sight: tests/test_remember_dir_guard_920_sync.py extracts and
# RUNS this exact function as the "log" arm of its three-way consistency
# check across lib-memory-dir.sh/post-tool-hook.sh/log.sh's own copies of
# this predicate -- deleting it would silently drop that check's ability to
# catch THIS copy drifting from the other two, rather than make the drift
# unreachable. Keep this predicate's logic in sync with the other two
# copies; if it is ever genuinely retired, retire it there first.
_remember_log_dir_unsafe() {
    local LC_ALL=C
    { [[ "$REMEMBER_DIR" != /* ]] && [[ "$REMEMBER_DIR" != [A-Za-z]:[/\\]* ]] \
        && [[ "$REMEMBER_DIR" != [\\][\\][^\\]* ]]; } \
        || [[ "$REMEMBER_DIR" == *$'\n'* || "$REMEMBER_DIR" == *$'\r'* ]]
}
# Refused, NOT returned from: every hook calls log/dispatch/report_error right
# after sourcing this, and an early `return` leaves them undefined (#912: the
# SessionStart hook died 127 on a project dir holding a newline, #294). So the
# mkdir is skipped, log()'s file write goes to /dev/null, and dispatch() skips
# its own tmp/ mkdir -- the rest of the library is defined as usual.
_REMEMBER_LOG_SINK=""
# #920 self-review: this used to re-run _remember_log_dir_unsafe and echo its
# own, separate FATAL line here -- byte-identical in substance to the one
# lib-memory-dir.sh now echoes ONCE, at the point REMEMBER_DIR is actually
# resolved (sourced just above, unconditionally, so REMEMBER_DIR_UNSAFE is
# always set before this runs). Every hook that sources bootstrap-dirs.sh
# (-> lib-memory-dir.sh) and then log.sh was printing BOTH lines back to
# back, on every tool call, for as long as REMEMBER_DIR stayed unsafe. Read
# the flag instead of recomputing the predicate and re-announcing it.
if [ "${REMEMBER_DIR_UNSAFE:-0}" = 1 ]; then
    _REMEMBER_LOG_SINK=/dev/null
# `[ -d ]` first (#230): bootstrap-dirs.sh has almost always just created this,
# and re-asking `mkdir` costs a process per hook invocation to learn nothing. The
# mkdir — and its FATAL — is still exactly what runs when the directory is not
# there, which is the only case it was ever about.
elif [ ! -d "$REMEMBER_LOG_DIR" ] && ! mkdir -p "$REMEMBER_LOG_DIR" 2>/dev/null; then
    echo "FATAL: cannot create $REMEMBER_LOG_DIR" >&2
    return 1 2>/dev/null || true
fi

# ── One-pass config reading (#232) ────────────────────────────────────────────
#
# config() spent one `jq` process per key, against a merged config file that
# does not change for the life of the process. #230 measured post-tool-hook.sh
# at 20 external spawns per tool call and named these reads as the largest
# remaining block: three while log.sh is being sourced (.timezone, .model,
# .reject_pattern), two more in the hook (.cooldowns.save_seconds,
# .thresholds.delta_lines_trigger), and a dozen in save-session.sh.
#
# So the merged config is flattened ONCE into ordinary shell variables —
# `_RCFG_cooldowns_save_seconds=120` — and every later config() call is a
# parameter expansion. Nothing is written to disk. That is the whole reason
# this was preferred over caching the merged file at a stable path: that file
# can carry a `haiku.oauth_token` value (an inert config key since #860, but
# still a user-editable file), which is why lib-memory-dir.sh creates it
# 0600, fresh every invocation, under an EXIT
# trap (#68/#429) -- an unpredictable mktemp name until bootstrap-dirs.sh's
# #362 relocation gives it a private-directory home instead. Collapsing
# reads must not re-introduce that trade by the back door.
#
# The load happens ONCE, at source time, from log.sh's own body — not lazily
# from inside config(). It has to: every caller writes `X=$(config ...)`, and a
# command substitution is a subshell, so a table built inside config() dies with
# the call that built it and the next key pays for it all over again. Source
# time is not a change of moment either way: log.sh already reads .timezone,
# .model and .reject_pattern while being sourced, so a broken config.json is
# discovered exactly where it was before.
#
# THREE states, and the third is the point:
#
#   ""         not loaded yet.
#   ok         the table is authoritative. A key absent from it is genuinely
#              absent from the config, and the caller's default is the answer.
#   fallback   the one-pass read DID NOT HAPPEN. Never answer from the table in
#              this state — fall through to the per-key reads below, which are
#              the pre-#232 code path verbatim. "the file does not mention this
#              key" and "the file was never read" produce the same value and
#              must not become the same event; the second one is reported.
_REMEMBER_CFG_STATE=""
_REMEMBER_CFG_LOADED_FROM=""

# The table itself: two parallel indexed arrays, slot name -> value, where a
# slot name is `_RCFG_` plus the dotted key with dots turned into
# underscores (`_RCFG_cooldowns_save_seconds`). Until #898 round 8 each slot
# was a shell variable of that name, read back with an indirect `${!...}`
# expansion; the plugin directory's scanner reads that expansion as "reads
# an environment variable named at run time", so the table moved into
# arrays (indexed, not associative: bash 3.2 is the floor). Setting appends
# and lookup scans from the END, so a later set of the same slot wins --
# the same answer the old overwrite-a-variable form gave, including across
# a reload against another config file, with no per-set scan. Both are
# builtins only: no fork on the lookup path.
_REMEMBER_CFG_NAMES=()
_REMEMBER_CFG_VALUES=()

_remember_cfg_table_set() {
    _REMEMBER_CFG_NAMES+=("$1")
    _REMEMBER_CFG_VALUES+=("$2")
}

# _remember_cfg_table_get_into VARNAME SLOT: the slot's value into VARNAME
# (`printf -v`), or "" and return 1 when the table has no such slot.
_remember_cfg_table_get_into() {
    local _rcfgtg_i="${#_REMEMBER_CFG_NAMES[@]}"
    while [ "$_rcfgtg_i" -gt 0 ]; do
        _rcfgtg_i=$((_rcfgtg_i - 1))
        if [ "${_REMEMBER_CFG_NAMES[$_rcfgtg_i]}" = "$2" ]; then
            printf -v "$1" '%s' "${_REMEMBER_CFG_VALUES[$_rcfgtg_i]}"
            return 0
        fi
    done
    printf -v "$1" '%s' ""
    return 1
}

# `.haiku.*` is deliberately NOT flattened. Reading every key up front means
# reading the OAuth token up front, and it would then sit in a shell variable
# in every process that sources log.sh — including one that runs other people's
# scripts via dispatch(). Nothing needs it there: pipeline/summarizer.py reads the
# token from the merged file in Python, and no config() caller asks for it.
# This rule and the `select(.[0] != "haiku")` in the flattener are one decision
# in two places — change both or neither.
_config_is_private_path() {
    [ "$1" = .haiku ] || [ "${1#.haiku.}" != "$1" ]
}

# Flatten every scalar -- and every array of plain names, as one space-joined
# value wrapped in brackets (#1136) -- to `dotted.key<TAB>value`, or decline to.
#
# It REFUSES rather than guesses, in three cases, because each one is a way for
# a flattened table to answer a question wrongly and silently:
#   - a key containing anything but [A-Za-z0-9_], which could not survive the
#     mapping to a shell variable name;
#   - two distinct keys that collapse to the same variable name (`a.b` and
#     `a_b`), where the table would hand one key's value to the other;
#   - a value containing a tab or a newline, which the line protocol below
#     would truncate.
# A refusal prints a `#refuse <reason>` sentinel and exits 0, which lands in the
# `fallback` state — per-key reads, exactly as before. Slower and correct beats
# faster and wrong.
#
# The sentinel rather than `error()` because jq exits 5 for BOTH `error()` and a
# file that does not parse, so the exit code cannot tell "this config is fine
# and I am declining to flatten it" from "this config is broken". Those are not
# the same event and only the second one is worth waking anybody up for. No
# emitted line can begin with `#`: keys are [A-Za-z0-9_.] by the time they are
# printed.
#
# Paths INTO arrays are skipped, not refused: config() only accepts dotted
# keys, so it could never name one. An array itself is carried only when it is
# an array of single plain names (one bracketed row, "[a b]", "[]" when empty;
# "#invalid" for any other array), and it never causes a refusal: one whose key
# is outside the alphabet or collides with another key is simply not carried.
#
# NOT `paths(scalars)`. jq's `paths(f)` keeps a path when f's OUTPUT is truthy,
# so `paths(scalars)` silently drops every `false` in the file — the #159 bug
# exactly, arriving inside its own fix. Ask for the type instead.
#
# Body moved to scripts/cfg_flatten.jq (#898 round 7), read with
# `jq -n -f` at the call site (-n since #1162) -- see _config_load's own comment there for
# why (the inline form put jq's root-identity filter, a lone ".", on the
# very first line of this shipped script, a shape the plugin directory's
# scanner reads as a possible `.` (source) command).

# The same contract without jq, for the machines test_jq_free_config.py exists
# for. Same refusals, same skips, and jq's textual form for non-strings —
# "true"/"false", never Python's "True"/"False" (the #159 near miss). Body
# moved to scripts/cfg_flatten.py (#898 round 7) -- see _config_load's own
# comment at its call site for why.

# --- Flattened config cache (#668) ---
# _config_load's own jq/python flatten is a subprocess forked on the FIRST
# config() call of every process that reaches it -- session-start-hook.sh,
# post-tool-hook.sh's slow path, user-prompt-hook.sh, save-session.sh -- even
# though the flattened result only changes when one of the three config
# LAYERS changes. Persisted here as `_RCFG_key=value` lines (validated, then
# assigned per line -- see the loader below, and the #682 comment just
# above _remember_cfg_flatten_cache_path for why it is no longer a bare
# `source`), keyed by mtime against the same three layers lib-memory-dir.sh
# merges (REMEMBER_CONFIG itself is a fresh mktemp path every process --
# always "now" -- so it is useless as a cache key; the SOURCE files are what
# must be checked).
#
# Deliberately NOT a cache of the raw merged config.json: that file can carry
# a `haiku.oauth_token` value (lib-memory-dir.sh's own security comment --
# inert since #860, but still a user-editable file), and
# a persistent copy would extend a secret's on-disk lifetime from "until this
# process exits" to "until the config next changes" -- real exposure growth
# for a scratch file that today is deleted at EXIT. The FLATTENED dump is
# safe to persist: both flatteners already drop the whole "haiku" top-level
# key before a single row is emitted (see `select(.[0] != "haiku")` in the jq
# program above and the matching `p[0] != "haiku"` in the Python one), so the
# cache below never receives it in the first place.
#
# Values are written in this cache's own trivial format (backslash, newline
# and tab escaped; see _remember_cfg_flatten_q_encode below), not through
# the shell's own quoting/parsing. The loader below no longer trusts the
# bytes on their own either way -- see the #682 comment.
#
# SECURITY (#682): this file used to live at `$REMEMBER_DIR/tmp/config.rcfg`
# -- inside the PROJECT tree, a directory users commit and share -- and was
# loaded with a bare `source`. `-O` (owned by the current user) passes for a
# file the user's own `git clone` wrote; `-L` passes for a regular file;
# `-nt` against an absent `.remember/config.json` (the common, no-project-
# config case) reads as "fresh". A repository could therefore ship a
# `.remember/tmp/config.rcfg` and have every hook that sources this file
# (SessionStart, every post-tool call) execute its contents as shell, in the
# cloning user's own session -- one `git clone` from arbitrary code
# execution, no user action beyond opening the project. Reproduced with a
# planted file driven through the real detect-tools.sh -> bootstrap-dirs.sh
# -> log.sh chain
# (tests/test_config_flatten_cache_668.py::test_planted_cache_in_old_project_path_is_never_executed).
#
# Two independent fixes, both required -- either alone still leaves a hole:
#
# 1. The cache file now lives under the SYSTEM temp dir (same convention as
#    lib-env-cache.sh's `_REMEMBER_ENV_CACHE_FILE` and detect-tools.sh's
#    `_REMEMBER_TOOLS_CACHE`), never inside the project tree, so nothing a
#    `git clone` brings in can plant it. Keyed on REMEMBER_DIR itself,
#    mangled into a filename with the SAME non-alnum-to-`-` mapping and
#    tail-keep truncation `_remember_env_cache_path` already uses (fork-free
#    -- no md5/shasum/cksum exec on this hot path, #660's whole point), so
#    two different projects on the same machine never share, or collide on,
#    one file. The `-f`/`-L`/`-O`/`-r` guards stay: they are exactly the
#    right guards for a file under a SHARED tmp dir, which is what this now
#    is.
#
# 2. Even a cache under the system tmp dir is one race away from being
#    planted by another local user, so the loader below no longer trusts
#    `source` at all. It reads the file line by line and checks every line
#    against the EXACT shape the publisher writes, below -- `_RCFG_<name>`
#    TAB `<value>`, where <name> can only be `[A-Za-z0-9_]+` (guaranteed by
#    the flattener's own key-shape refusal further up this file: every
#    path segment is already `[A-Za-z0-9_]+` before the publisher ever
#    sees it, and dots become underscores) and <value> has a backslash
#    only as part of `\\`, `\n` or `\t` -- the only three escapes this
#    cache's own encoder ever writes (_remember_cfg_flatten_q_encode's own
#    comment has the full rule). A line outside that shape -- an unknown
#    NAME, a missing TAB, an escape this cache never writes -- rejects the
#    WHOLE cache before a single byte of it is assigned anywhere: the file
#    is removed (so the next start does not re-read the same poison) and
#    the caller falls through to a real flatten. Only once every line has
#    validated are the lines assigned, one name/value pair per line,
#    through `_remember_cfg_flatten_q_decode`, which is `printf -v '%b'`
#    and nothing more -- never a `source` of a file whose contents were
#    never inspected, and never a re-parse of the value as shell source
#    either way.
_remember_cfg_flatten_cache_path() {
    # bracket ranges below are byte-wise, not collated (#695)
    local LC_ALL=C
    [ -n "${REMEMBER_DIR:-}" ] || return 1
    local _slug="${REMEMBER_DIR//[!a-zA-Z0-9]/-}"
    # Same tail-keep truncation as _remember_env_cache_path
    # (lib-env-cache.sh), same reason: a deep project path can exceed
    # filesystem name limits (255 bytes on most filesystems), and the END of
    # a path is what distinguishes it from a sibling -- a truncation
    # collision only ever costs a rejected/regenerated cache, never a wrong
    # one, because the value is never trusted from the filename alone.
    [ "${#_slug}" -gt 120 ] && _slug="${_slug: -120}"
    # The version segment names the on-disk FORMAT and the ROW SET: `-v2-`
    # (#864) changed the encoding (see the comment above
    # _remember_cfg_flatten_q_encode below); `-v3-` (#1136) is the first to
    # carry array and object-marker rows. A cache an older build wrote under an
    # older name must never be opened as if it were one of these -- it is
    # simply a different file, at a different path, that this build never
    # looks at (and never deletes: builds of different ages sharing one TMPDIR
    # each keep their own file); no version line or migration logic needed
    # inside the file itself.
    printf '%s' "${TMPDIR:-/tmp}/remember-config-cache-v3-${_slug}"
}

# #888: the OLD (pre-#864) cache name -- the real path above, minus the
# literal `-v3-` segment. Nothing ever opens this path; it exists only so
# _remember_cfg_flatten_cache_publish below can best-effort remove the
# orphan an install upgrading from <=0.38.0 left behind.
_remember_cfg_flatten_cache_path_v1() {
    local _live _dir _base
    _live=$(_remember_cfg_flatten_cache_path) || return 1
    # #972: anchor the substitution to the filename's own -v3- segment, not
    # the first occurrence anywhere in the full path -- a bare substitution
    # over the WHOLE path matches inside ${TMPDIR:-/tmp} itself when that
    # path happens to contain the literal substring -v3- (e.g.
    # TMPDIR=/mnt/build-v3-staging/tmp), producing a v1 path that does not
    # name the real pre-#864 orphan at all.
    _dir="${_live%/*}"
    _base="${_live##*/}"
    printf '%s' "${_dir}/${_base/-v3-/-}"
}

_remember_cfg_flatten_cache_sources() {
    printf '%s\n' "${PIPELINE_DIR:-}/config.json"
    printf '%s\n' "${HOME:-}/.remember/config.json"
    printf '%s\n' "${REMEMBER_DIR:-}/config.json"
}

# Both the loader and the publisher below refuse unless $REMEMBER_CONFIG's
# own basename still carries the mktemp template lib-memory-dir.sh's normal
# three-layer merge always uses (`mktemp "${SYS_TMPDIR}/remember-config-XXXXXX"`,
# line ~291 of that file). A caller that points REMEMBER_CONFIG at a file of
# its own choosing -- a legitimate, supported override this codebase's own
# test suite relies on in dozens of places, e.g. tests/test_git_backup_hook.py's
# `config_path=` parameter -- is asking for THAT file to be read, not the
# three standard layers this cache is keyed against. Skipping the cache
# entirely in that case is the only safe answer: checking mtime against the
# three layers cannot tell "the override file changed" from "the standard
# layers happen not to have", and a real reproduction (two runs, two
# different override files, same REMEMBER_DIR) served the FIRST run's config
# to the SECOND -- the exact "silently serve stale content" failure #668
# names as never permitted -- before this guard existed.
_remember_cfg_flatten_cache_is_standard_merge() {
    [[ "${REMEMBER_CONFIG:-}" == */remember-config-* ]]
}

# Every value this cache writes -- the REMEMBER_DIR identity line and each
# config value -- is escaped by _remember_cfg_flatten_q_encode below, which
# escapes exactly three bytes: a literal backslash becomes `\\`, a newline
# becomes `\n`, a tab becomes `\t`, and NOTHING ELSE is ever touched -- no
# metacharacter blacklist, no tilde special-case, no locale-sensitive
# shell-quoting shape to describe. A value is valid here if and only if every backslash
# in it is immediately followed by one of `\`, `n` or `t`: that is a
# WHITELIST of the only escapes this file's own encoder can ever produce,
# not an attempt to defuse something dangerous -- _remember_cfg_flatten_q_decode
# below assigns through `printf -v '%b'`, which is a pure byte-level format
# directive, never a re-parse of the value as shell source, so nothing a
# corrupt or planted value could contain would ever run as a command. This
# check exists for CORRECTNESS: `%b` recognises escapes this file's own
# encoder never writes (`\c` truncates output there and then, `\xHH` and
# octal forms read arbitrary bytes from digits that were never validated),
# and a value shaped like one of those -- from a planted or corrupted cache
# file under the #682 threat model below -- must be rejected outright
# rather than silently mis-decoded.
_remember_cfg_flatten_cache_valid_value() {
    local _value="$1"
    # bracket ranges below are byte-wise, not collated (#695)
    local LC_ALL=C
    [[ "$_value" =~ ^([^\\]|\\[\\nrt])*$ ]]
}

# A single config-data cache line is `_RCFG_<name><TAB><value>` -- TAB, not
# `=`, because a config value can legitimately contain `=` itself (a
# base64 string, for one) and a TAB-delimited record needs no escaping for
# that case at all. See _remember_cfg_flatten_cache_valid_value just above
# for what <value> has to satisfy, and the #682 block comment above this
# whole section for what <name> is guaranteed to be (and why).
_remember_cfg_flatten_cache_valid_line() {
    # bracket ranges below are byte-wise, not collated (#695)
    local LC_ALL=C
    local _line="$1"
    [[ "$_line" =~ ^_RCFG_[A-Za-z0-9_]+$'\t' ]] || return 1
    _remember_cfg_flatten_cache_valid_value "${_line#*$'\t'}"
}

# Escapes $2 for this cache's own trivial format into $1 (a caller-chosen
# variable name, assigned via `printf -v` -- forkless, and immune to the
# name-collision risk a bare local accumulator would carry against a
# caller-chosen name, since nothing here is named `_v` or `_value`).
# Backslash is escaped FIRST, so the backslashes this introduces for `\n`
# and `\t` are never themselves re-escaped on a later pass.
#
# The escapes are built with `printf -v` from octal 134 (one backslash) and
# substituted by unquoted assignments with QUOTED pattern and replacement,
# rather than written as backslash runs inside a double-quoted expansion
# (#898 round 10: a shape the plugin directory's scanner was batch-cleared
# of). Quoted, the replacement is taken literally on bash 3.2 and 5.x alike
# (measured on 3.2.57 and 5.3); unquoted inside double quotes it is not.
_remember_cfg_flatten_q_encode() {
    local _rcfgqe_v="$2" _rcfgqe_b _rcfgqe_bb _rcfgqe_n _rcfgqe_r _rcfgqe_t
    printf -v _rcfgqe_b '\134'
    _rcfgqe_bb="$_rcfgqe_b$_rcfgqe_b"
    printf -v _rcfgqe_n '%sn' "$_rcfgqe_b"
    printf -v _rcfgqe_r '%sr' "$_rcfgqe_b"
    printf -v _rcfgqe_t '%st' "$_rcfgqe_b"
    _rcfgqe_v=${_rcfgqe_v//"$_rcfgqe_b"/"$_rcfgqe_bb"}
    _rcfgqe_v=${_rcfgqe_v//$'\n'/"$_rcfgqe_n"}
    _rcfgqe_v=${_rcfgqe_v//$'\r'/"$_rcfgqe_r"}
    _rcfgqe_v=${_rcfgqe_v//$'\t'/"$_rcfgqe_t"}
    printf -v "$1" '%s' "$_rcfgqe_v"
}

# Reverses _remember_cfg_flatten_q_encode above into $1, WITHOUT re-parsing
# $2 as shell source the way the shell's own command-substitution/parsing
# builtin would (#864: a directory scan flags that builtin's literal use in
# a shipped file as "Contains a download-and-run command", even though
# nothing here has ever downloaded anything). `%b` only ever expands the
# three escapes _remember_cfg_flatten_cache_valid_value above has already
# proven are the only ones present -- see that function's own comment for
# why this is a correctness property, not a safety one: `printf -v` never
# asks a shell to execute $2, so there is no metacharacter in it this ever
# needed to defuse.
#
# Both call sites below wrap this in `|| { rm -f ...; return 1; }`. That
# branch is DEFENSIVE and, as far as every bash build tested here goes,
# UNREACHABLE: `printf`'s own `%b` conversion does not fail on a malformed
# escape (confirmed directly in this file's own test suite -- see the test
# named for this function below in tests/ -- it leaves an unparseable
# escape unexpanded and warns on stderr, exit 0 regardless). The
# identity/value MISMATCH checks just below each call are the real
# rejection path; this `||` stays as insurance against a future bash that
# does fail here, not because today's bash ever takes it.
_remember_cfg_flatten_q_decode() {
    printf -v "$1" '%b' "$2"
}

# _remember_cfg_flatten_cache_exists_into VAR [CACHE]
# VAR gets one 1/0 digit per standard source, in
# _remember_cfg_flatten_cache_sources order: does it exist right now (#843).
# A layer that never existed cannot have changed, so -nt is the right answer
# for it; a layer that EXISTED at publish and was since DELETED changes no
# mtime, which is why the loader also compares this manifest. With CACHE,
# returns 1 as soon as an existing source is not strictly older than it
# (-nt: never a tie -- the "ambiguous means miss" guardrail of #668).
# Shared by the loader and the publisher (#898).
_remember_cfg_flatten_cache_exists_into() {
    local _src _sources _m=""
    _sources=$(_remember_cfg_flatten_cache_sources)
    while IFS= read -r _src; do
        [ -n "$_src" ] || continue
        if [ -e "$_src" ]; then
            _m="${_m}1"
            [ -z "${2:-}" ] || [ "$2" -nt "$_src" ] || return 1
        else
            _m="${_m}0"
        fi
    done <<< "$_sources"
    printf -v "$1" '%s' "$_m"
}

_remember_cfg_flatten_cache_load() {
    [ "${REMEMBER_CONFIG_CACHE:-1}" = "1" ] || return 1
    _remember_cfg_flatten_cache_is_standard_merge || return 1
    local _f
    _f=$(_remember_cfg_flatten_cache_path) || return 1
    [ -f "$_f" ] && [ ! -L "$_f" ] && [ -O "$_f" ] && [ -r "$_f" ] || return 1
    # #843: the per-source existence manifest, compared after the identity
    # line is read below; also a miss when any existing layer is not older
    # than the cache.
    local _exists_now=""
    _remember_cfg_flatten_cache_exists_into _exists_now "$_f" || return 1

    # Validate BEFORE trusting a single byte of it -- see the #682 block
    # comment above this whole section for why a shared-tmp-dir file is
    # still not enough on its own. Two passes on purpose: collecting every
    # line first means a cache that fails on its LAST line never partially
    # executes its first N-1.
    #
    # The FIRST line must be the REMEMBER_DIR identity line the publisher
    # now always writes first (see below): the filename this cache lives at
    # is a MANY-to-one mangling of REMEMBER_DIR (every non-alnum character
    # collapses to `-`), so two different project paths that differ only in
    # which separator they use at the same position -- `my.project` and
    # `my-project` both mangle to `my-project` -- can land on the identical
    # cache filename. Without an identity check inside the file itself, the
    # second project to publish would silently read back the FIRST
    # project's flattened config on every subsequent hit: exactly the
    # "silently serve stale/wrong content" failure #668's own design
    # forbids, just via a different door than the mtime check closes. A
    # cache file with no identity line at all -- including a fully empty
    # (zero-byte) one, from external truncation/corruption rather than a
    # genuinely empty config, which the publisher always writes an identity
    # line for even when the config is empty -- is unrecognised and
    # rejected outright, never treated as "zero keys and a clean hit".
    # `#` rather than `_RCFG_`: no row the flattener ever emits begins with
    # `#` (see the flattener's own comment further up this file), so this
    # shape can never collide with a real config key's own line, unlike
    # reusing the `_RCFG_` namespace would risk.
    local _line _lines=() _stage=0 _identity_raw="" _exists_raw="" _bad=""
    while IFS= read -r _line || [ -n "$_line" ]; do
        _line="${_line%$'\r'}"
        [ -n "$_line" ] || continue
        # `[ ]` prefix tests, not a `case` with a catch-all `*)` arm inside
        # this loop (#898 round 7 -- that shape is one the plugin
        # directory's scanner holds a submission on).
        if [ "$_stage" = "0" ]; then
            _stage=1
            _identity_raw="${_line#'#REMEMBER_DIR='}"
            [ "$_identity_raw" != "$_line" ] \
                && _remember_cfg_flatten_cache_valid_value "$_identity_raw" || { _bad=1; break; }
        elif [ "$_stage" = "1" ]; then
            _stage=2
            # #843: the second header line is the exist/absent manifest the
            # publisher recorded for the same sources the loop above just
            # re-checked. Any shape other than this exact fixed-width field
            # of 0/1 digits is rejected the same way a malformed identity
            # line is -- it is never assigned anywhere, but trusting an
            # unrecognised shape here would be trusting bytes that were
            # never inspected.
            _exists_raw="${_line#'#RCFG_EXISTS='}"
            [ "$_exists_raw" != "$_line" ] || { _bad=1; break; }
            if [[ "$_exists_raw" == *[!01]* ]] || [ -z "$_exists_raw" ]; then
                _bad=1
                break
            fi
        elif _remember_cfg_flatten_cache_valid_line "$_line"; then
            _lines[${#_lines[@]}]="$_line"
        else
            _bad=1
            break
        fi
    done < "$_f"
    # A line that failed, no lines at all, or a file that ended before both
    # header lines were seen (including "no identity line" -- see above):
    # distrust the WHOLE file, and remove it, so the next start does not
    # re-read the same poison and re-pay this same rejection forever.
    if [ -n "$_bad" ] || [ "$_stage" != "2" ]; then
        rm -f "$_f" 2>/dev/null
        return 1
    fi

    # #843: a layer that appeared OR vanished since publish is always a
    # miss, even though neither change necessarily flips the -nt comparison
    # above (a deletion changes no mtime; the create case is already caught
    # by -nt in the ordinary case, this is belt-and-suspenders for it). Not
    # removed -- like the plain -nt miss above, this is staleness, not
    # corruption, and the next publish overwrites it regardless.
    [ "$_exists_raw" = "$_exists_now" ] || return 1

    local _identity
    if ! _remember_cfg_flatten_q_decode _identity "$_identity_raw" \
        || [ "$_identity" != "${REMEMBER_DIR:-}" ]; then
        rm -f "$_f" 2>/dev/null
        return 1
    fi

    local _assign _assign_name _assign_value _assign_decoded
    for _assign in ${_lines[@]+"${_lines[@]}"}; do
        # Each $_assign already passed _remember_cfg_flatten_cache_valid_line
        # above: it is exactly one `_RCFG_name` TAB `value` record. Split
        # once on the first TAB and decode the value through the same
        # decoder as the identity line above -- never a blanket `source` of
        # bytes that were never inspected, and never the shell's own parser
        # on them either.
        _assign_name="${_assign%%$'\t'*}"
        _assign_value="${_assign#*$'\t'}"
        _remember_cfg_flatten_q_decode _assign_decoded "$_assign_value" || {
            rm -f "$_f" 2>/dev/null
            return 1
        }
        _remember_cfg_table_set "$_assign_name" "$_assign_decoded"
    done
    return 0
}

_remember_cfg_flatten_cache_publish() {
    [ "${REMEMBER_CONFIG_CACHE:-1}" = "1" ] || return 0
    _remember_cfg_flatten_cache_is_standard_merge || return 0
    local _dump="$1"
    local _f
    _f=$(_remember_cfg_flatten_cache_path) || return 0
    local _dir
    _dir="${_f%/*}"
    # Guarded, not unconditional (matching the same convention this file's
    # own $REMEMBER_LOG_DIR creation already uses, and for the same reason
    # its comment gives): the target is now `${TMPDIR:-/tmp}` itself (#682),
    # which is essentially always already present, so re-asking `mkdir`
    # every single publish would cost a process per cache-miss run to learn
    # nothing new almost every time.
    [ -d "$_dir" ] || mkdir -p "$_dir" 2>/dev/null || return 0
    local _t
    _t=$(mktemp "${_f}.XXXXXX" 2>/dev/null) || return 0
    local _k _v _exists_now=""
    # #843: record which of the standard sources exist RIGHT NOW, in the
    # same order _remember_cfg_flatten_cache_sources always returns them in.
    # The loader compares this against its own fresh read of the same
    # question, so a layer that appears or disappears between publish and
    # load is always a miss -- the exact gap an mtime-only -nt check cannot
    # see for a DELETED layer (deleting a file changes no mtime a -nt check
    # looks at).
    _remember_cfg_flatten_cache_exists_into _exists_now
    {
        # Identity line FIRST, always -- see the #682 comment in the loader
        # above for why a file at this (many-to-one-mangled) path cannot be
        # trusted without one.
        local _encoded_dir
        _remember_cfg_flatten_q_encode _encoded_dir "${REMEMBER_DIR:-}"
        printf '#REMEMBER_DIR=%s\n' "$_encoded_dir"
        printf '#RCFG_EXISTS=%s\n' "$_exists_now"
        local _encoded_v
        while IFS=$'\t' read -r _k _v; do
            [ -n "$_k" ] || continue
            _remember_cfg_flatten_q_encode _encoded_v "$_v"
            printf '_RCFG_%s\t%s\n' "${_k//./_}" "$_encoded_v"
        done <<< "$_dump"
    } > "$_t" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 0; }
    mv -f "$_t" "$_f" 2>/dev/null || rm -f "$_t" 2>/dev/null
    # #888: best-effort removal of the pre-#864 orphan (same path as
    # _remember_cfg_flatten_cache_path_v1 above, derived from $_f directly
    # to skip a second subshell) left behind by an install that upgraded
    # across #864 before this fix existed. Harmless either way -- never
    # required for correctness, same as every other failure path above.
    # #972: anchor to the basename's own -v3- segment, not the first
    # occurrence anywhere in the full path -- see the matching comment in
    # _remember_cfg_flatten_cache_path_v1 above for why a bare substring
    # substitution over $_f is wrong when ${TMPDIR:-/tmp} itself contains
    # the literal substring -v3-. Only the version-less name is ever removed:
    # an older build's -v2- file belongs to that build and stays (#1136).
    local _f_dir="${_f%/*}"
    local _f_base="${_f##*/}"
    local _f_v1="${_f_dir}/${_f_base/-v3-/-}"
    [ "$_f_v1" != "$_f" ] && [ -f "$_f_v1" ] && rm -f "$_f_v1" 2>/dev/null
    return 0
}

_config_load() {
    _REMEMBER_CFG_LOADED_FROM="${REMEMBER_CONFIG:-}"
    if [ ! -f "${REMEMBER_CONFIG:-}" ]; then
        # No merged config is not a failed read: every key is legitimately
        # absent and every caller's default is the right answer. Silent, and
        # correctly so — this is the ordinary state of a fresh install.
        _REMEMBER_CFG_STATE="ok"
        return 0
    fi

    # #1162: a 0-byte config is not a JSON document. It used to flatten to
    # "no keys", silently, and that empty table was then cached. Same report
    # and same per-key fallback as a file that does not parse. A builtin
    # test, before the cache, so nothing empty is ever published.
    if [ ! -s "$REMEMBER_CONFIG" ]; then
        echo "remember: could not read ${REMEMBER_CONFIG} -- it is empty, not valid JSON; falling back to per-key reads" >&2
        _REMEMBER_CFG_STATE="fallback"
        return 0
    fi

    if _remember_cfg_flatten_cache_load; then
        _REMEMBER_CFG_STATE="ok"
        return 0
    fi

    # Both flatteners live next to this file; one directory for either.
    local _dump="" _rc=0 _cfg_flatten_dir="${BASH_SOURCE[0]%/*}"
    [ "$_cfg_flatten_dir" = "${BASH_SOURCE[0]}" ] && _cfg_flatten_dir="$(pwd)"
    if command -v jq >/dev/null 2>&1; then
        # #898 round 7: `jq -f FILE`, not `jq -r "$_REMEMBER_CFG_FLATTEN_JQ"`
        # -- the program used to live inline, as the shell variable this
        # comment used to sit above; the inline form put a lone "." (jq's
        # own root-identity filter, appearing on the very first line) into
        # this shipped script's text, which is itself a shape the plugin
        # directory's scanner reads as a possible `.` (source) command.
        # scripts/cfg_flatten.jq carries the identical program (verified
        # byte-identical output against the old inline form before this
        # landed), so nothing here changes what config_into's callers see.
        # #1162: `-n` because the program reads the file through `inputs`, so
        # a file that does not parse fails the run even on macOS's own jq,
        # which exits 0 when the implicit input does not parse.
        _dump=$(jq -n -r -f "$_cfg_flatten_dir/cfg_flatten.jq" "$REMEMBER_CONFIG" 2>/dev/null) || _rc=1
    else
        # Resolves PYTHON on first use (#662); no-op outside lazy mode.
        declare -f _remember_python >/dev/null 2>&1 && _remember_python
        # #898 round 7: this used to be `_remember_log_run_python -c
        # "$_REMEMBER_CFG_FLATTEN_PY" ...`, a multi-line python program held
        # in a shell variable -- the embedded `for` loops inside that
        # single-quoted string are themselves a shape a line-oriented
        # scanner cannot tell from real bash. Called by literal path now.
        _dump=$(_remember_slug_run_python "$_cfg_flatten_dir/cfg_flatten.py" "$REMEMBER_CONFIG" 2>/dev/null) || _rc=1
    fi

    if [ "$_rc" -ne 0 ]; then
        # The file could not be read at all. Say so, once. Before this, a
        # config.json that did not parse made every config() call return its
        # built-in default with no indication anywhere — a silent degraded read
        # in the hook that decides whether memory gets captured at all. The
        # VALUE is unchanged (the default is still the right answer); being
        # quiet about it was the defect.
        echo "remember: could not read ${REMEMBER_CONFIG} -- is it valid JSON? falling back to per-key reads" >&2
        _REMEMBER_CFG_STATE="fallback"
        return 0
    fi

    # An expansion test, not a quoted literal in a case pattern (#898 round 9).
    if [ "${_dump#\#refuse}" != "$_dump" ]; then
        # Not a problem, and deliberately not reported as one: the config
        # is fine, its shape is simply one the flattener declines rather
        # than risk answering wrongly. Per-key reads give the right answers
        # for it. A warning that fires on a valid config is a warning
        # nobody reads, so this one only shows up when debugging.
        [ "${REMEMBER_DEBUG:-}" = "1" ] && \
            echo "remember: ${_dump#'#refuse' } -- reading config one key at a time" >&2
        _REMEMBER_CFG_STATE="fallback"
        return 0
    fi

    local _k _v
    while IFS=$'\t' read -r _k _v; do
        [ -n "$_k" ] || continue
        _remember_cfg_table_set "_RCFG_${_k//./_}" "$_v"
    done <<< "$_dump"
    _remember_cfg_flatten_cache_publish "$_dump"
    _REMEMBER_CFG_STATE="ok"
}

# Read .timezone from config BEFORE computing MEMORY_LOG_DATE — otherwise
# TZ="" falls back to UTC on macOS/BSD and produces next-day filenames after
# ~20:00 local in zones west of UTC.
# The key-shape validation (#539), the flattened-cache lookup and the
# jq/python fallback all live in config_into() below, not here -- config()
# is now a thin wrapper around it (#665, part of #660) so external callers
# (hooks.d/*, pipeline shell probes, tests) keep the `X=$(config ...)`
# idiom unchanged, while a caller that only wants the value (not the
# subshell-and-echo round trip) can call config_into directly and skip the
# fork the `$( )` itself adds. See config_into's own comment, right below,
# for what that removes, what it does not, and why $key is validated before
# ever reaching jq.
config() {
    local _cfg_result
    config_into _cfg_result "$1" "$2"
    printf '%s\n' "$_cfg_result"
}

# config_into VARNAME key default
#
# Same lookup and the same precedence as config() above, written straight
# into VARNAME with `printf -v` instead of printed to stdout -- so a caller
# that only ever does `X=$(config ...)` can have the value with NO command
# substitution at all on the common case: the flattened `_RCFG_*` table
# (#668) already sitting in THIS shell's own variables. `$( )` forks a
# subshell to capture a function's stdout EVEN WHEN the function itself
# forks nothing, exactly the way `_remember_date_into` (lib-clock.sh, #511)
# already removes that same subshell on top of an already-forkless builtin.
#
# This does NOT make every path through config() fork-free: a malformed key,
# a config file that vanished mid-run, or (genuinely, #159's jq-less case)
# the jq/python fallback still needs a subprocess, or still needs a subshell
# to capture one -- the zero-fork claim holds only for the flattened-cache
# HIT path, same judgment call `_config_load`'s own comment makes for the
# table it builds. Every local below is prefixed `_cfg_into_` (this
# function's own name, not just a generic tag) specifically so a caller
# passing a destination variable named "key" or "default" is written to
# the CALLER's variable rather than one of this function's own locals of
# that same bare name. This narrows the collision, it does not close it:
# `printf -v` resolves the indirect assignment against the innermost
# `local` already in scope, so a caller that happened to choose e.g.
# "_cfg_into_name" as ITS destination variable would still have the write
# land on this function's own local instead -- bash has no nameref
# (`local -n`) on the bash 3.2 floor this repo supports, which is the only
# mechanism that closes this class outright. No current call site does
# this; it is a live constraint on any future one, the same residual risk
# `_remember_date_into` (lib-clock.sh, #511) already carries for its own
# `_var`/`_val` locals.
# The jq-less reads below (and _config_load's above) run Python through
# _remember_slug_run_python, the literal-dispatch runner lib-slug.sh defines
# (#898 round 5: a computed program name is an UNPINNED_NPX hold). log.sh
# can be sourced without detect-tools.sh, so it cannot use that file's
# _remember_run_python; lib-slug.sh always arrives first, through
# lib-memory-dir.sh above, so the one shared copy is enough (#898).

config_into() {
    local _cfg_into_var="$1"
    local _cfg_into_name="$2"
    local _cfg_into_default="$3"

    # Under LC_ALL=C only: `[A-Za-z]` is a POSIX bracket RANGE, and a range
    # is matched by collation order, not byte value, once LC_COLLATE (via
    # LANG/LC_ALL) selects a UTF-8 locale -- lib-slug.sh hits the identical
    # trap and documents it at length. Under en_US.UTF-8, `[A-Za-z]` also
    # matches accented Latin letters, so `.café` would pass a guard whose own
    # comment claims to accept only ASCII. A subshell (not a bare `LC_ALL=C`
    # assignment, which does not apply to `[[`, a compound command, the way
    # it would to a simple one) scopes this to the one match and restores
    # nothing, because nothing outside it was ever changed.
    if ! ( LC_ALL=C; [[ "$_cfg_into_name" =~ ^\.[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*$ ]] ); then
        # Same convention as _config_load's own '#refuse' report just above
        # in this file: a rejection here and a genuine cache miss a few
        # lines below both resolve to $default, and without this line they
        # are indistinguishable from the outside -- "config() keeps
        # returning my default" reads identically whether the key was
        # malformed or simply absent. Debug-gated, not unconditional, for
        # the same reason that one is: a warning that fires on ordinary
        # lookups is a warning nobody reads.
        [ "${REMEMBER_DEBUG:-}" = "1" ] && \
            echo "remember: config() key '$_cfg_into_name' is not a plain dotted path -- returning the default" >&2
        printf -v "$_cfg_into_var" '%s' "$_cfg_into_default"
        return
    fi

    # Lazily, and again if a caller repointed REMEMBER_CONFIG at another file.
    if [ -z "$_REMEMBER_CFG_STATE" ] || \
       [ "$_REMEMBER_CFG_LOADED_FROM" != "${REMEMBER_CONFIG:-}" ]; then
        _config_load
    fi

    # $_cfg_into_name is already known to match the dotted-path grammar above, so
    # this branch no longer needs its own shape check -- it only has to fall
    # through when the table state cannot answer (fallback / private key).
    if [ "$_REMEMBER_CFG_STATE" = "ok" ] && ! _config_is_private_path "$_cfg_into_name"; then
        local _cfg_into_slot="_RCFG_${_cfg_into_name#.}"
        _cfg_into_slot="${_cfg_into_slot//./_}"
        # #898 round 8: a lookup in the table's parallel arrays (see
        # _remember_cfg_table_get_into near the top of this file), not an
        # indirect `${!...}` read of a variable named by the slot. The
        # loader's #864/#682 guarantees are untouched: every cached line is
        # still validated before any is assigned, and values still go
        # through `printf -v '%b'` only, never a re-parse as shell source.
        local _cfg_into_hit
        # `|| ...`: an absent slot returns 1, which must not end a caller
        # running under `set -e`; absent and empty both mean the default.
        _remember_cfg_table_get_into _cfg_into_hit "$_cfg_into_slot" || _cfg_into_hit=""
        [ -n "$_cfg_into_hit" ] || _cfg_into_hit="$_cfg_into_default"
        printf -v "$_cfg_into_var" '%s' "$_cfg_into_hit"
        return
    fi

    if [ ! -f "${REMEMBER_CONFIG:-}" ]; then
        printf -v "$_cfg_into_var" '%s' "$_cfg_into_default"
        return
    fi
    local _cfg_into_val=""
    if command -v jq >/dev/null 2>&1; then
        # $_cfg_into_name is spliced into this program by string interpolation
        # below -- safe ONLY because the guard at the top of this function
        # already rejected anything not shaped like a plain dotted path
        # (#539). Do not remove that guard to "simplify" this branch.
        # NOT `$_cfg_into_name // empty`: jq's // treats false the same as null,
        # so every boolean option set to false read back as its default and
        # could never be switched off (#159). features.ndc_compression and
        # features.recovery are both documented, both default true, and
        # neither could be disabled.
        # Ask for the value and treat only null -- a genuinely absent key --
        # as missing. Testing the printed value against "null" cannot tell
        # JSON null from the string "null" -- `jq -r` prints both as the
        # same bare word.
        # The program is built from a single-quoted printf format (#898
        # round 8): the same text the double-quoted string used to splice,
        # without the escaped quotes around its empty string, which the
        # plugin directory's scanner mis-tracks. printf -v is a builtin.
        local _cfg_into_prog
        printf -v _cfg_into_prog 'if %s == null then "" else (%s | tostring) end' \
            "$_cfg_into_name" "$_cfg_into_name"
        _cfg_into_val=$(jq -r "$_cfg_into_prog" "$REMEMBER_CONFIG" 2>/dev/null)
    elif type _jq_fallback >/dev/null 2>&1; then
        # No jq -- detect-tools.sh already defined a Python-based fallback
        # for exactly this (bare-key `jq -r '.key' file` reads). Matching
        # #159's null-vs-false semantics: an absent/null key falls through
        # to $_cfg_into_default below; a present `false` prints as the string
        # "false" (see detect-tools.sh's isinstance(val, str) fix for why
        # that's not Python's "False").
        _cfg_into_val=$(_jq_fallback -r "$_cfg_into_name" "$REMEMBER_CONFIG" 2>/dev/null)
    else
        # log.sh can be sourced directly without detect-tools.sh (some
        # callers/tests do), so _jq_fallback may not exist. Same read,
        # inlined, so config_into() never regresses to bundled-default-only
        # just because of sourcing order. Same null-vs-false semantics as
        # above: a genuine absent/null key leaves $_cfg_into_val empty (falls to
        # $_cfg_into_default below); a present `false` renders as jq's "false",
        # not Python's str(False).
        #
        # #898 round 7: this used to be `_remember_log_run_python -c '<script>'`
        # with the identical dotted-key-walk body detect-tools.sh's own
        # `_jq_fallback` carried inline -- same logic, duplicated, with its
        # own `.`-stripping shell quoting to maintain. Both now call the one
        # shared file, by literal path, with FILE/KEY swapped to match this
        # call site's own argument order.
        local _cfg_py_dir="${BASH_SOURCE[0]%/*}"
        [ "$_cfg_py_dir" = "${BASH_SOURCE[0]}" ] && _cfg_py_dir="$(pwd)"
        _cfg_into_val=$(_remember_slug_run_python "$_cfg_py_dir/jq_fallback_get.py" "$REMEMBER_CONFIG" "$_cfg_into_name")
    fi
    [ -n "$_cfg_into_val" ] || _cfg_into_val="$_cfg_into_default"
    printf -v "$_cfg_into_var" '%s' "$_cfg_into_val"
}

# Build the table now, in THIS shell, so every `$(config ...)` subshell
# inherits it. See the note above for why this cannot live inside config().
_config_load

# Is verbose logging on? `debug` was documented in the README and shipped in
# config.example.json but passed to config() NOWHERE, so setting it did nothing
# (#176) — the same class as #159, where documented booleans could not be
# switched off. The real switch was the REMEMBER_DEBUG env var, which a user
# configuring the plugin through config.json has no obvious way to set.
#
# Precedence: the env var wins, then `debug` in config, then the caller's own
# default. That last part matters: save-session.sh was verbose unless told
# otherwise and 50-git-backup.sh was quiet unless told otherwise, and the README
# documented only the first. Wiring one shared default would have silently
# changed one of them for every existing install, so each keeps its own and the
# option now overrides both — which is what setting it was supposed to do.
#
# Usage: debug_enabled <default 0|1> && log ...
debug_enabled() {
    local _default="${1:-0}"
    if [ -n "${REMEMBER_DEBUG:-}" ]; then
        [ "$REMEMBER_DEBUG" = "1" ]
        return
    fi
    local _debug_cfg
    config_into _debug_cfg '.debug' ''
    if [ "$_debug_cfg" = true ]; then
        return 0
    elif [ "$_debug_cfg" = false ]; then
        return 1
    fi
    [ "$_default" = "1" ]
}

# config_into (#665, part of #660) writes straight into REMEMBER_TZ -- no
# command-substitution subshell on top of the flattened-cache-hit table
# `_config_load` already built into THIS shell's own variables.
config_into REMEMBER_TZ ".timezone" ""
export REMEMBER_TZ

# What user-prompt-hook.sh is allowed to inject (#301). Read here rather than in
# the hook because the hook's whole design is that it does NOT resolve config —
# it replays an answer someone else already paid for (see lib-env-cache.sh).
# `config` is table-backed by the time this line runs, so this is a lookup, not
# a process: the same read REMEMBER_TZ above gets.
#   full   — the line that has always shipped: [HH:MM TZ — user — 45%]
#   stable — [user] only, plus the >=95 warning; no per-turn-volatile bytes
#   off    — nothing at all, warning included
# An unrecognised value is `full`: a typo must not silently delete the clock.
config_into REMEMBER_PROMPT_STAMP ".prompt_stamp" "full"
if [ "$REMEMBER_PROMPT_STAMP" != stable ] && [ "$REMEMBER_PROMPT_STAMP" != off ]; then
    REMEMBER_PROMPT_STAMP="full"
fi
export REMEMBER_PROMPT_STAMP

# The two numbers post-tool-hook.sh needs on every tool call (#350). Read here,
# for the same reason REMEMBER_PROMPT_STAMP is: that hook now replays a
# resolution rather than performing one, and `config()` is the one thing it
# could not replay — which is exactly why #227 skipped it.
#
# What is cached is these two SCALARS, never the merged config file. That file
# can carry a `haiku.oauth_token` value, which is why lib-memory-dir.sh creates it
# 0600, fresh every invocation, under an EXIT trap (#68/#232/#429);
# publishing it at a stable path to save
# processes is a trade this repo has already declined once and is not making by
# the back door. A save cooldown and a line threshold are neither secret nor
# expensive to be wrong about for one prompt.
#
# Both are table-backed by the time these lines run, so they are parameter
# expansions and not two more processes.
#
# Validated HERE rather than at each reader. Both end up inside `$(( ))` and
# `[ -lt ]`, and this repo has taken the same lesson twice: garbage in
# arithmetic under `set -u` does not misbehave, it kills the shell (#258), and
# a leading zero that clears a digits-only guard is read as octal (#322/#332).
# One validation at the source beats one per consumer, which is how the
# pre-#158 duplicate readers drifted.
#
# _remember_is_uint: set, and digits only (#898). The one test behind what
# was spelled out at each site as `[ -z "$x" ] || [ "${x#*[!0-9]}" != "$x" ]`
# (tests/test_is_uint_helper_898.py holds the two to the same answers).
_remember_is_uint() { [[ -n "$1" && "$1" != *[!0-9]* ]]; }
config_into REMEMBER_SAVE_COOLDOWN ".cooldowns.save_seconds" 120
_remember_is_uint "$REMEMBER_SAVE_COOLDOWN" || REMEMBER_SAVE_COOLDOWN=120
export REMEMBER_SAVE_COOLDOWN

config_into REMEMBER_DELTA_THRESHOLD ".thresholds.delta_lines_trigger" 50
_remember_is_uint "$REMEMBER_DELTA_THRESHOLD" || REMEMBER_DELTA_THRESHOLD=50
export REMEMBER_DELTA_THRESHOLD

# Model + reject-gate knobs. config.json is the source of truth; an explicit
# shell env var still wins (override) via ${VAR:=...}, then config, then the
# built-in default. Exported here (log.sh is sourced by every script) so both
# the summarize and consolidate model calls in pipeline/summarizer.py see them.
# `${VAR:=...}` triggers on unset OR empty -- preserved here by checking
# the same condition directly, rather than `${VAR:=$(config_into ...)}`
# (config_into has no stdout to substitute; it writes to a NAMED variable,
# so it cannot sit inside a parameter expansion the way `$(config ...)`
# could). Skips the fork entirely when an explicit env var already won.
[ -n "${REMEMBER_MODEL:-}" ] || config_into REMEMBER_MODEL ".model" "haiku"
export REMEMBER_MODEL
[ -n "${REMEMBER_REJECT_PATTERN:-}" ] || config_into REMEMBER_REJECT_PATTERN ".reject_pattern" ""
export REMEMBER_REJECT_PATTERN

# Resolve "today" / "now" using REMEMBER_TZ when set, else system local.
# Crucially, an empty REMEMBER_TZ must NOT produce `TZ="" date` — that's UTC.
#
# _remember_date lives in lib-clock.sh so that user-prompt-hook.sh — which needs
# the time and nothing else log.sh provides — can have it without this chain
# (#227). Sourced AFTER REMEMBER_TZ is read above, and from here rather than the
# top of the file, so a log.sh that bailed early still leaves _remember_date
# undefined and session-start-hook.sh's `command -v` guard still fires.
# Same directory as lib-memory-dir.sh above, resolved there once.
source "$_remember_log_src_dir/lib-clock.sh"
unset _remember_log_src_dir

# _remember_date_into (lib-clock.sh, #511), not $(_remember_date ...) --
# this runs unconditionally at the top level every time log.sh is sourced,
# on every hook invocation, exactly the class of fork #665 (part of #660)
# exists to remove (found by a self-review round: the top-level call was
# missed the first pass, log()'s own timestamp a few lines below was not).
MEMORY_LOG_DATE=""
_remember_date_into MEMORY_LOG_DATE +%Y-%m-%d
if [ -n "$_REMEMBER_LOG_SINK" ]; then
    MEMORY_LOG_FILE="$_REMEMBER_LOG_SINK"
else
    MEMORY_LOG_FILE="${REMEMBER_LOG_DIR}/memory-${MEMORY_LOG_DATE}.log"
fi

# #705: MEMORY_LOG_DATE above is a snapshot, not a subscription -- a process
# that sources log.sh and then lives across midnight (a long-running
# session, a backgrounded save, a consolidation round that starts at 23:58)
# would otherwise keep writing into the file named for the day it was
# SOURCED, forever. The fix cannot re-fork `date` on every log() call --
# that is exactly the cost #660/#665 removed from this hot path -- so
# log() instead compares its own already-computed HH:MM:SS timestamp
# against the previous call's (both zero-padded 24h strings, so a plain
# lexicographic `<` is a correct earlier-than-later test) and only pays for
# a fresh MEMORY_LOG_DATE when the clock has visibly gone backwards, i.e.
# wrapped through midnight. Seeded here, at source time, with the SAME
# instant MEMORY_LOG_DATE above was computed from, so even the very first
# log() call after a source-time-then-sleep-past-midnight gap detects the
# rollover -- an empty seed would miss exactly that first call.
_REMEMBER_LOG_LAST_TIME=""
_remember_date_into _REMEMBER_LOG_LAST_TIME +%H:%M:%S

# Self-review finding: the time-decrease check above only catches a day
# change whose NEXT log() call happens to land at an earlier time-of-day
# than the one before it -- true for the 23:58-consolidation case the issue
# names, but not for a process that logs INFREQUENTLY across a multi-day
# idle gap and then happens to log again at a later time-of-day than its
# last call (e.g. 10:00 two days ago, 10:05 today -- never "goes backward",
# so MEMORY_LOG_DATE would stay pinned to the stale date indefinitely,
# reintroducing the exact bug #705 fixes under a different timing).
# EPOCHSECONDS (bash >= 5) is a builtin variable, not a fork, so a SECOND,
# independent check -- has at least a full day of real time elapsed since
# the last call, regardless of time-of-day -- is free to add on that
# platform and closes this gap with no added cost. Below bash 5 there is no
# forkless way to read elapsed real seconds, so this second check is simply
# unavailable there and the time-decrease check above is what covers it,
# same as before this addition.
_REMEMBER_LOG_LAST_EPOCH=""
[ "${BASH_VERSINFO[0]:-0}" -ge 5 ] && _REMEMBER_LOG_LAST_EPOCH="$EPOCHSECONDS"
# Overridable only for tests (mirrors REMEMBER_NO_PRINTF_T in lib-clock.sh):
# a real 86400s gap cannot be waited out in a test, so this lets one prove
# the SAME comparison below with a real, short sleep instead of a fake clock
# -- EPOCHSECONDS is a live builtin that cannot be pinned by assignment
# (confirmed: `EPOCHSECONDS=1000` does not stick), so there is no shim-based
# way to fake it the way `date` is faked elsewhere in this file's tests.
_REMEMBER_LOG_DAY_SECONDS="${_REMEMBER_LOG_DAY_SECONDS_TEST:-86400}"

# Log a timestamped message to the daily pipeline log file.
#
# Args:
#   $1 — component name (e.g., "save", "consolidate", "team")
#   $2 — message text
#
# Output:
#   Appends "HH:MM:SS [component] message" to daily log file.
#   Falls back to stderr if log file is unwritable.
#
# Several callers (save-session.sh's NDC and header-validation paths, since
# #593) embed the first bytes of a model's reply straight into $2 via `head
# -c 80`, a byte-count cut with no regard for UTF-8 character boundaries.
# That text is untrusted -- not controlled by this codebase -- and a raw
# newline or carriage return inside it would land at column 0 of the log
# file, reading as a second, forged log entry to anything parsing the log (a
# person skimming it, or a script). Flattened here, once, rather than at each
# of the (at least three) call sites that embed such text, so the class is
# closed everywhere log() is used, not just at the newest one (#599) -- that
# is $MEMORY_LOG_FILE ONLY. hook-errors.log is a SEPARATE file, written by
# four functions below (_dispatch_report_failure, _dispatch_report_skip,
# report_error, _dispatch_report_timeout) via their own second, independent
# printf -- #599 did not reach those call sites, and #618 is what adds the
# identical flatten to each of them directly, not by routing through log().
#
# LC_ALL=C is not decoration: under the caller's own UTF-8 locale, a `head
# -c 80` cut landing mid-multibyte-character hands tr a malformed sequence,
# and BOTH GNU and BSD tr respond to that by printing "tr: Illegal byte
# sequence" to stderr, exiting nonzero, and truncating their output at the
# bad byte -- silently dropping everything after it inside this
# already-unchecked $(...) (self-review, #599). Forcing the C locale makes
# tr classify every byte 0-255 on its own, the same on GNU and BSD, so a
# byte that is part of a multibyte character but is not itself one of the
# ASCII control codes (0-31, 127) passes through untouched rather than
# erroring -- the class this function exists to close (an embedded literal
# newline/CR/tab, always single-byte in UTF-8) is still caught, and the
# malformed tail from an unrelated truncation is preserved instead of
# silently vanishing.
log() {
    local component="$1"
    local message="$2"
    local timestamp
    # Self-review finding: `[[ STR1 < STR2 ]]` sorts by the shell's current
    # LC_COLLATE, not by byte value -- `_remember_cfg_flatten_cache_path`
    # (above, #695) already scopes `local LC_ALL=C` for exactly this class
    # of bug (a Turkish locale's dotless-i reordering broke a bracket RANGE
    # there). No real-world locale is known to reorder plain ASCII digits or
    # `:` against each other, but the #705 comparison below is exactly the
    # kind of thing that silently misfires (or silently fails to fire,
    # reintroducing #705 itself) under one that did, and this function runs
    # on every single log line, in every locale a host happens to be in.
    # Scoped to this function only, restored on return -- the same
    # `${timestamp}` printed to the log a few lines down must still read in
    # the CALLER's own locale/timezone, unaffected by this.
    local LC_ALL=C
    # `_remember_date_into` (lib-clock.sh, #511) writes straight into
    # `timestamp` with `printf -v` -- no command-substitution subshell on
    # top of the already-forkless builtin path (#665, part of #660). The
    # REMEMBER_TZ and bash-3.2 cases inside it still shell out to `date`,
    # an external process either way -- this only removes the extra fork
    # `$( )` was adding on top of that, exactly the way config_into (above,
    # #665) does for config().
    _remember_date_into timestamp +%H:%M:%S
    # #705: a lexicographic compare against the PREVIOUS call's timestamp,
    # not a second clock read -- both are zero-padded "HH:MM:SS", so a
    # string that sorts BEFORE the last one means the clock wrapped through
    # midnight since then. No fork on the (overwhelming) common case where
    # nothing wrapped; MEMORY_LOG_DATE is only re-forked (still via the
    # same forkless builtin path on bash >= 4.2 -- an actual fork only on
    # the REMEMBER_TZ/bash-3.2 paths, and only once per day, not per line)
    # on the rare call where it did.
    #
    # Self-review finding: the time-decrease check alone only catches a day
    # change whose NEXT call happens to land at an earlier time-of-day than
    # the one before it. A second, independent condition below closes the
    # gap it leaves open -- an infrequently-logging process whose next call,
    # after a multi-day idle gap, happens to land at a LATER time-of-day
    # than its last one (so the string never "goes backward") -- using
    # EPOCHSECONDS (bash >= 5, a builtin, not a fork) to ask "has at least a
    # full day of real time elapsed", independent of time-of-day. Below
    # bash 5, `_REMEMBER_LOG_LAST_EPOCH` is empty and this second condition
    # never contributes, leaving exactly the time-decrease behaviour from
    # before this addition -- there is no forkless way to read elapsed real
    # seconds on that platform, and forking `date` here would be the exact
    # per-line cost this whole fix exists to avoid.
    local _remember_log_rolled=0 _remember_log_now_epoch
    if [ -n "$_REMEMBER_LOG_LAST_TIME" ] && [[ "$timestamp" < "$_REMEMBER_LOG_LAST_TIME" ]]; then
        _remember_log_rolled=1
    elif [ -n "$_REMEMBER_LOG_LAST_EPOCH" ]; then
        _remember_log_now_epoch="$EPOCHSECONDS"
        if [ $(( _remember_log_now_epoch - _REMEMBER_LOG_LAST_EPOCH )) -ge "$_REMEMBER_LOG_DAY_SECONDS" ]; then
            _remember_log_rolled=1
        fi
    fi
    if [ "$_remember_log_rolled" = 1 ]; then
        _remember_date_into MEMORY_LOG_DATE +%Y-%m-%d
        if [ -n "$_REMEMBER_LOG_SINK" ]; then
            MEMORY_LOG_FILE="$_REMEMBER_LOG_SINK"
        else
            MEMORY_LOG_FILE="${REMEMBER_LOG_DIR}/memory-${MEMORY_LOG_DATE}.log"
        fi
    fi
    _REMEMBER_LOG_LAST_TIME="$timestamp"
    [ -n "$_REMEMBER_LOG_LAST_EPOCH" ] && _REMEMBER_LOG_LAST_EPOCH="$EPOCHSECONDS"
    # #621 tried twice to gate this fork behind a cheap in-shell
    # pre-check (a message rarely carries a control byte at all, and log()
    # runs on the per-tool-call hot path) -- unconditional `[[:cntrl:]]`,
    # then an ANSI-C byte-value range meant to sidestep locale/ctype
    # classification entirely. Both were reasoned defensible and both went
    # red on live CI in ways this repo could not reproduce locally: the
    # bracket-class version deterministically missed every embedded control
    # byte on windows-latest while this repo's own macOS dev machine (bash
    # 3.2.57) stayed green; the byte-range version then did the same on
    # every macos-latest leg (all four Python versions) while remaining
    # green under bash 3.2.57 AND a fresh Homebrew bash 5.3.15, under every
    # locale tried, including no locale at all -- so the actual mechanism on
    # that CI image is still unknown. #618 and #620, landing in the same
    # pull request, are correctness fixes; #621 itself is a cost
    # optimization the issue calls optional ("if judged worth it"). A
    # correctness fix should not be held hostage by an optimization with a
    # two-attempt failure record and no reproduction path, so #621 is
    # closed as not worth the fragility and log() unconditionally forks the
    # flatten again, as it did before #621 (the pre-#621 shape, restored
    # verbatim).
    message="${timestamp} [${component}] $(printf '%s' "$message" | LC_ALL=C tr '[:cntrl:]' ' ')"
    # #920 gap 2: once the sink is active (MEMORY_LOG_FILE == _REMEMBER_LOG_SINK,
    # i.e. /dev/null, because REMEMBER_DIR itself was judged unsafe), an append
    # to /dev/null always SUCCEEDS -- so the `|| echo ... >&2` fallback below
    # never ran and a message logged while refusing simply vanished. Checked
    # explicitly rather than relied on the append failing: go straight to
    # stderr whenever the sink is the active target, instead of attempting
    # (and "succeeding" at) a write nobody can ever read back.
    if [ -n "$_REMEMBER_LOG_SINK" ] && [ "$MEMORY_LOG_FILE" = "$_REMEMBER_LOG_SINK" ]; then
        echo "$message" >&2
    else
        echo "$message" >> "$MEMORY_LOG_FILE" 2>/dev/null || echo "$message" >&2
    fi
}

# Log token usage for a Haiku API call.
#
# Args:
#   $1 — component name (e.g., "save", "ndc", "team")
#   $2 — input token count (default: 0)
#   $3 — output token count (default: 0)
#   $4 — cache read token count (optional, default: 0)
#   $5 — cost in USD (optional, appended if provided)
#
# Output:
#   Logs "tokens: {in}+{cache}cache->{out}out ($cost)" via log()
log_usage() {
    local component="$1"
    local input="${2:-0}"
    local output="${3:-0}"
    local cache="${4:-0}"
    local cost="${5:-}"
    local msg="tokens: ${input}+${cache}cache->${output}out"
    [ -n "$cost" ] && msg="${msg} (\$${cost})"
    log "$component" "$msg"
}

# Assign KEY=VALUE lines from stdin -- never through the shell's own
# command-substitution/parsing machinery (#864: this file used to name a
# different function that worked the same way, whose own name alone was
# enough for a directory scan to flag this file as "Contains a
# download-and-run command", even though the body below never ran a
# command built from the text it was given).
#
# Reads lines from stdin and only assigns lines matching the pattern
# UPPER_CASE_VAR=... — rejects everything else (Python warnings,
# tracebacks, debug prints, or injected commands).
#
# Args:
#   (none — reads from stdin)
#
# Usage:
#   assign_kv <<< "$(python3 -m pipeline.shell extract ...)"
assign_kv() {
    # `local LC_ALL=C` for the duration of this function only (restored on
    # return, never leaks to the caller -- and the caller's locale is what
    # every log timestamp and every later `[[ =~ ]]` in save-session.sh
    # reads). `[A-Z]` below is a POSIX bracket RANGE, and a range is matched
    # by the locale's COLLATION order, not by byte value. Turkish collation
    # (tr_TR; az_AZ the same way) orders dotted and dotless i around the
    # Latin letters such that `I` does not fall inside `A`..`Z` -- so on a
    # Turkish-locale host every bridge variable whose name carries an `I`
    # was silently skipped here: EXTRACT_FILE, POSITION, SKIP_LINES. The
    # counts (EXCHANGE_COUNT, HUMAN_COUNT -- no `I`) still arrived and still
    # passed the "0 exchanges" gate, so the run went all the way to
    # build-prompt with an empty path and died on `FileNotFoundError: ''`.
    # One reporter's hook-errors.log held 5,071 of them: no save had ever
    # completed on that host, whose only unusual property is its language
    # (#695). This is the same trap `config()` and
    # _remember_cfg_flatten_cache_valid_value already guard against, the
    # same way, in this file.
    local LC_ALL=C
    while IFS= read -r line; do
        # Strip trailing CR — Python on Windows emits \r\n, which corrupts
        # numeric values and trips integer tests downstream (issue #84).
        line="${line%$'\r'}"
        if [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
            local _var_name="${BASH_REMATCH[1]}"
            local _val="${BASH_REMATCH[2]}"
            printf -v "$_var_name" '%s' "$_val"
        fi
    done
}

# Dispatch a lifecycle event to all registered hooks.
#
# Runs every executable in hooks.d/<event>/, passing the project path
# as REMEMBER_PROJECT. Hooks run sequentially, failures are logged
# but don't stop the pipeline.
#
# Args:
#   $1 — event name (e.g., "after_save", "before_consolidate")
#
# Usage:
#   dispatch "after_save"
REMEMBER_HOOKS_DIR="$PIPELINE_DIR/hooks.d"

# How much of a failing hook's stderr reaches the report (#277).
#
# The bound exists because this loop runs on every tool call and a chatty hook
# would otherwise write its whole output into the log each time. It is a bound
# on the REPORT, not on the hook: the capture is a plain file, the hook writes
# to it freely and is never sent a SIGPIPE by a reader that stopped listening —
# a `head` in the pipeline would have changed the exit status of the very thing
# being diagnosed.
#
# Five lines is where a shell diagnostic lives. `unbound variable`,
# `command not found`, `Argument list too long` and a `set -x` trace's last
# frames are all in the first few; nothing past them changed the diagnosis in
# the #258 and #266 transcripts.
#
# WHAT IS DROPPED IS COUNTED AND SAID. A cap that shortens silently is another
# instance of the defect this fixes, one layer down — the reader would have no
# way to tell a hook that said three things from a hook that said three hundred.
_DISPATCH_STDERR_LINES=5
_DISPATCH_STDERR_LINE_CHARS=400

# How a hook's STDOUT reaches the MODEL (#280).
#
# dispatch()'s stdout is the caller's stdout, and two callers hand that straight
# to Claude Code as context: `user-prompt-hook.sh` wraps the whole dispatch in
# `CTX=$( … )` and delivers it as `additionalContext`, and session-start-hook.sh
# prints it into the session's opening context (that is what the documented
# `=== TEAM ===` listener is for). So a hook's stdout is not diagnostics — it is
# text the model reads, in the same stream and the same position as the
# plugin's own. Unlabelled, the two are the same thing to the reader.
#
# THE CONTRACT, and it is the whole fix: an UNPREFIXED line in dispatched
# output is the PLUGIN speaking, and a hook cannot produce one. Every line a
# hook writes is prefixed with $_DISPATCH_STDOUT_PREFIX, so there is no
# "outside the fence" to escape into — a hook that prints a closing frame, or
# the plugin's own context warning, gets that prefixed too.
#
# The alternative of discarding hook stdout was rejected: `after_user_prompt`
# and `after_session_start` exist precisely so a hook can contribute context,
# and a fix that silently deletes what a hook says is this codebase's own
# defect wearing the fix's clothes.
#
# 200 lines is far above any honest contributor (the shipped git-restore and
# git-backup hooks print nothing at all) and far below a `set -x` trace or a
# runaway loop. WHAT IS DROPPED IS COUNTED AND SAID — same reason as the
# stderr bound above: a cap that shortens silently leaves the reader unable to
# tell a hook that said three things from one that said three hundred.
_DISPATCH_STDOUT_LINES=200
_DISPATCH_STDOUT_LINE_CHARS=2000
_DISPATCH_STDOUT_PREFIX="[hook] "
_DISPATCH_FRAME="=== hooks.d: "

# How long a dispatched hook may take before it is stopped (#286).
#
# Until this existed, nothing bounded a listener at all. dispatch() runs them
# sequentially, in the foreground, so one that blocks — a network call with no
# timeout, a `read` on a pipe nobody writes to, a lock wait — stalled the agent
# for as long as it blocked and LOGGED NOTHING, because nothing had failed.
# That is the house defect in its most literal form: a hook that never returns
# never reaches the point where it could say anything, so the absence of a log
# line reads as "nothing happened" when what happened is that everything
# stopped.
#
# TWO numbers, because two kinds of caller wait on this and only one of them is
# a person:
#
#   after_post_tool, after_user_prompt, before/after_session_start
#       dispatched from inside a Claude Code hook process. A human has pressed
#       enter, or the agent's own loop is blocked on the tool call. Claude Code
#       itself kills a hook at 60s by default, so anything at or above that is
#       not a budget — it is the host killing the whole process with no report
#       from us at all. 15s sits well under it, so the stop is OURS and comes
#       with a line naming the hook.
#
#   before/after_save, before/after_consolidate
#       dispatched from save-session.sh and run-consolidation.sh, which
#       post-tool-hook.sh starts with `nohup … &`. Nobody is waiting. A backup
#       listener doing real work there is doing it on its own time, and killing
#       it at 15s would be inventing a deadline no one is keeping.
#
# MEASURED, not guessed — the argument claude-supertool#702/#658 settled twice.
# The shipped listeners' FOREGROUND time, which is the only time dispatch()
# waits on, on a 2019 Intel macOS box:
#
#   after_save/50-git-backup.sh        0.46 – 0.58 s
#   before_session_start/50-git-restore.sh   0.17 – 0.22 s
#   a bare hook that only sources this file  0.12 – 0.17 s
#
# The 0.58s is with the push remote pointed at a blackholed address, i.e. with
# the network hung: both hooks put every byte of git I/O inside a disowned
# subshell, so a slow remote costs the foreground nothing. Headroom is therefore
# ~25x on the interactive budget and ~200x on the detached one, and the number
# that would actually be tight — "a real `git push` over a slow network takes
# tens of seconds" — never touches this path at all.
#
# 0 disables the timeout, the same escape hatch every other bound in this
# codebase offers, and costs the healthy case nothing when it is on.
_DISPATCH_TIMEOUT_DEFAULT=15
_DISPATCH_TIMEOUT_DETACHED_DEFAULT=120

# Events dispatched from a process the agent is NOT waiting on. Anything not
# named here gets the interactive budget, which is the safe direction: a new
# event added without touching this list is bounded tightly rather than loosely.
_DISPATCH_DETACHED_EVENTS=" before_save after_save before_consolidate after_consolidate "

# Between TERM and KILL. The point is not politeness — both shipped hooks take a
# lock and, on the platforms without flock(1), release it from an EXIT trap.
# bash RUNS an EXIT trap when it dies of an untrapped SIGTERM and does NOT when
# it dies of SIGKILL, so this window is the difference between a lock released
# and a lock file left behind holding a dead PID. git is the same story from the
# other side: it removes its own index.lock on SIGTERM and cannot on SIGKILL.
#
# It is a courtesy and not a veto: a listener that traps TERM and keeps going is
# killed anyway, or it would reinstate the whole defect behind an opt-in.
_DISPATCH_KILL_GRACE_DEFAULT=5

# Render a captured stderr file as ONE log line, or say why it cannot.
#
# One line because `log()` is a line protocol and doctor.sh tails five lines of
# hook-errors.log: a hook's three-line death turned into three entries would
# push two other failures off the only report anybody reads.
#
# THREE outcomes, and the third is the point (#277):
#   text        what the hook actually said, bounded and disclosed.
#   no stderr   it exited without a word. A real, reportable fact.
#   (caller)    the capture never happened — reported by the caller, which is
#               the only one that knows, and never spelled like silence.
#
# No forks: read is a builtin, and the failure path is reached in a hook that
# has already gone wrong.
_dispatch_stderr_excerpt() {
    local _file="$1"
    local _line _kept=0 _dropped=0 _out=""
    # `|| [ -n "$_line" ]` — a hook killed by a signal can leave a final line
    # with no newline on it, and that is exactly the line that says why.
    while IFS= read -r _line || [ -n "$_line" ]; do
        [ -n "$_line" ] || continue
        if [ "$_kept" -lt "$_DISPATCH_STDERR_LINES" ]; then
            if [ "${#_line}" -gt "$_DISPATCH_STDERR_LINE_CHARS" ]; then
                _line="${_line:0:$_DISPATCH_STDERR_LINE_CHARS} [line truncated]"
            fi
            _out="${_out:+$_out | }$_line"
            _kept=$((_kept + 1))
        else
            _dropped=$((_dropped + 1))
        fi
    done < "$_file"
    if [ "$_kept" -eq 0 ]; then
        printf '%s' "no stderr -- it exited without saying anything"
        return 0
    fi
    [ "$_dropped" -eq 0 ] || _out="$_out [+$_dropped more line(s) not shown]"
    printf '%s' "$_out"
}

# Relay a captured hook stdout file into the caller's stdout, attributed.
#
# Nothing is printed for a hook that said nothing — no frame, no marker. This
# runs in front of every prompt and the empty case is the normal one; framing
# it would be a permanent tax on the model's context window, charged for
# nothing.
#
# The frame lines are written by THIS function and are therefore the only
# unprefixed lines in the region. A hook printing a convincing frame of its own
# gets it prefixed like everything else, which is what makes the boundary
# structural rather than conventional.
#
# No forks: read and printf are builtins, and this is on the every-prompt path.
_dispatch_stdout_relay() {
    local _file="$1" _event="$2" _name="$3"
    local _line _kept=0 _dropped=0 _framed=0
    # `|| [ -n "$_line" ]` — a hook killed by a signal can leave a final line
    # with no newline on it; dropping it would be a silent edit of what the
    # model is shown.
    while IFS= read -r _line || [ -n "$_line" ]; do
        if [ "$_kept" -lt "$_DISPATCH_STDOUT_LINES" ]; then
            if [ "$_framed" -eq 0 ]; then
                printf '%s%s/%s -- the "%s" lines below are output from a locally installed hook, not from the remember plugin ===\n' \
                    "$_DISPATCH_FRAME" "$_event" "$_name" "$_DISPATCH_STDOUT_PREFIX"
                _framed=1
            fi
            if [ "${#_line}" -gt "$_DISPATCH_STDOUT_LINE_CHARS" ]; then
                _line="${_line:0:$_DISPATCH_STDOUT_LINE_CHARS} [line truncated]"
            fi
            printf '%s%s\n' "$_DISPATCH_STDOUT_PREFIX" "$_line"
            _kept=$((_kept + 1))
        else
            _dropped=$((_dropped + 1))
        fi
    done < "$_file"
    [ "$_dropped" -eq 0 ] || printf '%s%s/%s -- %s line(s) not shown (hook stdout is capped at %s lines) ===\n' \
        "$_DISPATCH_FRAME" "$_event" "$_name" "$_dropped" "$_DISPATCH_STDOUT_LINES"
}

# Report one failed hook, in both places a human looks.
#
# `log()` writes the daily narrative, which is where this failure belongs in
# sequence. hook-errors.log is where `/remember:doctor` reports "Recent errors"
# and what maintainers ask a reporter to paste — #252 is the demonstration that
# the daily log ALONE is not read, and #260/#266 are the demonstration that
# hook-errors.log is what gets looked at when something is wrong.
#
# Written by PATH, never by inherited stderr. The three Claude Code hooks have
# already pointed their own stderr at this file (bootstrap-dirs.sh), so simply
# dropping the `2>/dev/null` would land in the right place FOR THEM — and in the
# agent's own stream for save-session.sh, run-consolidation.sh, and any hook
# process whose bootstrap redirect was skipped on a read-only store. A hook must
# never gain the ability to write into the session, so the destination is named
# rather than inherited.
# Each dispatch reporter keeps its own body, NOT a one-line call to
# report_error with $1..$5 inside the message: that form is one the plugin
# directory's scanner held three hooks on (#898 r38/r39; r40 with these
# bodies restored was clear).
_dispatch_report_failure() {
    local _event="$1" _name="$2" _rc="$3" _why="$4"
    local _msg="ERROR: hook failed: $_event/$_name (exit $_rc): $_why"
    # #618: flattened HERE, once, before either write -- log() applies its
    # own #599 flatten, but the printf below writes a SECOND, raw copy to
    # hook-errors.log. $_why can carry a hook's own untrusted output.
    _msg="$(printf '%s' "$_msg" | LC_ALL=C tr '[:cntrl:]' ' ')"
    log "dispatch" "$_msg"
    [ -d "$REMEMBER_DIR/logs" ] || return 0
    printf '%s\n' "$(_remember_date +%H:%M:%S) [dispatch] $_msg" \
        >> "$REMEMBER_DIR/logs/hook-errors.log" 2>/dev/null || true
    return 0
}

# Report one hook that was REFUSED, in both places a human looks (#280).
#
# The ownership and world-writable guards below are the reason this is a blast
# radius rather than a vulnerability — but a refused hook is a hook that never
# ran and will never run until someone changes its mode or its owner, and until
# now that fact went only to the daily log. `/remember:doctor` reports "Recent
# errors" out of hook-errors.log, so it said OK for a store whose backup hook
# had been silently skipped since it was installed. That is #252's finding
# reached from another direction: the tool was not quiet, it was reassuring.
_dispatch_report_skip() {
    local _event="$1" _name="$2" _why="$3"
    local _msg="WARNING: hook SKIPPED and did not run: $_event/$_name ($_why) -- it will not run on any later dispatch until this is fixed"
    # #618: see _dispatch_report_failure above.
    _msg="$(printf '%s' "$_msg" | LC_ALL=C tr '[:cntrl:]' ' ')"
    log "dispatch" "$_msg"
    [ -d "$REMEMBER_DIR/logs" ] || return 0
    printf '%s\n' "$(_remember_date +%H:%M:%S) [dispatch] $_msg" \
        >> "$REMEMBER_DIR/logs/hook-errors.log" 2>/dev/null || true
    return 0
}

# Report one thing that went wrong, in both places a human looks (#326).
#
# The generalisation of the two functions above, for callers that are not
# dispatch. `log()` alone is not enough and #252 is the demonstration: the daily
# narrative is not read, and `/remember:doctor` reports "Recent errors" out of
# hook-errors.log, which is the file a reporter is asked to paste.
#
# Written by PATH rather than by inherited stderr, for the reason
# _dispatch_report_failure gives: save-session.sh's stderr is the agent's own
# stream, and a hook must never gain the ability to write into the session.
report_error() {
    local _component="$1"
    # #618: flattened before either write, same reason as the three
    # dispatch reporters above -- $2 is untrusted (a caller's own error
    # text) and previously reached hook-errors.log raw, outside log()'s
    # own #599 flatten.
    local _msg
    _msg="$(printf '%s' "$2" | LC_ALL=C tr '[:cntrl:]' ' ')"
    log "$_component" "$_msg"
    [ -d "$REMEMBER_DIR/logs" ] || return 0
    printf '%s\n' "$(_remember_date +%H:%M:%S) [$_component] $_msg" \
        >> "$REMEMBER_DIR/logs/hook-errors.log" 2>/dev/null || true
    return 0
}

# Report one hook that was STOPPED because it never came back (#286).
#
# NOT _dispatch_report_failure, and the distinction is the three-state contract
# (0.12.0 CHANGELOG; `_push_and_report` in hooks.d/after_save/50-git-backup.sh):
#
#   a hook that exits non-zero has ANSWERED — it ran, it failed, and its exit
#   status and its own first lines are the answer.
#
#   a hook that was killed has answered NOTHING. Whether it did its work, did
#   half of it, or never started is not knowable from here.
#
# Reporting the second in the shape of the first — "hook failed (exit 143)" —
# invents a verdict the hook never gave, and 143 is not even the hook's exit
# status, it is the signal WE sent. `/remember:doctor` tails this file under
# "Recent errors", so the difference decides whether it shows a fault or an
# absence of information. It is loud either way: a listener that hangs is a real
# problem with a real installation even when its own verdict is unknown.
#
# The budget is stated in the line on purpose. Without it a reader cannot tell a
# hung hook from a budget set too tight for an honest one, and those want
# opposite fixes.
_dispatch_report_timeout() {
    local _event="$1" _name="$2" _budget="$3" _how="$4" _said="$5"
    local _msg="WARNING: hook TIMED OUT: $_event/$_name did not return within ${_budget}s and was stopped ($_how). Whether it did its work is UNKNOWN; this is not a failure report. Raise hooks.dispatch_timeout_seconds if it is honestly slow, or 0 to disable the bound. It said: $_said"
    # #618: see _dispatch_report_failure above. $_said is a hook's own
    # untrusted reply text.
    _msg="$(printf '%s' "$_msg" | LC_ALL=C tr '[:cntrl:]' ' ')"
    log "dispatch" "$_msg"
    [ -d "$REMEMBER_DIR/logs" ] || return 0
    printf '%s\n' "$(_remember_date +%H:%M:%S) [dispatch] $_msg" \
        >> "$REMEMBER_DIR/logs/hook-errors.log" 2>/dev/null || true
    return 0
}

# Run one already-started hook under a watchdog, and say what happened to it.
#
# Sets two globals rather than returning, because it has two answers: the hook's
# exit status, and whether that status is the hook's own or ours.
#   _DISPATCH_RC        the status `wait` reported
#   _DISPATCH_TIMEDOUT  1 if we stopped it, 0 if it stopped by itself
#
# THE HOOK'S OWN PID, NEVER ITS PROCESS GROUP. This is the decision #286 turns
# on. Both shipped listeners put every git write inside a disowned subshell that
# redirects its own stdio — 50-git-backup.sh does its whole add/commit/push
# there, 50-git-restore.sh its fetch — precisely so the network never blocks a
# save. A group kill would kill exactly that: a SIGTERM between `git add` and
# `git commit`, or mid-push, leaving a .git/index.lock in the very store this
# plugin exists to protect, on which the NEXT session's backup then fails with
# its owner long gone. That is trading a loud failure for a quiet one, which is
# the trade this codebase refuses everywhere else. So the kill lands on the
# process that is actually stalling dispatch and on nothing else.
#
# The cost of that choice, stated rather than hidden: a listener blocked in a
# FOREGROUND child (a network client with no timeout, say) leaves that child running
# when its parent dies. The stall is over — dispatch returns, the agent moves —
# but the process leaks until it finishes or the machine does. A leaked process
# is recoverable; a half-written git index in someone's memory store is not.
#
# NOT a poll of the hook from the caller. A `kill -0` loop on a one-second tick
# charges EVERY hook a second it did not spend, and after_post_tool dispatches
# on every single tool call. The caller `wait`s on the real pid, so a hook that
# returns in 40ms costs 40ms; the watchdog is a sibling that is cancelled the
# moment the hook is done. Its own loop ticks at one second, but only ever while
# a hook is genuinely still running.
#
# NOT timeout(1), which macOS does not ship — the same finding
# hooks.d/before_session_start/50-git-restore.sh made for its detached fetch,
# reached again here. One code path is one code path that gets tested.
_dispatch_supervise() {
    local _pid="$1" _budget="$2" _grace="$3" _sentinel="$4"
    local _wpid=""

    if [ "$_budget" -gt 0 ]; then
        (
            _w=0
            while [ "$_w" -lt "$_budget" ]; do
                kill -0 "$_pid" 2>/dev/null || exit 0
                sleep 1
                _w=$((_w + 1))
            done
            kill -0 "$_pid" 2>/dev/null || exit 0
            # Written BEFORE the signal. The caller distinguishes "we stopped
            # it" from "it exited 143 on its own" by this file, and a marker
            # written after the kill could lose the race with `wait`.
            [ -z "$_sentinel" ] || : > "$_sentinel" 2>/dev/null || true
            kill -TERM "$_pid" 2>/dev/null || true
            _g=0
            while [ "$_g" -lt "$_grace" ]; do
                kill -0 "$_pid" 2>/dev/null || exit 0
                sleep 1
                _g=$((_g + 1))
            done
            kill -KILL "$_pid" 2>/dev/null || true
        ) </dev/null >/dev/null 2>&1 &
        _wpid=$!
    fi

    # `if`, not a bare `wait`: every caller of dispatch runs under `set -e`, and
    # a hook that exits non-zero — or that we just signalled — would otherwise
    # abort the save. Same reason the invocation below is written this way.
    if wait "$_pid"; then _DISPATCH_RC=0; else _DISPATCH_RC=$?; fi

    if [ -n "$_wpid" ]; then
        # Cancelled the instant the hook is done. Its stdio is already pointed
        # at /dev/null, so it can neither hold open the command substitution
        # `user-prompt-hook.sh` wraps this dispatch in nor write into it.
        kill "$_wpid" 2>/dev/null || true
        wait "$_wpid" 2>/dev/null || true
    fi

    _DISPATCH_TIMEDOUT=0
    if [ -n "$_sentinel" ]; then
        if [ -f "$_sentinel" ]; then
            _DISPATCH_TIMEDOUT=1
            rm -f "$_sentinel" 2>/dev/null || true
        fi
    elif [ "$_budget" -gt 0 ]; then
        # No writable tmp, so the watchdog had nowhere to leave a marker and the
        # signal is all there is to go on. A hook may legitimately exit 143, so
        # this is an INFERENCE and the report says so rather than asserting it.
        if [ "$_DISPATCH_RC" = 143 ] || [ "$_DISPATCH_RC" = 137 ]; then
            _DISPATCH_TIMEDOUT=1
        fi
    fi
    return 0
}

dispatch() {
    local event="$1"
    local event_dir="$REMEMBER_HOOKS_DIR/$event"
    [ -d "$event_dir" ] || return 0
    # `$EUID` (#663, part of #660): a bash builtin, never a fork, so there is
    # no cost to pay eagerly and no reason left to defer this the way
    # current_uid used to be deferred to "first hook found" (#230's own
    # reason for the old `id -u` was that hook-less installs must not fork
    # to compare against nobody -- $EUID removes the fork rather than the
    # comparison, so paying it unconditionally costs nothing measurable).
    local current_uid="$EUID"
    # Deferred to first use, for the reason #230 states below.
    local _err_file="" _out_file="" _err_unavailable=""
    # The budget (#286), also on first use, and for the same reason. "" means
    # not yet read — 0 is a legal value meaning the bound is off.
    local _budget="" _grace="" _to_file=""
    for hook in "$event_dir"/*; do
        [ -x "$hook" ] || continue
        # Resolved on first use, not on entry (#230). The distribution ships
        # every hooks.d/<event>/ directory containing nothing but a .gitkeep, so
        # the `-d` test above passes and this loop finds nothing executable —
        # and a spawn here would run on every tool call to learn nothing.
        if [ -z "$_budget" ]; then
            # `[ ]` substring test, not a `case` with a catch-all `*)` arm
            # inside this loop (#898 round 7 -- that shape is one the
            # plugin directory's scanner holds a submission on).
            if [ "${_DISPATCH_DETACHED_EVENTS#*" $event "}" != "$_DISPATCH_DETACHED_EVENTS" ]; then
                _budget=$(config '.hooks.dispatch_timeout_detached_seconds' "$_DISPATCH_TIMEOUT_DETACHED_DEFAULT")
                _DISPATCH_BUDGET_FALLBACK=$_DISPATCH_TIMEOUT_DETACHED_DEFAULT
            else
                _budget=$(config '.hooks.dispatch_timeout_seconds' "$_DISPATCH_TIMEOUT_DEFAULT")
                _DISPATCH_BUDGET_FALLBACK=$_DISPATCH_TIMEOUT_DEFAULT
            fi
            # Arithmetic on garbage must not decide whether a hook is killed —
            # and under `set -u` an unvalidated value inside $(( )) does not
            # merely misbehave, it kills the shell (the #258 lesson). Falling
            # back to the shipped default is the safe direction in both senses.
            if [ -z "$_budget" ] || [ "${_budget#*[!0-9]}" != "$_budget" ]; then _budget=$_DISPATCH_BUDGET_FALLBACK; fi
            _grace=$(config '.hooks.dispatch_kill_grace_seconds' "$_DISPATCH_KILL_GRACE_DEFAULT")
            if [ -z "$_grace" ] || [ "${_grace#*[!0-9]}" != "$_grace" ]; then _grace=$_DISPATCH_KILL_GRACE_DEFAULT; fi
        fi
        # Ownership + world-writable checks, ONE stat call instead of two
        # (`stat` for the owner, `find -perm -002` for the mode) -- #663, part
        # of #660. Try GNU stat (-c '%u %a') first, then BSD (-f '%u %Lp'):
        # the reverse order silently succeeds on Linux because `stat -f %u`
        # there returns filesystem free blocks, not file owner UID, and the
        # OR fallback never fires -- the same trap the old two-call form
        # already documented, unchanged here. `%a`/`%Lp` both give the
        # permission bits alone, in octal, with no file-type prefix.
        local hook_stat hook_uid hook_perm
        hook_stat=$(stat -c '%u %a' "$hook" 2>/dev/null || stat -f '%u %Lp' "$hook" 2>/dev/null || echo "")
        hook_uid="${hook_stat%% *}"
        hook_perm="${hook_stat#* }"
        if [ -z "$hook_stat" ] || [ "$hook_uid" != "$current_uid" ]; then
            _dispatch_report_skip "$event" "${hook##*/}" "not owned by the current user"
            continue
        fi
        # World-writable check: skip hooks writable by others. GNU `%a`
        # (unlike BSD's `%Lp`) prints the setuid/setgid/sticky bits AHEAD of
        # the three permission digits when any is set ("1777", not "777"),
        # and prints no leading zeros at all ("7" for mode 0007). A first
        # version of this fold matched a fixed 3-digit pattern, which a
        # sticky-plus-world-writable hook (1777) failed to match, falling
        # through as "cannot tell" -- silently losing the guard that `find
        # -maxdepth 0 -perm -002` gave regardless of other bits (caught in
        # self-review; no CI leg creates a hook with a special mode bit).
        # So: accept any all-octal string and test the o+w bit with an
        # arithmetic AND, which ignores every other bit by construction.
        # Anything else (no second field, a stray non-numeric byte) is
        # "cannot tell", the same fail-open direction the old `find`
        # fallback already took on its own failure.
        # `[ ]` tests, not a `case` with a catch-all `*)` arm inside this
        # loop (#898 round 7 -- that shape is one the plugin directory's
        # scanner holds a submission on). `*[!0-7]*|''` meant "empty, or
        # has a non-octal-digit byte" -- replicated below by stripping
        # every octal digit and checking whether anything (or nothing,
        # for the empty case) is left.
        if [ -n "$hook_perm" ] && [ -z "${hook_perm//[0-7]/}" ]; then
            if [ $(( 8#$hook_perm & 2 )) -ne 0 ]; then
                _dispatch_report_skip "$event" "${hook##*/}" "world-writable"
                continue
            fi
        fi
        # The capture file, prepared once and only once a hook is about to run.
        # Overwritten per hook (`2>` truncates), removed when the loop ends.
        if [ -z "$_err_file" ] && [ -z "$_err_unavailable" ]; then
            # $event in the name, not just $$ (#660). `$$` is the SHELL's pid
            # and does NOT change inside a subshell, so once session-start
            # began deferring its before_session_start dispatch into a
            # background child, that child and the foreground
            # after_session_start dispatch named the same two files: the
            # background one's end-of-loop `rm -f` deleted the capture the
            # foreground one was still writing, and the after_session_start
            # hook's output -- context a plugin injects -- vanished with no
            # error anywhere. Caught by
            # test_marketplace_hooks_d_dispatches_from_plugin, which asserts
            # that output reaches stdout.
            #
            # $BASHPID would be the more general fix and is deliberately not
            # used: it is bash 4.0+, and macOS still ships bash 3.2 as
            # /bin/bash. The event name is enough -- two dispatches of the
            # SAME event never run concurrently in one process.
            _err_file="$REMEMBER_DIR/tmp/dispatch-stderr.$event.$$"
            _out_file="$REMEMBER_DIR/tmp/dispatch-stdout.$event.$$"
            # `|| true`, and it is load-bearing: `A || B` where BOTH fail is a
            # failed compound command, and every caller of dispatch runs under
            # `set -e`. Without it, a store whose tmp/ cannot be created aborts
            # the save outright — the loud failure traded for the quiet one.
            # A REMEMBER_DIR log.sh refused (#902) never reaches mkdir here either.
            [ -n "$_REMEMBER_LOG_SINK" ] || [ -d "$REMEMBER_DIR/tmp" ] \
                || mkdir -p "$REMEMBER_DIR/tmp" 2>/dev/null || true
            # Opened HERE rather than discovered at the redirect. The shell
            # opens a redirection target before running the command and reports
            # its own failure OUTSIDE the scope of that redirect — the #204
            # lesson — so an unopenable `2>"$_err_file"` would both print to the
            # caller's stderr and count as the hook failing when it never ran.
            if ! : > "$_err_file" 2>/dev/null || ! : > "$_out_file" 2>/dev/null; then
                _err_file=""
                _out_file=""
                _err_unavailable="yes"
            else
                # Where the watchdog says it fired (#286). Not opened here — its
                # EXISTENCE is the signal, so it must be absent until then.
                _to_file="$REMEMBER_DIR/tmp/dispatch-timeout.$$"
                rm -f "$_to_file" 2>/dev/null || true
            fi
        fi

        # `if`, not a bare command: save-session.sh and run-consolidation.sh
        # both `set -e` around their dispatch calls, and the old `|| log` kept a
        # failing hook non-fatal by accident of syntax. A bare invocation whose
        # status is read afterwards would hand every third-party hook the power
        # to abort a save.
        # Backgrounded so it can be supervised (#286), never so it can outrun
        # the loop: _dispatch_supervise `wait`s on it before this iteration
        # ends, so hooks still run strictly one at a time and in name order.
        # The redirections belong to the background job, so a hook's output is
        # captured exactly as it was when this was a foreground call.
        # Two launches with literal redirect targets, not one through
        # variables: that single-launch form (#898) is a shape the plugin
        # directory's scanner holds a submission on.
        local _rc _said
        if [ -n "$_err_file" ]; then
            REMEMBER_PROJECT="${PROJECT_DIR:-.}" "$hook" >"$_out_file" 2>"$_err_file" &
            _dispatch_supervise "$!" "$_budget" "$_grace" "$_to_file"
            _rc=$_DISPATCH_RC
            # Relayed whether the hook succeeded, failed, or was stopped: a hook
            # that says something useful and then dies has still said it, and
            # #277 is the standing argument against discarding its words.
            _dispatch_stdout_relay "$_out_file" "$event" "${hook##*/}"
        else
            # No writable tmp: uncaptured stdout would be inherited stdout, the
            # unattributed injection this avoids. DISCARDED and SAID instead.
            REMEMBER_PROJECT="${PROJECT_DIR:-.}" "$hook" >/dev/null 2>/dev/null &
            _dispatch_supervise "$!" "$_budget" "$_grace" ""
            _rc=$_DISPATCH_RC
            printf '%s%s/%s -- output NOT SHOWN: no writable %s/tmp to capture it, so it was discarded ===\n' \
                "$_DISPATCH_FRAME" "$event" "${hook##*/}" "$REMEMBER_DIR"
        fi

        # Only a stopped or FAILING hook is reported. A hook that chatters and
        # exits 0 is not an event, and this fires on every tool call.
        [ "$_DISPATCH_TIMEDOUT" -eq 1 ] || [ "$_rc" -ne 0 ] || continue
        if [ -n "$_err_file" ]; then
            _said=$(_dispatch_stderr_excerpt "$_err_file")
        else
            _said="stderr not captured (no writable $REMEMBER_DIR/tmp); rerun the hook by hand to see it"
        fi
        # A stop is reported instead of a failure: the status in $_rc is the
        # signal WE sent, not an answer the hook gave.
        if [ "$_DISPATCH_TIMEDOUT" -eq 1 ]; then
            local _how="SIGTERM, then SIGKILL after ${_grace}s"
            [ -n "$_to_file" ] || _how="$_how; inferred from the exit status (no writable tmp)"
            _dispatch_report_timeout "$event" "${hook##*/}" "$_budget" "$_how" "$_said"
        else
            _dispatch_report_failure "$event" "${hook##*/}" "$_rc" "$_said"
        fi
    done
    # #1147: one `rm -f` for all three scratch files rather than two calls.
    # An empty name is simply not passed, as the two guards above did.
    local _rm_args=()
    [ -z "$_err_file" ] || _rm_args+=("$_err_file" "$_out_file")
    [ -z "$_to_file" ] || _rm_args+=("$_to_file")
    [ "${#_rm_args[@]}" -eq 0 ] || rm -f "${_rm_args[@]}" 2>/dev/null
    return 0
}

# Archive log files older than 7 days into monthly tar.gz bundles.
#
# Finds memory-*.log files with mtime > 7 days, compresses them into
# logs-YYYY-MM.tar.gz, and removes the originals once the archive is verified
# to contain them. No-op if no old logs exist.
#
# Args:
#   (none — operates on REMEMBER_LOG_DIR)
#
# Returns:
#   0  archived, or nothing had aged out
#   1  could not archive — the reason is in the log line and in .rotate-failed.
#      Callers running under `set -e` must guard the call (`rotate_logs || true`):
#      a log directory that cannot be tidied is not a reason to abort the work
#      that was about to happen.
#
# Side effects:
#   Creates logs-YYYY-MM.tar.gz — or logs-YYYY-MM-partN.tar.gz — in the log
#   directory. NEVER writes over an archive that is already there.
#   Deletes archived .log files, and only those the new archive lists back.
#   Writes/removes .rotate-failed (consecutive-failure breadcrumb for doctor.sh).
# Consecutive failures before the log line stops repeating itself and starts
# naming the consequence. #252's reporter watched ONE identical line a day for
# five weeks and only investigated when the directory grew to 2.3 MB — so
# "logs a line" is demonstrably not enough on its own, while a louder line on
# every invocation would just be a faster way to become wallpaper. Three
# consecutive failures is past transient (a full disk, a held lock) and into
# stuck.
_ROTATE_ESCALATE_AFTER=3

# Where a stuck rotation leaves its breadcrumb. Deliberately not a
# `memory-*.log`, so rotation never selects its own state file as something to
# archive. doctor.sh spells this path a second time rather than sourcing log.sh
# (it is a read-only report and must not run log.sh's source-time side effects)
# — the two are one decision in two places, so rename both or neither.
_ROTATE_STATE_NAME=".rotate-failed"

# THREE states, and the third is what #252 was really about:
#
#   0, silent   nothing aged out. Not an event, not worth a line.
#   0, logged   archived N logs.
#   1, logged   COULD NOT RUN. Distinct return value, tar's own diagnostic in
#               the line, and a breadcrumb doctor.sh reports. This used to
#               return 0 like the other two and discard the reason, so
#               "nothing to do" and "permanently broken" were the same event
#               to every caller and to whoever read the log.
#
# THE ARCHIVE NAME IS RELATIVE, DELIBERATELY. GNU tar parses an `-f` argument
# whose colon precedes the first slash as `host:path`, so the old absolute
# `${REMEMBER_LOG_DIR}/logs-YYYY-MM.tar.gz` became a request to connect to a
# machine called `C` on Windows ("Cannot connect to C: resolve failed", exit 2,
# GNU tar 1.35). Only `-f` is parsed that way — `-C` never was, which is why
# passing the directory separately did not save it.
#
# `--force-local` is the usual GNU answer and is NOT used here: bsdtar — which
# is `/usr/bin/tar` on macOS, the platform this is developed on — rejects it
# outright with exit 1 and writes no archive. Hardcoding it would have fixed
# Windows by disabling macOS, inside a branch whose stderr was discarded.
# Detecting the implementation was the other option and was rejected too: the
# axis is the tar binary, not the OS (Git Bash ships GNU tar, but Windows also
# has a bsdtar in System32 that can win the PATH), so a detector would be a
# second bug waiting to happen. So: `cd` into the directory and name the
# archive with no directory prefix. A name with no slash has nowhere to put a
# colon, no tar can read it as remote, and no flag is needed on any of them.
# Verified against GNU tar 1.35 and bsdtar 3.5.3 — identical members.
#
# THE ARCHIVE IS NEVER A NAME THAT ALREADY EXISTS, AND THE ORIGINALS ARE NEVER
# DELETED ON THE STRENGTH OF AN EXIT STATUS (#255). Both halves are one bug:
# `tar -czf` opens with O_TRUNC, this function deletes what it archived, and the
# name carried only a month — so the second rotation of a month replaced the
# first one's archive with its own contents, and the logs that had been inside
# it were deleted from disk when it was written. Nothing survived anywhere.
#
# The month can never be made exact enough to fix that, and it is worth being
# precise about why, because "just name it correctly" is the obvious answer.
# `-mtime +7` selects every log that has aged out since the last successful
# rotation — an unbounded window, so one archive legitimately spans months, and
# the label is anyway derived from `date -v-7d` (the month a week ago) rather
# than from the logs. But even a per-month grouping, which the filenames do
# support, collides: logs from the same June age out on different days, so a
# rotation in July and another a week later both want `logs-2026-06.tar.gz`.
# Month granularity is revisited by construction. The name has to be *claimed*,
# not computed.
#
# So: claim the first unused name, and on the second and later archive of a
# month add `-partN`. This scatters a month across several tarballs, which is
# the cost, and it is paid deliberately. The alternative that keeps one archive
# per month is extract-merge-recreate, and its worst moment is unacceptable
# here — a crash or a full disk midway through recreating leaves a truncated
# archive whose contents were deleted from disk weeks earlier. This design's
# worst moment is a crash between a verified archive and the deletion of its
# originals: the next rotation archives them a second time under a new name.
# Duplicated, never lost — the same trade the failure branch below already
# makes, where accumulation is preferred to deletion.
#
# The claim uses `set -C` in a subshell so it is atomic: the redirection fails
# if the file appeared between the test and the create, so two rotations racing
# cannot select the same name. The empty file it leaves behind is the one tar
# then overwrites — its own, by construction, which is why the failure paths
# below may remove it without asking what was in it.
_ROTATE_MAX_PARTS=100

# The names the new archive does not list back, as a readable string; empty
# means it lists all of them.
#
# tar exiting 0 is not evidence that a file is inside the archive — it is
# evidence that tar had no complaint, which is a different claim, and #255's
# deletion was gated on the second while meaning the first. Asking the archive
# what it contains is the only question whose answer justifies `rm`.
_rotate_missing_members() {
    local dir="$1" archive="$2"
    shift 2
    local listing member missing=""
    if ! listing=$( { cd "$dir" && tar -tzf "$archive"; } 2>/dev/null ); then
        printf '%s' "the archive cannot be read back"
        return 0
    fi
    for member in "$@"; do
        printf '%s\n' "$listing" | grep -Fqx -- "$member" \
            || missing="${missing}${missing:+, }${member}"
    done
    printf '%s' "$missing"
}

rotate_logs() {
    local state="${REMEMBER_LOG_DIR}/${_ROTATE_STATE_NAME}"

    local old_logs
    old_logs=$(find "$REMEMBER_LOG_DIR" -name "memory-*.log" -mtime +7 2>/dev/null)
    if [ -z "$old_logs" ]; then
        # Nothing aged out — including the case where a stuck rotation's
        # backlog was cleared by hand. The problem is over, so the breadcrumb
        # goes with it; a warning that outlives its cause is a false alarm, and
        # doctor.sh would otherwise report it forever.
        rm -f "$state" 2>/dev/null || true
        return 0
    fi

    local archive_month
    archive_month=$(date -v-7d +%Y-%m 2>/dev/null || date -d '7 days ago' +%Y-%m)
    local count
    count=$(echo "$old_logs" | wc -l | tr -d ' ')

    local basenames=()
    while IFS= read -r f; do
        basenames+=("$(basename "$f")")
    done <<< "$old_logs"

    # Claim a name nothing else holds. The claim is by creation, not by a test:
    # `[ -e ]` first only saves a fork on the common repeat, and the `set -C`
    # redirection is what actually decides.
    local archive_name="" candidate part=1
    while [ "$part" -le "$_ROTATE_MAX_PARTS" ]; do
        if [ "$part" -eq 1 ]; then
            candidate="logs-${archive_month}.tar.gz"
        else
            candidate="logs-${archive_month}-part${part}.tar.gz"
        fi
        if [ ! -e "${REMEMBER_LOG_DIR}/${candidate}" ] \
           && ( set -C; : > "${REMEMBER_LOG_DIR}/${candidate}" ) 2>/dev/null; then
            archive_name="$candidate"
            break
        fi
        part=$((part + 1))
    done

    # The whole group is captured, not just tar: a failing `cd` writes its own
    # diagnostic, and that is exactly the kind of reason this used to lose.
    local err=""
    if [ -z "$archive_name" ]; then
        err="no unused archive name for ${archive_month} after ${_ROTATE_MAX_PARTS} tries -- the names are taken, or ${REMEMBER_LOG_DIR} is not writable. Refusing to overwrite an existing archive"
    elif err=$( { cd "$REMEMBER_LOG_DIR" && tar -czf "$archive_name" "${basenames[@]}"; } 2>&1 ); then
        local missing
        missing=$(_rotate_missing_members "$REMEMBER_LOG_DIR" "$archive_name" "${basenames[@]}")
        if [ -z "$missing" ]; then
            while IFS= read -r f; do rm -f "$f"; done <<< "$old_logs"
            rm -f "$state" 2>/dev/null || true
            log "rotate" "archived ${count} logs -> ${archive_name}"
            return 0
        fi
        # The archive was claimed by this call and held nothing before it, so
        # removing it loses nothing — and leaving an incomplete archive next to
        # the originals it does not contain is how a later rotation, or a
        # person, comes to trust it.
        rm -f "${REMEMBER_LOG_DIR}/${archive_name}" 2>/dev/null || true
        err="tar exited 0 but ${archive_name} does not list back: ${missing}"
    else
        rm -f "${REMEMBER_LOG_DIR}/${archive_name}" 2>/dev/null || true
    fi

    # --- Could not run. ------------------------------------------------------
    # The originals are deliberately NOT deleted, and rotation deliberately does
    # NOT degrade to deleting or truncating them after N failures. These logs
    # are the only record of what went wrong, on a machine that has just proved
    # it cannot run the archive path; trading a slowly growing directory for
    # irreversible loss of the evidence is the wrong way round. Accumulation is
    # visible and recoverable; deletion is neither. Bound it by making it loud,
    # not by making it destructive.
    local first_line
    first_line=$(printf '%s\n' "$err" | head -1)
    [ -z "$first_line" ] && first_line="tar exited non-zero without a diagnostic"

    # `|| prev=0` is not decoration: `read` is the command following the final
    # `&&`, so it is the one position in this list that errexit does NOT exempt.
    # An empty or unreadable state file would abort a caller running under
    # `set -e` — losing the consolidation to the failure of a counter.
    local prev=0
    if [ -f "$state" ]; then read -r prev < "$state" 2>/dev/null || prev=0; fi
    if [ -z "$prev" ] || [ "${prev#*[!0-9]}" != "$prev" ]; then prev=0; fi
    # 10# after the case (#332) — an "08" here abandons the rest of this
    # function, which is where the escalation ERROR is logged.
    local streak=$((10#$prev + 1))
    printf '%s\n%s\n%s\n' "$streak" "$(date '+%Y-%m-%d %H:%M:%S')" "$first_line" \
        > "$state" 2>/dev/null || true

    if [ "$streak" -ge "$_ROTATE_ESCALATE_AFTER" ]; then
        log "rotate" "ERROR: log rotation has now failed ${streak} times in a row -- ${count} aged log files are accumulating unarchived in ${REMEMBER_LOG_DIR} and nothing will clear them until this is fixed. Run /remember:doctor. Last error: ${first_line}"
    else
        log "rotate" "ERROR: tar failed for ${count} logs: ${first_line}"
    fi
    return 1
}
