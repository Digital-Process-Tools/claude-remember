#!/usr/bin/env bash
# ============================================================================
# save-session.sh — Extract and summarize a Claude Code session into daily memory
# ============================================================================
#
# DESCRIPTION
#   The main extraction pipeline. Reads the current session's JSONL transcript,
#   extracts human/assistant exchanges, sends them to Haiku for summarization,
#   and appends the result to now.md. Periodically compresses now.md into a
#   dated today-YYYY-MM-DD.md file via NDC (Now-Day Compression).
#
# USAGE
#   save-session.sh <session-id>        # normal (called by post-tool hook)
#   save-session.sh --force             # bypass cooldown + min message threshold
#   save-session.sh <id> --force        # recover a specific missed session
#   save-session.sh --dry               # preview extraction, skip Haiku call
#
# ARGUMENTS
#   <session-id>   UUID of the session JSONL file (auto-detected if omitted)
#   --force        Bypass cooldown timer and minimum human message threshold
#   --dry          Preview mode — show extracted exchanges, do not call Haiku
#
# ENVIRONMENT
#   REMEMBER_DEBUG            Set to "1"/"0" for verbose logging. Unset, the
#                             `debug` config option decides; unset there too,
#                             this script is verbose (its long-standing
#                             default) while the git-backup hook is quiet.
#   REMEMBER_TRANSCRIPT_PATH  Trusted input for a manual run (#431). When set,
#                             pipeline.host.transcript_path() hands it to
#                             find_session() verbatim -- existence-checked
#                             only, no containment check -- the same as the
#                             hook-spawned path this script normally runs on.
#                             session-start-hook.sh and session-end-hook.sh
#                             export it freshly, from their own validated
#                             stdin payload, on every run; post-tool-hook.sh
#                             and user-prompt-hook.sh (which spawn this script
#                             with no transcript_path of their own to offer)
#                             clear it before doing anything else (#424/#430).
#                             This script does neither: run by hand, it
#                             inherits whatever your shell already holds,
#                             deliberately. Unset it yourself before a manual
#                             run if you do not want that.
#
# DEPENDENCIES
#   python3, claude CLI (Haiku), git, date, mktemp
#   Sources: log.sh (logging, assign_kv, config)
#   Python: pipeline.shell (extract, build-prompt, parse-haiku, save-position,
#           build-ndc-prompt)
#
# EXIT CODES
#   0   Success (or skip due to cooldown/threshold/SKIP response)
#   1   Lock held, invalid session ID, python3 not found, Haiku error,
#       or file write error
#
# ARCHITECTURE
#   Shell handles locks (noclobber), cooldowns, file I/O, and background NDC.
#   Python (pipeline/) handles JSONL extraction, prompt building, and response
#   parsing. Data flows via temp files — never shell-interpolated.
#
#   Pipeline steps:
#     1. Extract exchanges from session JSONL
#     2. Get last memory entry (for dedup context)
#     3. Build summarization prompt
#     4. Call Haiku via `pipeline.shell call-haiku` (sandbox + parse in one)
#     5. Parse response (detect SKIP vs. content)
#     6. Append to now.md + save position
#     7. NDC compression (hourly, background subshell)
#
# ============================================================================

set -e

# Exit code reserved for an UNEXPECTED failure (one the ERR trap below
# catches, not one of this script's own explicit `exit` lines) that struck
# before now.md was touched -- the one class of failure session-end-hook.sh's
# bounded retry is safe to repeat (#1056). Every deliberate exit in this file
# (a lock timeout, an invalid session id, a summarizer failure, a write
# error, a cooldown skip, nothing to save) keeps its ordinary 0/1 and is
# therefore excluded from that retry BY CONSTRUCTION, not by this value
# inspecting what failed -- the old "retry any nonzero exit" reasoning
# conflated "safe to repeat" with "failed", which is what let a summarizer
# failure get retried into a second count against thresholds.max_summary_failures,
# and let a position-write failure AFTER a successful append get retried into
# a duplicate entry (session-end-hook.sh's own self-review findings on
# #1056). 75 is sysexits.h's EX_TEMPFAIL -- picked for a stable, documented
# meaning, not because the rest of this file follows that convention -- and
# is never returned by any of this script's own explicit exit sites, so a
# future one accidentally colliding with it would need to literally write the
# number down.
EXIT_RETRYABLE_BEFORE_WRITE=75
# Set to 1 the instant now.md's rename succeeds (Step 7) -- see there for why.
_WROTE_ENTRY=0

trap '
    _err_status=$?
    log "error" "FAILED at line $LINENO (exit $_err_status)"
    if [ "$_WROTE_ENTRY" -eq 0 ]; then
        exit "$EXIT_RETRYABLE_BEFORE_WRITE"
    fi
    exit "$_err_status"
' ERR

# Parameter expansion, not six `dirname` forks (#230/#1056) -- the same
# pattern session-start-hook.sh, session-end-hook.sh, post-tool-hook.sh and
# user-prompt-hook.sh already use. A path with no slash in it leaves the
# filename behind, not a directory; `dirname` answered "." and this must
# too. This script is always executed, never sourced (confirmed: no other
# file in this repo sources it), so BASH_SOURCE[0] and $0 agree here --
# BASH_SOURCE[0] is used for consistency with the hooks' own copy of this
# pattern.
_SAVE_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[ "$_SAVE_SCRIPT_DIR" = "${BASH_SOURCE[0]}" ] && _SAVE_SCRIPT_DIR="$(pwd)"

source "$_SAVE_SCRIPT_DIR/resolve-paths.sh"

source "$_SAVE_SCRIPT_DIR/detect-tools.sh"
source "$_SAVE_SCRIPT_DIR/bootstrap-dirs.sh"
source "$_SAVE_SCRIPT_DIR/log.sh"
source "$_SAVE_SCRIPT_DIR/lib-lock.sh"
source "$_SAVE_SCRIPT_DIR/lib-staging-lock.sh"
# #1134. A missing file leaves _remember_git_common_dir undefined, which the capture
# below reads as "could not tell" (state unknown) -- the closed answer, not a crash.
# Tested first, not `source ... || true`: bash 3.2 (the macOS /bin/bash) ends a
# non-interactive script outright when `source` cannot find its file.
if [ -f "$_SAVE_SCRIPT_DIR/lib-git-common-dir.sh" ]; then
    source "$_SAVE_SCRIPT_DIR/lib-git-common-dir.sh"
fi
log "hook" "save-session: PROJECT_DIR=$PROJECT_DIR PIPELINE_DIR=$PIPELINE_DIR PYTHON=$PYTHON REMEMBER_DIR=$REMEMBER_DIR"

# #1134: ask NOW, while PROJECT_DIR is still the checkout it names, which git
# repository the project belongs to, and hand the answer to the after_save hooks.
# They run detached: an orchestrator may remove a linked worktree before the
# git-backup hook fires, or something may re-create the path as a bare stub, and
# a live lookup from there answers "no repository" -- which the hook used to read
# as "so REPO_ROOT is not the project", and committed the memory into it. Three
# states, never an empty string standing for two of them:
#   repo     REMEMBER_PROJECT_COMMON_DIR is the project's git common dir
#   none     git says PROJECT_DIR is not inside a repository (a real answer)
#   unknown  the lookup itself failed -- the hook declines rather than guessing
_project_git_rc=1
if declare -F _remember_git_common_dir >/dev/null; then
    if REMEMBER_PROJECT_COMMON_DIR=$(_remember_git_common_dir "$PROJECT_DIR"); then _project_git_rc=0; else _project_git_rc=$?; fi
else
    REMEMBER_PROJECT_COMMON_DIR=""
fi
if [ "$_project_git_rc" = 0 ]; then
    REMEMBER_PROJECT_GIT_STATE=repo
else
    REMEMBER_PROJECT_COMMON_DIR=""
    if [ "$_project_git_rc" = 3 ]; then
        REMEMBER_PROJECT_GIT_STATE=none
    else
        REMEMBER_PROJECT_GIT_STATE=unknown
        log "git-backup" "could not determine which git repository PROJECT_DIR ($PROJECT_DIR) belongs to; the backup hook will decline to commit until a save can tell"
    fi
fi
export REMEMBER_PROJECT_COMMON_DIR REMEMBER_PROJECT_GIT_STATE

LOCK_DIR="${REMEMBER_DIR}/tmp/save.lock"
# How long the backgrounded NDC commit waits for the save lock before giving up
# and leaving now.md alone (#223). See Step 8 for why this is not the parent's
# timeout 0. Env-overridable so the concurrency tests can drive the timeout path
# without pinning a lock for half a minute — same shape as _LOCK_ADOPT_AFTER.
NDC_COMMIT_LOCK_TIMEOUT="${REMEMBER_NDC_COMMIT_LOCK_TIMEOUT:-30}"
MEMORY_FILE="${REMEMBER_DIR}/now.md"
# Monotonic counter, bumped by every NDC commit that lands (#614). The
# byte-count staleness check below (NDC_LIVE_BYTES < NDC_SRC_BYTES) only
# catches a replacement that ends up SHORTER than the snapshot it is being
# checked against. Two overlapping NDC rounds -- reachable when a second
# round's cooldown gate opens while the first round's Haiku call, or its own
# NDC_COMMIT_LOCK_TIMEOUT wait, is still in flight (e.g. a laptop sleep/wake
# spanning the hour-long cooldown) -- can have the FIRST round's commit
# already retire+replace now.md with its own tail before the SECOND round
# reaches its own commit check. If enough was appended in between that the
# replacement is still >= the second round's now-meaningless offset, the size
# check alone passes and `tail -c +N` slices into bytes the second round's
# own Haiku call never summarized -- content that then exists nowhere. See
# Step 8 for where this is read and bumped, both under LOCK_DIR.
NDC_GEN_FILE="${REMEMBER_DIR}/tmp/ndc-generation"
# Read NDC_GEN_FILE, distinguishing "never created" (legitimately generation 0
# -- no commit has ever landed) from "exists but a read of it failed" (a
# permission or I/O error, or a reader racing the truncating `>` this file's
# own writer uses to bump it below). #614's mismatch check compares two such
# reads; collapsing both failure shapes to the same 0 -- what a bare
# `cat ... || echo 0` does -- makes two independent failures compare equal to
# each other and to a legitimately absent file, and the guard goes silent
# exactly when it can least afford to (#619). Echoes a generation number, or
# the literal "unreadable", which a numeric generation can never equal.
ndc_read_gen() {
    # -e follows a symlink and is false for BOTH "nothing was ever created
    # here" and "a symlink was created here and its target is now gone" --
    # it cannot tell those apart. -L catches the second: a path that is a
    # symlink, dangling or not, is a path something created, so it belongs
    # on the "exists" side of this check, falling through to the failed
    # `cat` below rather than being read as a fresh, legitimate 0.
    if [ ! -e "$NDC_GEN_FILE" ] && [ ! -L "$NDC_GEN_FILE" ]; then
        echo 0
        return 0
    fi
    # Something is at this path but is not a REGULAR file -- a FIFO, a
    # character device, a directory, a socket, or a symlink to one of
    # those. `cat` on a directory fails fast, but `cat` on a FIFO with no
    # writer present BLOCKS forever (no O_NONBLOCK, no timeout anywhere in
    # this script), and `cat` on a character device like /dev/zero streams
    # unboundedly into the capture below instead of ever hitting EOF. -f
    # follows symlinks to their final target, so this also catches a
    # symlink into a FIFO. Same check ts_marker_read() below already makes
    # for its own marker file (#625); backported here for #634 (#619's own
    # fix only widened the existence test, never added this one). Every
    # such case is "unreadable" -- a value this generation counter can
    # never legitimately hold -- without ever attempting to read it.
    if [ ! -f "$NDC_GEN_FILE" ]; then
        echo unreadable
        return 0
    fi
    local _ndc_gen
    _ndc_gen=$(cat "$NDC_GEN_FILE" 2>/dev/null)
    if [ -z "$_ndc_gen" ] || [[ "$_ndc_gen" == *[!0-9]* ]]; then
        echo unreadable
    else
        echo "$_ndc_gen"
    fi
}
# Same shape as ndc_read_gen above, generalised to any timestamp marker file:
# echoes 0 only when the marker was never created (see the -e/-L comment
# inside ndc_read_gen above for why a DANGLING symlink is NOT this case --
# -L is true for it, so it falls through to "unreadable" below instead, the
# same as ndc_read_gen's own dangling-symlink handling), and the literal
# "unreadable" when it exists but a read of it failed, or is not a plain
# regular file (see the type check below), or produced something that is
# not a plain non-negative integer -- a value neither state can ever equal.
# Reused at both COOLDOWN_MARKER and NDC_MARKER below
# so the collapse #619 fixed for NDC_GEN_FILE -- `cat FILE 2>/dev/null ||
# echo 0`, which cannot tell "never created" from "a read failed" -- does not
# reappear at either one (#625). Lower stakes here than at NDC_GEN_FILE: an
# unreadable marker reads as maximally old, so the cooldown it guards is
# bypassed (an extra Haiku call) rather than data silently lost -- but a
# durably unreadable marker (crashed mid-write, replaced by a directory,
# permissions never fixed) was defeating that cooldown on every single
# invocation with nothing in the log to say so, which is the same silence
# #619 closed, just with a cheaper failure mode.
ts_marker_read() {
    local _marker="$1"
    if [ ! -e "$_marker" ] && [ ! -L "$_marker" ]; then
        echo 0
        return 0
    fi
    # Something is at this path (or a symlink chains to something, dangling
    # or not) but is not a REGULAR file -- a directory, a FIFO, a socket, a
    # device, or a symlink to one of those. `cat` on a directory fails fast,
    # but `cat` on a FIFO with no writer present BLOCKS forever (no O_NONBLOCK,
    # no timeout anywhere in this script), and `cat` on a character device
    # like /dev/zero streams unboundedly into the capture below instead of
    # ever hitting EOF. -f follows symlinks to their final target, so this
    # also catches a symlink into a FIFO. Every such case is "unreadable" --
    # a value this marker can never legitimately hold -- without ever
    # attempting to read it, so a marker of the wrong TYPE degrades to a
    # WARNING the same as an unreadable one, rather than hanging the whole
    # script on the read this function exists to make safe (self-review, #625).
    if [ ! -f "$_marker" ]; then
        echo unreadable
        return 0
    fi
    local _val
    _val=$(cat "$_marker" 2>/dev/null)
    if [ -z "$_val" ] || [[ "$_val" == *[!0-9]* ]]; then
        echo unreadable
    else
        echo "$_val"
    fi
}
# The write-side twin of the type check every marker READ above carries
# (#653, release gate 3 finding on v0.31.0). `{ … > "$FILE"; } 2>/dev/null
# || true` looks like it degrades a bad marker, and for a permission
# failure it does -- but a `>` on a FIFO with no reader blocks in open(2)
# before any redirection error exists for the `2>/dev/null` or the `|| true`
# to catch. So a FIFO at $COOLDOWN_MARKER passed ts_marker_read() as
# `unreadable`, was reported, and then hung the post-save write while this
# process still held LOCK_DIR -- the hang #634/#642 were opened to remove,
# one line later, with every later save queueing behind it. Every marker
# write goes through this; the guard is the same `-f` the reads use, so a
# marker of the wrong TYPE is refused and reported rather than opened.
# tests/test_marker_write_fifo_653.py pins both the helper and that every
# write site is behind it.
marker_write_ok() {
    local _path="$1" _tag="$2"
    if [ -e "$_path" ] && [ ! -f "$_path" ]; then
        # "could not write" is the phrase every marker-write WARNING in this
        # file shares and its tests key on; this is one more reason it could
        # not, not a new class of message.
        report_error "$_tag" "WARNING: could not write $_path -- it exists but is not a regular file, and opening it is refused (a FIFO here would block this process forever). Remove or replace it."
        return 1
    fi
    return 0
}
# Which day now.md's contents belong to (#141) — see Step 7.
NOW_DAY_FILE="${REMEMBER_DIR}/tmp/now-day"
LAST_SAVE_FILE="${REMEMBER_DIR}/tmp/last-save.json"
COOLDOWN_MARKER="${REMEMBER_DIR}/tmp/last-save-ts"
# #1056 gap 1's second defence: written right before Step 7's save-position
# call, the one write that can fail AFTER now.md's append already succeeded.
# A caller this file's own EXIT_RETRYABLE_BEFORE_WRITE cannot gate -- a human
# re-running `save-session.sh --force` by hand, or a later cooldown tick --
# would otherwise re-extract and re-summarize the same unadvanced span into a
# SECOND now.md entry. Resolved at the top of every invocation, before this
# run touches anything of its own; see there.
PENDING_POSITION_MARKER="${REMEMBER_DIR}/tmp/pending-position"
TODAY_DATE=$(_remember_date +%Y-%m-%d)
CLEANUP_FILES=()
# The trap below REPLACES the cleanup trap lib-memory-dir.sh installed for
# $REMEMBER_CONFIG (bash keeps a single EXIT trap), so remove it here too.
CLEANUP_FILES+=("$REMEMBER_CONFIG")

# HAVE_LOCK: only release LOCK_DIR if THIS process actually owns it. The trap
# is installed before acquisition — so it also fires on the "someone else holds
# it, skipping" exit — and cleanup() used to unlink the lock unconditionally.
# That let a session which correctly skipped delete the *holder's* lock, so a
# third process could then acquire while the first was still running: two
# concurrent save-session.sh, two Haiku calls, two position writes (#168).
HAVE_LOCK=false

# Release the lock (only if we own it) and remove all temp files on exit.
cleanup() {
    # `|| true`: lock_release legitimately returns 1 (it refuses to release a
    # lock it does not own), and under `set -e` a bare failing command aborts
    # the trap — so the `rm -f` below would never run and the script's exit
    # status would be silently rewritten to 1.
    [ "$HAVE_LOCK" = true ] && { lock_release "$LOCK_DIR" || true; }
    rm -f "${CLEANUP_FILES[@]}"
}
trap cleanup EXIT

# --- Parse args ---
# Moved ahead of lock acquisition (#369): --force has to be known BEFORE the
# lock is taken, because the two callers need different acquisition
# strategies (see below), and reading argv has no side effect that ordering
# could break.
DRY_RUN=false
FORCE=false
SESSION_ID=""
# `[ ]` tests, not a `case` with a catch-all `*)` arm inside this loop
# (#898 round 7 -- that shape is one the plugin directory's scanner
# holds a submission on).
for arg in "$@"; do
    if [ "$arg" = "--dry" ]; then
        DRY_RUN=true
    elif [ "$arg" = "--force" ]; then
        FORCE=true
    else
        SESSION_ID="$arg"
    fi
done

# --- Lock (mkdir acquisition, rename-based stale takeover — see lib-lock.sh) ---
# Two acquisition strategies, not one (#369). A PLAIN call (post-tool-hook.sh's
# background fork, or a bare `save-session.sh <id>`) still uses timeout 0: a
# save that loses the race skips rather than queues, because two saves of the
# same session back to back have nothing to add to each other and the next
# tool call brings another one along in seconds. That reasoning does not carry
# over to --force. session-end-hook.sh forks `save-session.sh --force` as the
# session's LAST chance to flush, moments after post-tool-hook.sh's own
# background save may have just taken the lock for the same span — timeout 0
# then loses a race it was never trying to win, and used to exit 0 having
# saved nothing, indistinguishable from a genuine no-op.
#
# So a FORCED call waits, bounded, instead of failing on contact: long enough
# to outlast an ordinary save (NDC's own commit-lock wait is 30s, reused here
# as the same order of magnitude — see NDC_COMMIT_LOCK_TIMEOUT above), short
# enough not to hang the session-end hook, which backgrounds this call
# specifically so a slow flush cannot block Claude Code's own hook timeout
# (see session-end-hook.sh). Env-overridable so a test can drive the timeout
# path without waiting out the real default, same shape as
# REMEMBER_NDC_COMMIT_LOCK_TIMEOUT above.
#
# This is a bounded RETRY, not a second writer: --force still waits for the
# SAME mutex, never bypasses it. Two concurrent writers to now.md was
# considered and rejected — that reintroduces the #142/#168 class of bug this
# lock exists to prevent, to buy back a race that a longer wait already
# closes in the overwhelming majority of cases.
#
# The failure that remains — the holder outlives even this wait — must not be
# silent (#369's actual complaint). It exits 1, distinct from the plain
# path's exit 0, and session-end-hook.sh already checks that exit code and
# calls report_error on nonzero: this makes that existing check see the
# failure instead of a false all-clear.
FORCE_LOCK_TIMEOUT="${REMEMBER_FORCE_LOCK_TIMEOUT:-30}"
if [ "$FORCE" = true ]; then
    if lock_acquire "$LOCK_DIR" "$FORCE_LOCK_TIMEOUT"; then
        HAVE_LOCK=true
    else
        log "lock" "ERROR: --force waited ${FORCE_LOCK_TIMEOUT}s for save.lock and another save still held it -- nothing was flushed this call"
        exit 1
    fi
else
    if lock_acquire "$LOCK_DIR" 0; then
        HAVE_LOCK=true
    else
        debug_enabled 1 && log "lock" "another save holds the lock, skipping"
        exit 0
    fi
fi

# Resolve any pending-position marker left by a PREVIOUS run's half-success
# (#1056 gap 1's second defence -- see PENDING_POSITION_MARKER's own comment
# above) before this run touches anything of its own. Under the save.lock
# already held above, and independent of which session THIS invocation is
# about to process: the marker names its own session/position/envelope, and
# resolving it here means a stuck one from session A does not wait for
# session B to invoke this script.
if [ -f "$PENDING_POSITION_MARKER" ]; then
    _pend_session="" ; _pend_position="" ; _pend_envelope=""
    IFS=$'\t' read -r _pend_session _pend_position _pend_envelope < "$PENDING_POSITION_MARKER" 2>/dev/null || true
    if [ -n "$_pend_session" ] && [ -n "$_pend_position" ] && [ -n "$_pend_envelope" ]; then
        log "write" "recovering an interrupted position write from a previous run (session ${_pend_session}, position ${_pend_position}) -- now.md already holds that entry; only its position record was missing"
        if (cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell save-position "$LAST_SAVE_FILE" "$_pend_session" "$_pend_position" "$_pend_envelope"); then
            rm -f "$PENDING_POSITION_MARKER" 2>/dev/null
        else
            log "write" "WARNING: could not recover the pending position marker at $PENDING_POSITION_MARKER -- will retry on the next invocation"
        fi
    else
        # Unreadable or only partially written -- cannot safely replay a
        # garbled session id or position (it could advance the WRONG
        # session's cursor). Drop it rather than loop on it forever; the
        # worst case is one already-saved entry whose position lags, which
        # is exactly the state this run started in before this block existed.
        rm -f "$PENDING_POSITION_MARKER" 2>/dev/null
    fi
fi

SESSION_DIR_PATH="$(claude_projects_dir)/$(session_dir_slug "$PROJECT_DIR")"
if [ -z "$SESSION_ID" ]; then
    LATEST_JSONL=$(ls -t "$SESSION_DIR_PATH"/*.jsonl 2>/dev/null | head -1)
    SESSION_ID=$(basename "$LATEST_JSONL" .jsonl)
fi

# --- Validate session ID (UUID format: hex + hyphens only) ---
# Anchored to a hex digit at position 1 (#500): the un-anchored
# `^[a-f0-9-]+$` admitted a leading hyphen, so an option-shaped id
# ("-e", "--", "-adef") could reach this far and then, further down,
# REMEMBER_BRANCH_CMD's own argv[1] -- read as a flag by whatever
# argument parser the operator's resolver happens to use. A session id
# is never meant to start with '-'; the anchor just says so.
if ! [[ "$SESSION_ID" =~ ^[a-f0-9][a-f0-9-]*$ ]]; then
    log "save" "ERROR: invalid session ID: $(echo "$SESSION_ID" | head -c 40)"
    exit 1
fi

# --- Cooldown ---
[ "$FORCE" = true ] && log "force" "bypassing cooldown + min msgs"
if [[ ( -e "$COOLDOWN_MARKER" || -L "$COOLDOWN_MARKER" ) && "$DRY_RUN" != true && "$FORCE" != true ]]; then
    LAST_MOD=$(ts_marker_read "$COOLDOWN_MARKER")
    if [ "$LAST_MOD" = "unreadable" ]; then
        # #625: this marker exists but neither this read nor an earlier one
        # got usable content from it -- either the read itself failed (a
        # permission or I/O error, a non-regular file such as a directory)
        # or it succeeded and returned something that is not a plain
        # timestamp (empty, or corrupted by an interrupted write). Either
        # way this round cannot trust the value. That is NOT the same fact
        # as "no save has ever landed", which is what a bare
        # `cat ... || echo 0` used to make it look like -- silently, forever,
        # on every single invocation, for a marker that is durably broken
        # rather than merely racing a writer. Fail OPEN (proceed with the
        # save; see the module-level discussion of ts_marker_read above for
        # why that is the right call here) but SAY SO.
        report_error "cooldown" "WARNING: $COOLDOWN_MARKER exists but its value could not be used (a read failure, or content that is not a plain timestamp) -- treating the cooldown as expired and saving now. This will recur on every save until the marker holds a valid timestamp again, or is removed."
        LAST_MOD=0
    fi
    # By this point LAST_MOD is always "0" or all-digits: ts_marker_read
    # above already intercepts anything else (a failed read, or content that
    # is not a plain timestamp) and this if/fi already converted its
    # "unreadable" sentinel to 0. So the digits test a few lines down -- and the
    # multi-paragraph history below explaining what happens when *raw,
    # unvalidated* marker content reaches `$(( ))` -- describes a route that
    # can no longer be taken through THIS read site. It is kept as a
    # defensive backstop (a value slipping past ts_marker_read some other
    # way, or a future edit that reads $COOLDOWN_MARKER directly again) and
    # because moving 30 years of #326/#258 history for a case that no longer
    # fires costs more than the one stale sentence, but do not read the
    # comment block below as describing THIS path's normal behaviour anymore
    # (#625).
    #
    # Unvalidated file content inside $(( )) is evaluated as an ARITHMETIC
    # EXPRESSION, so one stray byte is a syntax error, not a bad number. Same
    # read, same guard, as 50-git-backup.sh's cooldown marker (#258).
    #
    # What it costs, measured on bash 3.2.57 and 5.2.37: bash abandons the
    # ENTIRE if/then body and resumes after `fi`. So the `[ "$ELAPSED" -lt ... ]`
    # below is never reached, `exit 0` never runs, and this save skips its
    # cooldown -- one stderr line the only trace. Nothing dies: `set -e` is not
    # involved, and neither is `set -u` (which 50-git-backup.sh sets and this
    # file does not) -- $ELAPSED is inside the abandoned body, so no unbound
    # variable is ever referenced there either.
    #
    # Scope it honestly, and the honest scope is narrower than this comment used
    # to claim (#326). For a marker bash cannot PARSE, `date +%s >
    # "$COOLDOWN_MARKER"` sits below the `fi`, so it runs regardless and the
    # marker SELF-HEALS: one corruption, one skipped cooldown. That was written
    # as though it covered every corrupt marker. It does not. A marker that
    # parses and is merely OUT OF RANGE takes the `exit 0` below instead, which
    # is ABOVE that line — handled explicitly now, in the range arm. The
    # confident wrong scoping outlived the CHANGELOG correction at v0.17.0 by a
    # release, which is the whole reason #326 had to be reopened. The guard is
    # worth having
    # because unvalidated file content in an arithmetic evaluator is a sink in
    # its own right (BashPitfalls #7), and because an unexplained diagnostic in
    # hook-errors.log is visible to users since #277.
    #
    # 10# is for "08"/"09": all-digits, so they pass the case, and are then read
    # as octal ("value too great for base"). Reachable only via a corrupt
    # marker -- which is this guard's entire premise. It goes after the case,
    # never instead of it: 10# on an empty string is itself an error on bash 5.
    #
    # The case also rejects a marker padded with spaces, which arithmetic would
    # have accepted. Deliberate, and the same call #258's guard makes.
    if [ -z "$LAST_MOD" ] || [ "${LAST_MOD#*[!0-9]}" != "$LAST_MOD" ]; then
        LAST_MOD=0
    fi
    ELAPSED=$(( $(date +%s) - 10#$LAST_MOD ))
    SAVE_COOLDOWN=$(config ".cooldowns.save_seconds" 120)
    if [ "$ELAPSED" -lt 0 ]; then
        # The case above validates SYNTAX, not RANGE (#326). A marker AHEAD of
        # now is all digits, so it is accepted, and it makes ELAPSED negative --
        # which reads as "deep inside the window" and takes the exit below. That
        # exit sits above `date +%s > "$COOLDOWN_MARKER"`, so the self-heal the
        # paragraph above promises is unreachable on exactly this path and the
        # throttle stays on until the wall clock passes the marker. Permanent,
        # and until now completely mute.
        #
        # How it happens without corruption: an NTP step backwards, a VM
        # snapshot restore, a container clock jump, a store on a share with a
        # skewed clock. NOT a timezone or DST change -- epoch seconds do not
        # move for those, which is why proceeding here costs one extra save
        # rather than mis-throttling a laptop that suspended over a boundary.
        #
        # PROCEED, reset, and SAY SO -- three states, not two. Clamping in
        # silence would trade a mute stuck throttle for a mute wrong value,
        # which is the same defect one layer along.
        report_error "cooldown" "WARNING: $COOLDOWN_MARKER is $(( 0 - ELAPSED ))s ahead of now -- the clock moved back, or the marker is corrupt in a way a digits-only check cannot see. Resetting it and saving; the cooldown resumes from now."
        # #643: same `{ ...; }` grouping as the guarded write below -- a bare
        # `2>/dev/null` placed AFTER a `>` redirection only takes effect once
        # that redirection has already succeeded, so a failing `>` here (this
        # self-heal write, not the guarded one #635 fixed) would otherwise
        # leak bash's own raw diagnostic before the suppression applies.
        if marker_write_ok "$COOLDOWN_MARKER" cooldown; then
            { date +%s > "$COOLDOWN_MARKER"; } 2>/dev/null || true
        fi
    elif [ "$ELAPSED" -lt "$SAVE_COOLDOWN" ]; then
        debug_enabled 1 && log "cooldown" "${ELAPSED}s < ${SAVE_COOLDOWN}s, skip"
        exit 0
    fi
fi

# --- Dispatch: before_save ---
dispatch "before_save"

# --- Step 1: Extract ---
log "extract" "session $SESSION_ID"
assign_kv <<< "$(cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell extract "$SESSION_ID" "$PROJECT_DIR")"
# #695: the bridge is load-bearing, so its failure must be said here rather
# than discovered three layers down. `pipeline.shell extract` ALWAYS prints
# EXTRACT_FILE; an empty one means the line did not survive the crossing --
# the locale bug fixed in log.sh's assign_kv dropped exactly this variable
# (its name carries an "I", which tr_TR collation puts outside [A-Z]), and
# any future reason for the same absence is no less serious.
#
# Failing closed is not caution, it is the difference between one accurate
# line and 5,071 useless ones. The counts have no "I" in their names, so
# they arrived intact, passed the "0 exchanges" gate below, and carried the
# run all the way to build-prompt with an empty path -- where Python raised
# `FileNotFoundError: [Errno 2] No such file or directory: ''`, a trace
# naming neither the bridge nor the locale, once per save, forever. Note the
# cooldown marker is already written by the time we get here: continuing
# past this point does not "try again later", it burns the span.
if [ -z "${EXTRACT_FILE:-}" ]; then
    report_error "extract" "FAILED: the extract step produced no EXTRACT_FILE. Every variable it prints crosses into this script through assign_kv, so an absent one means the bridge lost it, not that there was nothing to extract. Stopping here rather than calling build-prompt with an empty path (#695)."
    exit 1
fi
CLEANUP_FILES+=("$EXTRACT_FILE")
# #625: unguarded, this write crashes the WHOLE script under `set -e` when
# the marker cannot be written -- the same durable state (a directory in its
# place, or a permission that blocks both read and write) that makes
# ts_marker_read report "unreadable" above. That is a harder failure than
# the "fails open to an extra Haiku call" this cooldown is documented to
# cost: the save that just ran would be lost entirely, past the point of no
# return, rather than merely re-running its cooldown next time. Guarded the
# same way the self-heal write in the ELAPSED<0 branch already is, so a
# durably broken marker degrades to "the cooldown keeps re-triggering" (a
# warning already given above) instead of "this save never completed".
# #635: `2>/dev/null` placed AFTER a `>` redirection only takes effect once
# that redirection has already succeeded -- a failing `>` (the marker is a
# directory, a permission is denied, etc.) is reported by bash to the REAL
# stderr before `2>/dev/null` is ever applied, leaking bash's own raw
# diagnostic line (into the agent's stream, or duplicated into
# hook-errors.log alongside the WARNING below, depending on what already
# redirected fd 2 upstream) rather than being silenced by it. Wrapping the
# whole write in a `{ ...; }` group applies `2>/dev/null` to the group as a
# unit, suppressing the group's own redirection failure too -- kept (rather
# than dropped) so this line degrades identically whether the surrounding
# process already flattened stderr or not.
if marker_write_ok "$COOLDOWN_MARKER" cooldown; then
    { date +%s > "$COOLDOWN_MARKER"; } 2>/dev/null \
        || report_error "cooldown" "WARNING: could not write $COOLDOWN_MARKER after this save -- the cooldown will not reflect it, and every future save will hit the same unreadable/unwritable marker until it is fixed or removed."
fi
if [ "$ENVELOPE" = "unrecognised" ]; then
    # A transcript shape neither Claude Code nor Codex wrote -- NOT a quiet
    # session. Reporting it as "0 exchanges" would be indistinguishable from
    # one, which is exactly the silent failure #443 exists to prevent.
    log "extract" "unrecognised transcript envelope, 0 exchanges read (not a quiet session -- see pipeline/host.sniff_envelope)"
else
    log "extract" "${EXCHANGE_COUNT} exchanges (${HUMAN_COUNT} human)"
fi

# Nothing in this span at all: advance the saved position before leaving (#147).
# The position is only written after a *successful* save (:211), so an early exit
# here used to leave the cursor where it was — and since the cooldown marker at
# :131 *is* written, the next run re-extracted the identical span and exited
# identically, once per cooldown window, forever. There is nothing to summarize
# in an empty span, so advancing loses no memory and breaks the loop.
#
# "unrecognised" is NOT the same zero as a genuinely quiet session (#450): the
# span was never actually read, only skipped, so simply advancing here would
# make it unrecoverable the moment a later build learns to parse this
# envelope. The position still advances -- that is what keeps #147's loop
# closed -- but $ENVELOPE and $SKIP_LINES ride along to `save-position`,
# which quarantines the span (in unread-envelope.json, keyed by session) at
# its earliest still-unread point instead of losing it. A future run of THIS
# session, once its envelope is recognised, resumes extraction from the
# quarantine point rather than from $POSITION, and the quarantine is cleared
# the moment that happens. See pipeline.extract.mark_unread_envelope /
# clear_unread_envelope and pipeline.shell.cmd_save_position for the other
# half.
if [ "$EXCHANGE_COUNT" -eq 0 ]; then
    if [ "$DRY_RUN" = false ]; then
        # #575: a KNOWN envelope (today, only "antigravity") can still read
        # 0 exchanges because every step in the span had a `type` this
        # build's pipeline.host adapter cannot map to a role -- the same
        # unrecoverable-silent-loss shape "unrecognised" exists to prevent,
        # just discovered one level deeper (the file WAS placed, but part of
        # it could not be read). Route it through the identical #450
        # quarantine by passing "unrecognised" as the envelope save-position
        # sees, even though $ENVELOPE itself (used for logging above and
        # everywhere else) stays the real, honest host name.
        if [ "$ENVELOPE" = "unrecognised" ]; then
            log "extract" "unrecognised envelope, skip -- position -> $POSITION (span quarantined from line $SKIP_LINES for a future build)"
            SAVE_ENVELOPE="$ENVELOPE"
        elif [ "$ENVELOPE_HAS_UNMAPPED_STEP" = "1" ]; then
            log "extract" "$ENVELOPE envelope with an unmapped step type, skip -- position -> $POSITION (span quarantined from line $SKIP_LINES for a future build)"
            SAVE_ENVELOPE="unrecognised"
        else
            log "extract" "0 exchanges, skip -- position -> $POSITION"
            SAVE_ENVELOPE="$ENVELOPE"
        fi
        cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell save-position "$LAST_SAVE_FILE" "$SESSION_ID" "$POSITION" "$SAVE_ENVELOPE" "$SKIP_LINES"
    else
        log "extract" "0 exchanges, skip (dry run -- position unchanged)"
    fi
    exit 0
fi

# The min-human gate exists to keep greetings and one-liners out of memory. But
# an *agentic* session — many tool calls, few human turns — never clears it, so
# the plugin's core function silently never ran for the whole session (#147,
# #125). Substance is not only measured in human turns: a span with this many
# exchanges is real work, so let it through even when the human count is low.
# Set the threshold to 0 to disable the fallback and keep the strict gate.
MIN_HUMAN=$(config ".thresholds.min_human_messages" 3)
MIN_EXCHANGES=$(config ".thresholds.min_exchanges_without_human" 30)
# A non-numeric value in config.json would abort the script at the comparisons
# below (set -e + ERR trap), turning a typo into "memory silently stopped".
if [ -z "$MIN_HUMAN" ] || [ "${MIN_HUMAN#*[!0-9]}" != "$MIN_HUMAN" ]; then MIN_HUMAN=3; fi
if [ -z "$MIN_EXCHANGES" ] || [ "${MIN_EXCHANGES#*[!0-9]}" != "$MIN_EXCHANGES" ]; then MIN_EXCHANGES=30; fi
if [ "$HUMAN_COUNT" -lt "$MIN_HUMAN" ] && [ "$DRY_RUN" = false ] && [ "$FORCE" != true ]; then
    if [ "$MIN_EXCHANGES" -gt 0 ] && [ "$EXCHANGE_COUNT" -ge "$MIN_EXCHANGES" ]; then
        log "extract" "${HUMAN_COUNT} human < ${MIN_HUMAN} but ${EXCHANGE_COUNT} exchanges >= ${MIN_EXCHANGES}, saving (agentic session)"
    else
        # Deliberately does NOT advance the position: these exchanges are real
        # content, just not enough of it yet. Keeping the cursor lets them be
        # summarized together with the turns that follow. The cost of re-reading
        # is bounded by the save cooldown.
        log "extract" "${HUMAN_COUNT} human msgs < ${MIN_HUMAN}, skip"
        exit 0
    fi
fi

if [ "$DRY_RUN" = true ]; then
    echo ""; echo "=== DRY RUN ==="; echo ""; cat "$EXTRACT_FILE"; echo ""; exit 0
fi

# --- Step 2: Get last entry ---
# Three states, not two (#251). This block used to answer with one of two
# values, and "(no previous entry)" carried both *there is no entry yet* and
# *the entry could not be read* — an absence this script produced, handed to
# the summarizer as an absence in the world. The prompt asks the model to skip
# work already covered by the previous entry, so a false empty removes its dedup
# anchor and its SKIP anchor at once, and the previous span is written back into
# now.md: the damage #142/#224/#250 close from the other end.
#
# The old line was `A && B || C`, which is not if/else: when `A` holds and `B`
# *fails*, `C` runs too, and `C`'s `>` overwrites anything `B` wrote — including
# a partial read. Rewritten as real branches so a failed read is its own case.
#
# The save is NOT failed on this: a span that never reaches memory cannot be
# recovered, while a summary written without dedup context is visible in now.md
# and can be. Same trade as the NDC tail arm below (see Step 8) — report the
# read you could not make, do not act on a value you do not have.
NO_PREVIOUS_ENTRY="(no previous entry)"
LAST_ENTRY_UNAVAILABLE="(previous entry unavailable -- now.md could not be read; earlier work may already be recorded)"
TMP_LAST_ENTRY=$(mktemp "${TMPDIR:-/tmp}"/remember-last-entry-XXXXXX)
CLEANUP_FILES+=("$TMP_LAST_ENTRY")
if [ ! -f "$MEMORY_FILE" ]; then
    printf '%s\n' "$NO_PREVIOUS_ENTRY" > "$TMP_LAST_ENTRY"
elif [ ! -r "$MEMORY_FILE" ]; then
    printf '%s\n' "$LAST_ENTRY_UNAVAILABLE" > "$TMP_LAST_ENTRY"
    log "prompt" "ERROR: now.md exists but is not readable -- last entry sent as unavailable, not as absent"
else
    # `grep -n ... | tail -1 | cut` reported the exit status of `cut`, which
    # succeeds on empty input, so grep failing on an unreadable or vanished
    # file was indistinguishable from grep finding no header. grep is run on its
    # own for its status (1 = no match, >1 = error), and the last line is picked
    # with parameter expansion rather than two more unchecked processes.
    LAST_ENTRY_HEADERS=""
    HEADER_GREP_RC=0
    LAST_ENTRY_HEADERS=$(grep -n '^## ' "$MEMORY_FILE") || HEADER_GREP_RC=$?
    if [ "$HEADER_GREP_RC" -gt 1 ]; then
        printf '%s\n' "$LAST_ENTRY_UNAVAILABLE" > "$TMP_LAST_ENTRY"
        log "prompt" "ERROR: header search over now.md failed (grep rc ${HEADER_GREP_RC}) -- last entry sent as unavailable, not as absent"
    else
        LAST_LINE="${LAST_ENTRY_HEADERS##*$'\n'}"
        LAST_LINE="${LAST_LINE%%:*}"
        if [ -z "$LAST_LINE" ] || [ "${LAST_LINE#*[!0-9]}" != "$LAST_LINE" ]; then LAST_LINE=""; fi
        if [ -z "$LAST_LINE" ]; then
            printf '%s\n' "$NO_PREVIOUS_ENTRY" > "$TMP_LAST_ENTRY"
        elif tail -n +"$LAST_LINE" "$MEMORY_FILE" > "$TMP_LAST_ENTRY"; then
            :
        else
            # Whatever tail managed to write is discarded deliberately: a
            # half-read entry is still a claim about now.md that this script
            # cannot stand behind, and a mid-word truncation reads to the
            # summarizer as content rather than as damage.
            printf '%s\n' "$LAST_ENTRY_UNAVAILABLE" > "$TMP_LAST_ENTRY"
            log "prompt" "ERROR: reading the last entry from now.md failed -- sent as unavailable, not as absent (this save may duplicate work already recorded)"
        fi
    fi
fi

# --- Step 3: Build prompt ---
# BRANCH RESOLUTION START -- identity slot for the "## HH:MM | <branch>" header.
# Order:
#   1. $REMEMBER_BRANCH wins when set. Empty string is treated as unset so an
#      accidental `export REMEMBER_BRANCH=` doesn't propagate.
#   2. $REMEMBER_BRANCH_CMD, invoked as `$REMEMBER_BRANCH_CMD "$SESSION_ID"`.
#      Sessions of one project share $PROJECT_DIR, so step 3 below resolves
#      to the SAME branch for every one of them -- concurrent sessions in a
#      single project need a slot that differs per writer, and $SESSION_ID is
#      the value already in scope that does (#481). What a session id should
#      map to is site-specific (a local registry of named sessions, a short
#      hash, ...), so this is a hook rather than a new built-in default.
#      A non-zero exit or empty stdout falls through to step 3 rather than
#      propagating a broken command's silence into the header -- but ONLY
#      when $REMEMBER_BRANCH_CMD failed to run at all is that silent: a
#      command that IS configured and DID fail logs a WARNING first, so a
#      typoed path or a resolver that starts failing later reads as a
#      reported fault rather than as "never configured" (the same reasoning
#      the ERROR logs a few steps above this one already apply to a torn
#      now.md read).
#   3. `git branch --show-current` in $PROJECT_DIR, for users running Claude
#      Code from a non-git directory (e.g. $HOME) this yields nothing.
#   4. The literal "unknown".
#
# $CMD_BRANCH becomes $BRANCH, which is substituted verbatim into the
# summarizer prompt (pipeline/prompts.py's {{BRANCH}}) with no bound of
# its own on embedded control characters (#501). $(...) only strips a
# TRAILING newline, so a resolver that prints more than one line -- or a
# lone carriage return with no line feed, which a naive terminal reads
# as "return to column 0 mid-line" the same way an embedded newline is
# -- would write arbitrary content at column 0 of the prompt. Bounded
# here, before BRANCH is ever set, by rejecting the result outright on
# either character -- same as a non-zero exit or empty stdout above:
# falls through to the git branch lookup, logged the same way, rather
# than silently truncating to the first line (a truncation a reader of
# the log could not tell apart from the resolver only ever having meant
# to print one line).
if [ -n "${REMEMBER_BRANCH:-}" ]; then
    BRANCH="$REMEMBER_BRANCH"
else
    BRANCH=""
    if [ -n "${REMEMBER_BRANCH_CMD:-}" ]; then
        if CMD_BRANCH=$("$REMEMBER_BRANCH_CMD" "$SESSION_ID" 2>/dev/null) && [ -n "$CMD_BRANCH" ]; then
            if [[ "$CMD_BRANCH" == *$'\n'* ]] || [[ "$CMD_BRANCH" == *$'\r'* ]]; then
                log "branch" "WARNING: REMEMBER_BRANCH_CMD ($REMEMBER_BRANCH_CMD) printed multi-line (or carriage-return-bearing) output for session $SESSION_ID -- refusing to use it unbounded, falling back to git branch lookup"
            else
                BRANCH="$CMD_BRANCH"
            fi
        else
            log "branch" "WARNING: REMEMBER_BRANCH_CMD ($REMEMBER_BRANCH_CMD) exited non-zero or printed nothing for session $SESSION_ID -- falling back to git branch lookup"
        fi
    fi
    [ -z "$BRANCH" ] && BRANCH="$(cd "$PROJECT_DIR" && git branch --show-current 2>/dev/null || echo "unknown")"
fi
# BRANCH RESOLUTION END
TIME_FORMAT=$(config ".time_format" "24h")
if [ "$TIME_FORMAT" = "12h" ]; then
    # Force uppercase AM/PM: %p is locale-dependent (lowercase on many Linux systems).
    CURRENT_TIME=$(_remember_date '+%-I:%M %p' | tr '[:lower:]' '[:upper:]')
else
    CURRENT_TIME=$(_remember_date '+%H:%M')
fi
TMP_PROMPT=$(mktemp "${TMPDIR:-/tmp}"/remember-prompt-XXXXXX)
CLEANUP_FILES+=("$TMP_PROMPT")

EXTRACT_MAX_BYTES=$(config ".thresholds.extract_max_bytes" 300000)
# #834: this used to substitute the default silently, so a typo'd config value
# (e.g. "3OOOOO") looked identical to a deliberate 300000 -- nothing in the
# daily log told an operator their override was never read. Same guard shape
# as #816/#821's consolidate_timeout_seconds/ndc_timeout_seconds fix, except
# 0 is never rejected here -- like consolidate_max_bytes (#360), 0 is a
# valid, meaningful value (disables the cap), not a malformed one.
if [ -z "$EXTRACT_MAX_BYTES" ] || [[ "$EXTRACT_MAX_BYTES" == *[!0-9]* ]]; then
    log "prompt" "WARNING: thresholds.extract_max_bytes is not a valid non-negative integer (got '$EXTRACT_MAX_BYTES') -- using default 300000"
    EXTRACT_MAX_BYTES=300000
fi
cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell build-prompt "$EXTRACT_FILE" "$TMP_LAST_ENTRY" "$CURRENT_TIME" "$BRANCH" "$TMP_PROMPT" "$EXTRACT_MAX_BYTES"

[ ! -s "$TMP_PROMPT" ] && { log "prompt" "ERROR: empty"; exit 1; }
grep -q '{{TIME}}\|{{BRANCH}}\|{{LAST_ENTRY}}\|{{EXTRACT}}' "$TMP_PROMPT" && { log "prompt" "ERROR: unsubstituted placeholders in prompt"; exit 1; }

# --- Step 4+5: Call the summarizer (the claude -p invocation lives only in pipeline/summarizer.py) ---
log "summarizer" "calling (branch: $BRANCH)"
HAIKU_STDERR=$(mktemp "${TMPDIR:-/tmp}"/remember-haiku-err-XXXXXX)
CLEANUP_FILES+=("$HAIKU_STDERR")

# A summarization failure leaves the span unsummarized, so the position stays
# put and the span is retried on the next run — that is what we want for a
# transient error (rate limit, network blip). But a *persistent* failure on the
# same span then retries forever, once per cooldown window, and memory never
# advances again: @VictorVvdl hit exactly this for a month (#147). So count
# consecutive failures against the same (session, position) pair and, past
# thresholds.max_summary_failures, give up on that span — advance past it and
# say so loudly. Losing one span is bad; losing every future span is worse.
# Set the threshold to 0 to retry forever (the old behaviour).
FAILURE_MARKER="${REMEMBER_DIR}/tmp/last-summary-failure"
MAX_FAILURES=$(config ".thresholds.max_summary_failures" 3)
if [ -z "$MAX_FAILURES" ] || [ "${MAX_FAILURES#*[!0-9]}" != "$MAX_FAILURES" ]; then MAX_FAILURES=3; fi

# #1052: a reject gate (validate's "not an entry header", or the summarizer's
# own refusal/clarification) is a SUCCESSFUL call that discards real work --
# the counter above only ever caught a FAILED one. Until now the position
# advanced past a rejected span immediately, so a span the model refused
# once was gone for good, never retried. Same shape as record_summary_failure
# above, deliberately a SEPARATE marker/threshold -- doctor.sh's own #1084
# comment already treats "a failed call" and "a successful call that
# discarded its own output" as different failure classes, and sharing one
# counter would let a rejection trip the other one's threshold early, or
# vice versa. Count consecutive rejections of the SAME (session,
# start-of-span) pair and, past thresholds.max_rejected_retries, give up --
# park the raw, unsummarized span text (not just the model's refusal) where
# it can be found, and advance.
#
# Final-review finding: 0 used to mean "retry forever" here too (the same
# convention as MAX_FAILURES) -- but a span the model always refuses then
# blocks every LATER span in the session as well, forever, which is worse
# than the #1052 bug this whole mechanism exists to fix. Disallowed below:
# 0 is clamped to the default instead, with a log line, the same way an
# unparsable value already is just above.
REJECTED_MARKER="${REMEMBER_DIR}/tmp/last-rejected-span"
MAX_REJECTIONS=$(config ".thresholds.max_rejected_retries" 3)
if [ -z "$MAX_REJECTIONS" ] || [ "${MAX_REJECTIONS#*[!0-9]}" != "$MAX_REJECTIONS" ]; then MAX_REJECTIONS=3; fi
if [ "$MAX_REJECTIONS" -eq 0 ]; then
    log "config" "thresholds.max_rejected_retries is 0 ('retry forever') -- that would stall this session's saving entirely on a span the model always refuses, so using the default (3) instead"
    MAX_REJECTIONS=3
fi

# #583: every save-position call site below this point runs only once
# EXCHANGE_COUNT -gt 0 (the EXCHANGE_COUNT -eq 0 branch above already
# quarantines a wholly-unmapped span per #575) -- a give-up, a reject, a
# SKIP, or an ordinary successful append. None of those verdicts says
# anything about an unmapped step that rode along in the SAME span: the
# extract text handed to every one of those paths never included it, so
# whatever the verdict was, the step's content is not in it. $ENVELOPE,
# $ENVELOPE_HAS_UNMAPPED_STEP and $SKIP_LINES are all set once by the
# extract step (:275ish) and never reassigned afterwards -- call-haiku
# prints HAIKU_TEXT_FILE/IS_SKIP/IS_REJECTED/PROVIDER/TK_*, none of which
# collide with these names -- so this generalizes unchanged to every site
# below, mixed span or not: a mapped-only span passes $ENVELOPE straight
# through exactly as before, and a span carrying an unmapped step is routed
# through the identical #450 quarantine mechanism the all-unmapped case
# uses, accepting the same re-extraction/duplicate-summary risk on a future
# recovery that #575 already accepted for that case (see #583's own "what
# would settle it" section for the alternative this deliberately does not
# build: real per-step-range tracking).
save_position_span() {
    if [ "$ENVELOPE" != "unrecognised" ] && [ "$ENVELOPE_HAS_UNMAPPED_STEP" = "1" ]; then
        log "extract" "$ENVELOPE envelope with an unmapped step type, skip -- position -> $POSITION (span quarantined from line $SKIP_LINES for a future build)"
        cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell save-position "$LAST_SAVE_FILE" "$SESSION_ID" "$POSITION" "unrecognised" "$SKIP_LINES"
    else
        cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell save-position "$LAST_SAVE_FILE" "$SESSION_ID" "$POSITION" "$ENVELOPE"
    fi
}

record_summary_failure() {
    [ "$MAX_FAILURES" -eq 0 ] && return 0
    _prev_span_id=""
    _prev_count=0
    if [ -f "$FAILURE_MARKER" ]; then
        read -r _prev_span_id _prev_count < "$FAILURE_MARKER" || true
        if [ -z "$_prev_count" ] || [ "${_prev_count#*[!0-9]}" != "$_prev_count" ]; then _prev_count=0; fi
    fi
    # Final-review finding (adjacent to the #1052 rejection-counter fix
    # below): keyed on $SKIP_LINES, the span's START, not $POSITION (the
    # transcript's current END) -- in a live session $POSITION grows on
    # every later save, so a key built from it never matches twice and this
    # counter would never actually escalate. $SKIP_LINES is set once by the
    # extract step and never reassigned afterwards (see the #583 comment
    # above save_position_span), so it stays stable across every retry of
    # the SAME span.
    _span_id="${SESSION_ID}:${SKIP_LINES}"
    if [ "$_prev_span_id" = "$_span_id" ]; then
        # 10# after the case (#332): a truncated marker read back as "08"
        # would abandon this branch, and the branch is what escalates.
        _count=$(( 10#$_prev_count + 1 ))
    else
        _count=1
    fi

    if [ "$_count" -ge "$MAX_FAILURES" ]; then
        log "summarizer" "WARNING: ${_count} consecutive failures on this span -- dropping it unsummarized and advancing position -> $POSITION (see thresholds.max_summary_failures)"
        save_position_span
        rm -f "$FAILURE_MARKER"
    elif marker_write_ok "$FAILURE_MARKER" summary; then
        echo "$_span_id $_count" > "$FAILURE_MARKER"
        log "summarizer" "failure ${_count}/${MAX_FAILURES} on this span -- will retry next run"
    fi
}

# Sibling of record_summary_failure, same shape, deliberately a separate
# marker/threshold (see the #1052 comment above REJECTED_MARKER): that
# function counts a FAILED call; this one counts a SUCCESSFUL call whose
# reply was rejected (not an entry header, or the model refusing outright).
#
# Unlike the refusal text, which keep_rejected_text parks unconditionally on
# every rejection, the RAW unsummarized span -- $EXTRACT_FILE -- is only
# worth parking once retrying has given up on it: parking it on every single
# rejection would mean re-parking the same span's extract while it is still
# being retried.
#
# Final-review finding: the span-id used to be keyed on $POSITION, which is
# the transcript's CURRENT END (extract.py's total_lines), not the span's
# START -- in a live session every LATER save sees a longer transcript, so
# $POSITION differs on every attempt and this counter never sees the same
# span-id twice. The count reset to 1 every time, the span was never parked,
# and nothing LATER from that session was ever saved while the model kept
# refusing: worse than the original #1052 bug this mechanism exists to fix.
# $SKIP_LINES is the span's START (extract.py's used_skip_lines, == the last
# SAVED position for this session) and is set once by the extract step and
# never reassigned afterwards (see the #583 comment above save_position_span)
# -- stable across every retry of the SAME span, which is what a "same span"
# counter actually needs.
record_rejected_span() {
    local _tag="$1"
    _prev_span_id=""
    _prev_count=0
    if [ -f "$REJECTED_MARKER" ]; then
        read -r _prev_span_id _prev_count < "$REJECTED_MARKER" || true
        if [ -z "$_prev_count" ] || [ "${_prev_count#*[!0-9]}" != "$_prev_count" ]; then _prev_count=0; fi
    fi
    _span_id="${SESSION_ID}:${SKIP_LINES}"
    if [ "$_prev_span_id" = "$_span_id" ]; then
        # 10# for the same reason record_summary_failure reads its own
        # counter this way (#332): a truncated marker read back as "08"
        # would abandon this branch, and the branch is what escalates.
        _count=$(( 10#$_prev_count + 1 ))
    else
        _count=1
    fi

    # Final-review finding: if a rejection happens on the session's LAST
    # flush (session-end's --force recovery), no LATER save exists to retry
    # it -- waiting for $MAX_REJECTIONS consecutive rejections before parking
    # would simply lose the span, never park it at all. $FORCE is this
    # invocation's own flag, set once from argv and never reassigned, so it
    # is already known here whether a later retry can even happen.
    if [ "$_count" -ge "$MAX_REJECTIONS" ] || [ "$FORCE" = true ]; then
        _dropped_dir="${REMEMBER_DIR}/tmp"
        mkdir -p "$_dropped_dir" 2>/dev/null
        _dropped_file="${_dropped_dir}/dropped-span-$(_remember_date +%Y%m%d-%H%M%S)-$$.md"
        if [ "$FORCE" = true ] && [ "$_count" -lt "$MAX_REJECTIONS" ]; then
            _give_up_why="rejected on the session's final flush (--force) -- no later save exists to retry it, so giving up now at ${_count}/${MAX_REJECTIONS} rejections rather than waiting for retries that will never come"
        else
            _give_up_why="${_count} consecutive rejections on this span"
        fi
        # report_error, not log() alone (same #694 shape as the call-haiku
        # failure above): giving up on a span is exactly the silent failure
        # hook-errors.log exists for, and doctor.sh's own "Dropped summarizer
        # spans" section reports against it.
        if [ -n "${EXTRACT_FILE:-}" ] && cp "$EXTRACT_FILE" "$_dropped_file" 2>/dev/null; then
            report_error "$_tag" "WARNING: ${_give_up_why} -- giving up, raw span text kept at $_dropped_file -- advancing position -> $POSITION (see thresholds.max_rejected_retries)"
        else
            report_error "$_tag" "WARNING: ${_give_up_why} -- giving up, advancing position -> $POSITION (could not park raw span text; see thresholds.max_rejected_retries)"
        fi
        save_position_span
        rm -f "$REJECTED_MARKER"
        # Keep the last 20; these are diagnostic, not memory -- same
        # retention keep_rejected_text already applies to tmp/rejected-*.md.
        ls -t "${_dropped_dir}"/dropped-span-*.md 2>/dev/null | tail -n +21 | while read -r _old; do
            rm -f "$_old"
        done
    elif marker_write_ok "$REJECTED_MARKER" rejected; then
        echo "$_span_id $_count" > "$REJECTED_MARKER"
        log "$_tag" "rejected ${_count}/${MAX_REJECTIONS} on this span -- will retry next run"
    fi
}

# Exit code the spawn guard uses to say "declined", as opposed to 1 for
# "failed" (#204). See pipeline/spawn_guard.py — the two must not be conflated,
# because record_summary_failure counts failures against this span and drops it
# after thresholds.max_summary_failures. A cap that is working correctly would
# then destroy the span it protected.
SPAWN_DECLINED_EXIT=3

# `|| { ... }` (not a bare `if [ $? ]`) so a failure is handled under set -e
# instead of tripping the ERR trap at the assignment.
HAIKU_VARS=$(cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell call-haiku "$TMP_PROMPT" 2>"$HAIKU_STDERR") || {
    HAIKU_EXIT=$?
    if [ "$HAIKU_EXIT" -eq "$SPAWN_DECLINED_EXIT" ]; then
        # Declined, not failed: no failure is recorded and the position stays
        # put, so this span is summarized by a later run. Logged as its own word
        # so `grep DECLINED` finds it — a cap that fires has to be visible.
        log "summarizer" "DECLINED: $(head -1 "$HAIKU_STDERR")"
        exit 0
    fi
    # report_error, not log() alone (#694): log() only reaches the daily
    # narrative log, and the CLI's own failure detail -- already dug out of
    # its stdout JSON by pipeline/summarizer.py's _failure_detail() and printed
    # here by `pipeline.shell call-haiku`'s own stderr handler -- is exactly
    # the diagnosis an operator needs when saves silently stop working.
    # Without this, hook-errors.log (what /remember:doctor tails, and what a
    # reporter is asked to paste) says only "exited 1" while the real cause
    # -- an expired token, an exhausted balance, a rate limit -- sat in a
    # second log file nobody was looking at (#693: 12 occurrences over
    # several days before anyone found it).
    report_error "summarizer" "ERROR: $(head -1 "$HAIKU_STDERR")"; record_summary_failure; exit 1
}

assign_kv <<< "$HAIKU_VARS"
CLEANUP_FILES+=("$HAIKU_TEXT_FILE")
# Which model actually ran this call (#1055): MODEL is printed by
# pipeline.shell's call-haiku subcommand (pipeline/summarizer.py resolves
# it -- REMEMBER_MODEL, or the "haiku" default -- for the claude route, and
# reports "codex default" for the codex route, which passes no model flag
# at all). Logged once per call so a Sonnet or Codex user's log says which
# model ran, not just a tag that used to name neither.
log "summarizer" "model: ${MODEL:-unknown}"
log_usage "tokens" "$TK_IN" "$TK_OUT" "$TK_CACHE" "$TK_COST"

HAIKU_TEXT=$(cat "$HAIKU_TEXT_FILE")
# report_error, not log() alone -- same #694 shape as the call-haiku
# failure above: an empty summary is a real, reportable failure and must
# reach hook-errors.log rather than only the daily narrative log.
[ -z "$HAIKU_TEXT" ] && { report_error "summarizer" "ERROR: empty response"; record_summary_failure; exit 1; }

# Park a discarded reply where it can be read later. Three callers now (format
# validator, reject gate, NDC compression) — one copy each drifts, so it lives
# here once.
#
# The timestamp carries $$ because seconds-resolution alone collides: two
# rejections in the same second overwrote each other, and the second one was
# the evidence you actually wanted.
keep_rejected_text() {
    local _src="$1" _tag="$2"
    local _dir="${REMEMBER_DIR}/tmp"
    local _file="${_dir}/rejected-$(_remember_date +%Y%m%d-%H%M%S)-$$.md"
    mkdir -p "$_dir" 2>/dev/null
    # Report what actually happened. The copy used to be silenced with 2>/dev/null
    # and the success line logged unconditionally, so a full disk or a bad
    # permission produced a log entry pointing at a file that was never written.
    if cp "$_src" "$_file" 2>/dev/null; then
        log "$_tag" "rejected text kept at $_file"
    else
        log "$_tag" "WARNING: could not keep rejected text at $_file"
    fi
    # Keep the last 20; these are diagnostic, not memory.
    ls -t "${_dir}"/rejected-*.md 2>/dev/null | tail -n +21 | while read -r _old; do
        rm -f "$_old"
    done
}

# --- Step 5b: Validate format (warn, never discard) ---
# The pattern comes from pipeline/entry_header.py rather than being written out
# here. It used to be spelled once here and differently in consolidate.py — 12h
# accepted here, 24h-only there — and the two only agreed because the header is
# normally rewritten to 24h. The #139 fallback below keeps the model's ORIGINAL
# line when a rewrite would malform it, so an AM/PM header can reach memory that
# consolidation then does not recognise as an entry at all (#177).
ENTRY_HEADER_ERE=$(cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.entry_header --ere entry 2>/dev/null) \
    || ENTRY_HEADER_ERE=''
# A failed lookup must not silently accept everything: fall back to the literal
# pattern rather than to an empty regex, which grep matches against anything.
[ -n "$ENTRY_HEADER_ERE" ] || ENTRY_HEADER_ERE='^## ([0-9]{2}:[0-9]{2}|[0-9]{1,2}:[0-9]{2} (AM|PM)) \|'

if [ "$IS_SKIP" != "true" ]; then
    FIRST_LINE=$(head -1 "$HAIKU_TEXT_FILE")
    if ! echo "$FIRST_LINE" | grep -qE "$ENTRY_HEADER_ERE"; then
        # Not an entry header, so it is not an entry. It used to be logged as a
        # warning and appended anyway (#136), which put a permission prompt in
        # one reporter's now.md — and memory is a summary of summaries, so a
        # bad line does not fade: now.md rolls into today-*.md, then recent.md,
        # then archive.md, each hop compressing it as though it were real work.
        #
        # Dropped rather than kept, but never destroyed: the text goes to
        # tmp/rejected-*.md, so nothing is lost, it simply does not enter the
        # compression chain. #1052: the position does NOT advance on the
        # spot any more -- see record_rejected_span below, which retries the
        # span up to thresholds.max_rejected_retries times before giving up.
        log "validate" "REJECTED (not an entry header): $(echo "$FIRST_LINE" | head -c 80)"
        keep_rejected_text "$HAIKU_TEXT_FILE" "validate"
        # #1052: bounded retry, not an unconditional advance -- see
        # record_rejected_span above. Its own logging covers what used to be
        # the "position -> $POSITION" line here, since the position may not
        # have moved at all.
        record_rejected_span "validate"
        rm -f "$FAILURE_MARKER"
        exit 0
    else
        # --- Step 5c: take the header time back off the model (#139) ---
        # The prompt injects {{TIME}} and says to copy it verbatim, but the
        # model reads a transcript full of other timestamps and sometimes
        # stamps one of those instead. The check above cannot see it — a wrong
        # time is still a well-formed one — so entries landed hours out of
        # order with nothing logged. This is the one field the pipeline knows
        # better than the model, so overwrite rather than validate. A no-op
        # when the model copied it correctly.
        # Split on the pipe itself, not on " | ". The check above only demands a
        # space BEFORE the pipe, so "## 18:30 |main" passes it — and a literal
        # " | " match then finds nothing to strip, leaving the whole original
        # line as the "rest" and writing "## 00:00 | ## 18:30 |main". That is
        # worse than the wrong time it was meant to fix. Any pipes after the
        # first belong to the branch name and are left alone.
        HEADER_REST="${FIRST_LINE#*|}"
        HEADER_REST="${HEADER_REST# }"
        NEW_FIRST_LINE="## ${CURRENT_TIME} | ${HEADER_REST}"
        # Never write a header that would not pass the check above.
        if ! echo "$NEW_FIRST_LINE" | grep -qE "$ENTRY_HEADER_ERE"; then
            log "validate" "WARNING: refusing to rewrite header, result malformed: $(echo "$NEW_FIRST_LINE" | head -c 60)"
            NEW_FIRST_LINE="$FIRST_LINE"
        fi
        if [ "$NEW_FIRST_LINE" != "$FIRST_LINE" ]; then
            NORMALIZED=$(mktemp "${TMPDIR:-/tmp}"/remember-header-XXXXXX)
            { printf '%s\n' "$NEW_FIRST_LINE"; tail -n +2 "$HAIKU_TEXT_FILE"; } > "$NORMALIZED"
            mv "$NORMALIZED" "$HAIKU_TEXT_FILE"
            log "validate" "header time corrected to $CURRENT_TIME (model wrote: $(echo "$FIRST_LINE" | head -c 40))"
        fi
    fi
fi

# --- Step 6: Handle SKIP ---
if [ "$IS_SKIP" = "true" ]; then
    # A model SKIP and a reject-gate match both stay out of memory, but they are
    # not the same event. SKIP means the span held nothing worth recording; a
    # rejection means a span of real work was discarded because the reply came
    # back as a refusal or a clarifying question. Reported identically, the
    # second is invisible: the log reads like a quiet session, memory simply
    # stops growing, and max_summary_failures never notices because that counts
    # hard errors and this call succeeded.
    if [ "${IS_REJECTED:-false}" = "true" ]; then
        log "summarizer" "REJECTED (provider: ${PROVIDER:-claude}; not a summary -- refusal or clarification): $(head -c 80 "$HAIKU_TEXT_FILE" 2>/dev/null)"
        keep_rejected_text "$HAIKU_TEXT_FILE" "summarizer"
        # #1052: distinct from the plain-SKIP path below -- a rejection
        # discards real work, so it gets the bounded retry (see
        # record_rejected_span above), not an unconditional save_position_span.
        record_rejected_span "summarizer"
        rm -f "$FAILURE_MARKER"
        exit 0
    fi
    # provider is logged here (#461): a plain "SKIP" is ambiguous about which
    # route declined once more than one summarizer exists (#460) -- a bare
    # host guess from the branch name or the log's surrounding lines would be
    # reconstruction, the exact failure mode #443's envelope field exists to
    # avoid. This is the value the call itself reported using.
    log "summarizer" "SKIP (provider: ${PROVIDER:-claude}) -- position -> $POSITION"
    save_position_span
    # A SKIP is a successful summarization (the model judged the span not worth
    # recording) and it advances the position, so it must clear the failure
    # count too — otherwise a stale count survives and a later single failure
    # trips the give-up threshold early. #1052: same reasoning for the
    # rejection counter -- a SKIP on a DIFFERENT span than the one that was
    # previously rejected would leave REJECTED_MARKER stale otherwise (in
    # practice the span-id comparison in record_rejected_span already
    # protects against a stale marker misattributing itself to a later span,
    # but clearing it explicitly here matches FAILURE_MARKER's own hygiene
    # rather than relying on that alone).
    rm -f "$FAILURE_MARKER" "$REJECTED_MARKER"
    exit 0
fi

# --- Step 7: Append + save position ---
# Record which day now.md belongs to, when it starts. Entries carry `## HH:MM`
# and nothing else, so once now.md crosses midnight uncompressed there is no
# way to tell from the content which day it came from — and NDC filed it by the
# date it happened to RUN, putting the evening's work at the top of tomorrow's
# file (issue #141).
#
# Kept beside now.md rather than inside it. A marker line in the file would be
# the first thing session-start injects into context and the first thing the
# summarizer reads, for a fact only the pipeline needs.
if [ ! -s "$MEMORY_FILE" ]; then
    # #643: `{ ...; }` grouping -- a bare `2>/dev/null` placed AFTER a `>`
    # redirection only takes effect once that redirection has already
    # succeeded, so a failing `>` (permission denied, NOW_DAY_FILE's parent
    # replaced by something read-only) would otherwise leak bash's own raw
    # diagnostic before the suppression applies (same class as #635).
    if marker_write_ok "$NOW_DAY_FILE" now-day; then
        { printf '%s\n' "$TODAY_DATE" > "$NOW_DAY_FILE"; } 2>/dev/null || true
    fi
fi
# Built beside now.md and renamed over it, not appended in two operations
# (#247). The two appends — a separator, then the entry — are both under
# save.lock, which is correct and which excludes other WRITERS. It excludes no
# reader, and the reader that matters cannot take it: session-start-hook.sh
# sources resolve-paths.sh, detect-tools.sh, bootstrap-dirs.sh, log.sh and
# lib-env-cache.sh, never lib-lock.sh, so lock_acquire is not merely uncalled
# there — it is undefined in that process. Its memory-injection loop is a bare
# `cat "$MFILE"`, and between the two appends there is a whole fork+exec of
# `cat` during which now.md ends in a separator whose entry has not arrived.
# A session start landing there is handed a truncated final entry and has no
# way to know it.
#
# Not a reader lock. #227 measured that hook path at a p50 of 8.7s, #230 exists
# to cut its per-tool-call prefix, and #204 is a user reporting this plugin
# blocking their prompts. Putting session start behind a lock held for the whole
# of a save — including its summarize Haiku call — is a worse trade than the
# tear. The writer carries the atomicity; the reader stays lean.
#
# Not one `cat` of separator-plus-entry either. That closes the process gap and
# leaves the chunk boundaries inside a single write loop, which is a smaller
# window, not no window. A rename has no window at any entry size: the reader
# opens either the old inode or the new one, and both are whole. That is the
# pattern already used four times here — lib-env-cache.sh:170-175 ("Rename, so
# no reader ever parses a partial file"), post-tool-hook.sh:260-262, the NDC
# commit (#245), the consolidation staging tail (#249). This was the call site
# that had not adopted it.
#
# The cost is a full copy of now.md per save, on a path that has just spent
# seconds in a model call. now.md is compressed by NDC and is kilobytes; the
# copy is not measurable against the Haiku call it follows.
#
# A crash between mktemp and mv leaves a stray sibling. Inert — .remember's
# .gitignore is '*', doctor.sh globs `now.md` exactly, and the name deliberately
# does not end in .md so neither today-*.md nor session-start injection can see
# it — but it would accumulate forever, so sweep first. Safe: this block is the
# only thing that creates these, it runs under save.lock, and NDC's sweep uses a
# different glob (now.md.ndc-*).
append_failed() {
    rm -f "$APPEND_TMP" 2>/dev/null
    log "write" "ERROR: cannot write now.md -- $1"
    exit 1
}
rm -f "${MEMORY_FILE}".append-* 2>/dev/null
APPEND_TMP=$(mktemp "${MEMORY_FILE}.append-XXXXXX") || {
    log "write" "ERROR: cannot write now.md -- no temp could be created beside it"
    exit 1
}
# `2>&1 >file` — stderr to the capture, THEN stdout to the file, in that order.
# A read error on now.md has to be fatal rather than silent: staging only the
# new entry would commit a now.md holding nothing but it, which is the whole
# file lost to fix a torn boundary.
if [ -f "$MEMORY_FILE" ]; then
    APPEND_ERR=$(cat "$MEMORY_FILE" 2>&1 > "$APPEND_TMP") \
        || append_failed "could not copy the existing now.md: ${APPEND_ERR:-unknown error}"
fi
APPEND_ERR=$({ printf '\n' && cat "$HAIKU_TEXT_FILE"; } 2>&1 >> "$APPEND_TMP") \
    || append_failed "could not stage the entry: ${APPEND_ERR:-unknown error}"
# Checked, and fatal (#243). save-position runs a few lines below and is what
# tells the next run this span is done; advancing it for an entry that never
# reached now.md drops the span from every future extract, silently. Exiting
# here keeps the position, so the span is summarized again next run.
APPEND_ERR=$(mv "$APPEND_TMP" "$MEMORY_FILE" 2>&1) \
    || append_failed "commit failed: ${APPEND_ERR:-unknown error}"
log "write" "appended (provider: ${PROVIDER:-claude}): $(head -1 "$HAIKU_TEXT_FILE" | cut -c1-80)"
# Set the INSTANT the rename above succeeds, before save_position_span runs
# (#1056 gap 1): if save_position_span itself is what hits an unexpected
# failure -- the ERR trap's own exact scenario, fork/resource exhaustion
# during the app-restart pile-up #1056 exists to rescue -- this flag is
# already 1, so the trap at the top of this file exits with the ORDINARY
# code rather than EXIT_RETRYABLE_BEFORE_WRITE. A caller retrying blindly on
# that code would re-extract and re-summarize this SAME span, now already
# sitting in now.md, into a second entry.
_WROTE_ENTRY=1
# Second, independent defence for a retry this process's own exit code
# cannot gate (a human re-running --force by hand, a later cooldown tick):
# record what is about to be committed BEFORE attempting it, so a crash
# between here and the rm below leaves a trail the NEXT invocation's own
# resolve-pending-marker block (see PENDING_POSITION_MARKER above) can
# finish without touching now.md again.
printf '%s\t%s\t%s\n' "$SESSION_ID" "$POSITION" "$ENVELOPE" > "$PENDING_POSITION_MARKER" 2>/dev/null || true
save_position_span
rm -f "$PENDING_POSITION_MARKER" 2>/dev/null
log "write" "position -> $POSITION"
# #1052: same hygiene as FAILURE_MARKER just above -- an accepted summary
# must not leave a primed rejection counter behind for whatever span comes
# next.
rm -f "$FAILURE_MARKER" "$REJECTED_MARKER"

# --- Dispatch: after_save ---
dispatch "after_save"

# --- Step 8: NDC compression (1h cooldown, background) ---
NDC_MARKER="${REMEMBER_DIR}/tmp/last-ndc.ts"
RUN_NDC=true
# features.ndc_compression has been documented in the README since the option
# existed, and was read nowhere: setting it false did nothing and compression
# ran anyway (#159). The only working brake was an unreachable combination of
# cooldowns.ndc_seconds and a hand-written marker file.
if [ "$(config '.features.ndc_compression' true)" != "true" ]; then
    RUN_NDC=false
    log "ndc" "disabled by features.ndc_compression"
fi
if [[ "$RUN_NDC" = true && ( -e "$NDC_MARKER" || -L "$NDC_MARKER" ) ]]; then
    # Same read and same guard as the save cooldown above. For an UNPARSEABLE
    # marker the abandoned body is the whole `if`, so `RUN_NDC=false` never runs
    # and this save compresses despite the cooldown -- and `date +%s >
    # "$NDC_MARKER"` below then rewrites the marker on exactly that path, so
    # that case self-heals. One skipped compression cooldown per event.
    #
    # An OUT-OF-RANGE marker is the opposite and does not self-heal (#326): it
    # parses, so `RUN_NDC=false` DOES run, and the rewrite below is inside the
    # branch that decision skips. Handled in the range arm.
    NDC_MOD=$(ts_marker_read "$NDC_MARKER")
    if [ "$NDC_MOD" = "unreadable" ]; then
        # #625: same collapse #619 fixed for NDC_GEN_FILE, at this marker
        # instead -- see ts_marker_read's own comment above. Fail OPEN
        # (compress now) but SAY SO, rather than silently defeating this
        # cooldown on every invocation for as long as the marker cannot be
        # trusted -- whether that is a failed read or content that is not a
        # plain timestamp.
        report_error "ndc" "WARNING: $NDC_MARKER exists but its value could not be used (a read failure, or content that is not a plain timestamp) -- treating the cooldown as expired and compressing now. This will recur on every save until the marker holds a valid timestamp again, or is removed."
        NDC_MOD=0
    fi
    # As at the cooldown site above: NDC_MOD is always "0" or all-digits by
    # this point, so the digits test below and the UNPARSEABLE-vs-OUT-OF-RANGE
    # comments that follow describe a route ts_marker_read already
    # intercepts -- kept as a defensive backstop, not this path's normal
    # behaviour (#625).
    if [ -z "$NDC_MOD" ] || [ "${NDC_MOD#*[!0-9]}" != "$NDC_MOD" ]; then
        NDC_MOD=0
    fi
    NDC_COOLDOWN=$(config ".cooldowns.ndc_seconds" 3600)
    NDC_ELAPSED=$(( $(date +%s) - 10#$NDC_MOD ))
    if [ "$NDC_ELAPSED" -lt 0 ]; then
        # Range, not syntax (#326) — see the save gate above. Here the marker is
        # rewritten only inside `if [ "$RUN_NDC" = true ]`, so a marker
        # ahead of now sets RUN_NDC=false and thereby skips the only line that
        # would have healed it: now.md is never compressed again and grows
        # without bound, which is the one file every later read walks.
        report_error "ndc" "WARNING: $NDC_MARKER is $(( 0 - NDC_ELAPSED ))s ahead of now -- the clock moved back, or the marker is corrupt in a way a digits-only check cannot see. Resetting it and compressing; the cooldown resumes from now."
        # #643: same `{ ...; }` grouping as the guarded write below -- see
        # the COOLDOWN_MARKER self-heal write above for why a bare
        # `2>/dev/null` after a `>` does not suppress the redirection's OWN
        # failure.
        if marker_write_ok "$NDC_MARKER" ndc; then
            { date +%s > "$NDC_MARKER"; } 2>/dev/null || true
        fi
    elif [ "$NDC_ELAPSED" -lt "$NDC_COOLDOWN" ]; then
        RUN_NDC=false
    fi
fi

# The day the content belongs to, not the day this run happens to fall on.
# NDC only fires on a save and carries a cooldown, so now.md routinely holds
# evening entries when the first save after midnight arrives; filing by run
# date put them in the new day's file and downstream consolidation then
# attributed them to the wrong day (#141). Falls back to today for a now.md
# written before this marker existed, or left behind by an interrupted run.
# #642: same regular-file type check as ndc_read_gen() (#634) and
# ts_marker_read() (#625) -- a FIFO or character device at $NOW_DAY_FILE
# would otherwise hang `cat` forever (FIFO, no writer) or stream unboundedly
# (character device); a non-regular NOW_DAY_FILE falls through to the same
# "*" branch below that an absent or garbage-content one already takes --
# but not silently (#654, release gate 3 on v0.31.0): the siblings fixed
# for this class report `unreadable`, and an unreported fallback here is a
# previous day's entries attributed to today with nothing in the log, the
# misattribution this marker exists to prevent (#141). Absence stays quiet;
# it is the ordinary first-run state.
if [ -f "$NOW_DAY_FILE" ]; then
    NDC_DAY=$(cat "$NOW_DAY_FILE" 2>/dev/null | tr -d '[:space:]')
elif [ -e "$NOW_DAY_FILE" ]; then
    report_error "now-day" "WARNING: $NOW_DAY_FILE exists but is not a regular file -- treating it as absent, so this round's entries are attributed to today ($TODAY_DATE). Remove or replace it."
    NDC_DAY=""
else
    NDC_DAY=""
fi
if [ -z "$NDC_DAY" ] || [ -n "${NDC_DAY#[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]}" ]; then
    NDC_DAY="$TODAY_DATE"
fi
TODAY_FILE="${REMEMBER_DIR}/today-${NDC_DAY}.md"

if [ "$RUN_NDC" = true ]; then
    log "ndc" "now.md -> today-${NDC_DAY}.md"
    # #625: same reasoning as the COOLDOWN_MARKER write above -- unguarded,
    # this crashes the whole script under `set -e` for a durably broken
    # marker instead of merely leaving the compression cooldown to
    # re-trigger next time.
    # #635: same `{ ...; }` grouping as the COOLDOWN_MARKER write above --
    # see that comment for why a bare `2>/dev/null` after the `>` does not
    # suppress the redirection's OWN failure.
    if marker_write_ok "$NDC_MARKER" ndc; then
        { date +%s > "$NDC_MARKER"; } 2>/dev/null \
            || report_error "ndc" "WARNING: could not write $NDC_MARKER after this compression -- the cooldown will not reflect it, and every future save will hit the same unreadable/unwritable marker until it is fixed or removed."
    fi
    NDC_SRC_BYTES=$(wc -c < "$MEMORY_FILE" | tr -d ' ')
    # Read under LOCK_DIR, which this (parent) process still holds at this
    # point in the script — see #614's NDC_GEN_FILE comment above. A prior
    # round's committed generation is the value this round's own offset is
    # only valid against; anything else means a commit has landed since and
    # the offset no longer describes a real boundary in the live file.
    NDC_SRC_GEN=$(ndc_read_gen)
    NDC_PROMPT=$(mktemp "${TMPDIR:-/tmp}"/remember-ndc-XXXXXX)

    cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell build-ndc-prompt "$MEMORY_FILE" "$NDC_PROMPT"

    if [ -s "$NDC_PROMPT" ]; then
        (set +e  # don't inherit set -e -- a haiku non-zero exit must not kill the subshell
            NDC_ERR=$(mktemp "${TMPDIR:-/tmp}"/remember-ndc-err-XXXXXX)
            # 180s default (not the 120s default): NDC compresses a whole
            # now.md, and output length scales with input length. #788:
            # this was fixed with no config key, so a now.md large enough to
            # need more than 180s timed out on every run, left untouched
            # (see the ERROR branch below), and kept growing -- a one-way
            # ratchet. Configurable so an install with a larger buffer can
            # raise it instead of being stuck.
            NDC_TIMEOUT_SECONDS=$(config ".thresholds.ndc_timeout_seconds" 180)
            # #816: same fix shape as run-consolidation.sh's sibling guard --
            # a typo'd config value used to be swapped for the default with
            # no trace of what was discarded.
            if [ -z "$NDC_TIMEOUT_SECONDS" ] || [[ "$NDC_TIMEOUT_SECONDS" == *[!0-9]* ]]; then
                log "ndc" "WARNING: thresholds.ndc_timeout_seconds is not a valid non-negative integer (got '$NDC_TIMEOUT_SECONDS') -- using default 180"
                NDC_TIMEOUT_SECONDS=180
            else
                # #823: same fix shape as run-consolidation.sh's sibling
                # guard -- 0 times out this call immediately every run,
                # and 10+ digits (>= 1e9s) reaches the same OverflowError
                # this repo reproduced inside PyTime_t at 9e9/1e10.
                # Length-gated so the check itself never does arithmetic
                # on an arbitrarily long digit string.
                if [ "${#NDC_TIMEOUT_SECONDS}" -gt 9 ]; then
                    log "ndc" "WARNING: thresholds.ndc_timeout_seconds ($NDC_TIMEOUT_SECONDS) is too large and would crash the NDC call with an OverflowError -- using default 180"
                    NDC_TIMEOUT_SECONDS=180
                elif [ "$NDC_TIMEOUT_SECONDS" -eq 0 ]; then
                    log "ndc" "WARNING: thresholds.ndc_timeout_seconds is 0, which times out the NDC call immediately on every run -- using default 180"
                    NDC_TIMEOUT_SECONDS=180
                fi
            fi
            NDC_VARS=$(cd "$PIPELINE_DIR" && _remember_run_python -m pipeline.shell call-haiku "$NDC_PROMPT" "" "$NDC_TIMEOUT_SECONDS" 2>"$NDC_ERR")
            NDC_EXIT=$?

            if [ "$NDC_EXIT" -eq "$SPAWN_DECLINED_EXIT" ]; then
                # Same distinction as the save call above (#204). now.md is left
                # untouched either way; only the word in the log differs, and it
                # is the word that tells an operator whether to look for a
                # broken summarizer or a busy machine.
                log "ndc" "DECLINED: $(head -1 "$NDC_ERR" 2>/dev/null)"
            elif [ "$NDC_EXIT" -ne 0 ]; then
                log "ndc" "ERROR: $(head -1 "$NDC_ERR" 2>/dev/null)"
            else
                # Defensive, and not load-bearing today: Step 6 exits before
                # this block whenever either flag is true, and assign_kv
                # rewrites both from NDC_VARS on every successful call, so no
                # reachable path currently carries a stale value in here. Kept
                # so the gate below cannot quietly start reading an inherited
                # value if either invariant changes — a reset that costs
                # nothing, guarding a failure mode that writes into permanent
                # memory.
                IS_SKIP=false
                IS_REJECTED=false
                PROVIDER=claude
                assign_kv <<< "$NDC_VARS"
                NDC_TEXT=$(cat "$HAIKU_TEXT_FILE")
                # Before the branch, not inside the success arm: the call has
                # already gone out and already cost money by this point, and
                # what it returned does not change that. Logged only on success,
                # a model that starts refusing compression produced a run where
                # memory stopped growing AND reported cost fell to zero — which
                # reads as "nothing happened" rather than "this failed
                # repeatedly and was paid for" (#180).
                log_usage "ndc" "$TK_IN" "$TK_OUT" "$TK_CACHE" "$TK_COST"
                # Compression runs through the same reject gate as the summarize
                # call, but nothing here consumed the verdict: a refusal came
                # back non-empty, passed `[ -n ... ]`, and was appended to
                # today-*.md as if it were a day summary. Not lost memory —
                # corrupted memory, written into the permanent record with no
                # log line. now.md is left intact so the next round retries.
                #
                # #597: IS_REJECTED alone is not enough. DEFAULT_REJECT_PATTERN
                # (pipeline/summarizer.py) is anchored to English refusal stems, and
                # #593 put the reply in the conversation's OWN language into
                # now.md in ordinary use for the first time -- a Chinese,
                # French, Spanish, German or Japanese refusal comes back with
                # IS_REJECTED=false and would otherwise pass straight through
                # here. Widening the pattern to more languages reproduces the
                # same bug with a longer list, so the second gate checks SHAPE
                # instead of content: compress-ndc.prompt.txt requires every
                # genuine reply to open with a "## " header -- a single entry,
                # a merged time-blocked range ("## 08:48-09:22 | branch", which
                # the prompt explicitly asks the model to produce when several
                # entries share a subject), or a whole-day header -- and no
                # refusal opens that way in any language.
                #
                # Deliberately NOT ENTRY_HEADER_ERE (the summarize path's check
                # a few hundred lines up, `^## HH:MM \|`): that shape demands
                # exactly one HH:MM time, and the merged-range header the
                # prompt asks for fails it on sight -- rejecting a CORRECT
                # compression instead of a refusal, which is this same failure
                # mode with the trigger swapped. The plain "## " check is the
                # one thing every legitimate shape shares that no refusal does.
                # #788 (minor, fix 4): a genuine compression can arrive with a
                # short preamble before the first real "## " header ("I'll
                # compress the log directly...Here's the maximally compressed
                # version:"). Checking only line 1 rejected that whole reply
                # and let now.md keep growing for no reason. Find the first
                # header line instead, but only within a short window (lines
                # 2-4): a "## " that only shows up much later is far more
                # likely a refusal that happens to mention it in passing than
                # a short preamble, and is left to the reject branch below.
                #
                # Only attempted when this is not already a known SKIP/REJECT:
                # a refusal can itself contain a line matching "## " (a model
                # describing the expected format while declining to produce
                # it), and this search-and-strip used to run unconditionally
                # ahead of the branch below. When that happened, the rewrite
                # destroyed the refusal text before the REJECTED log line and
                # keep_rejected_text -- the exact diagnostic trail this whole
                # mechanism exists to preserve -- ever saw it (review of
                # 53ff4f7). Left alone entirely for an already-rejected reply.
                if [ "$IS_SKIP" != "true" ] && [ "${IS_REJECTED:-false}" != "true" ]; then
                    NDC_HEADER_LINE=$(grep -n -m1 '^## ' "$HAIKU_TEXT_FILE" 2>/dev/null | cut -d: -f1)
                    if [ "$NDC_HEADER_LINE" = 1 ]; then
                        NDC_LOOKS_LIKE_HEADER=true
                    elif [ "$NDC_HEADER_LINE" = 2 ] || [ "$NDC_HEADER_LINE" = 3 ] || [ "$NDC_HEADER_LINE" = 4 ]; then
                        # The strip is destructive (it overwrites
                        # HAIKU_TEXT_FILE in place), so a failed mktemp/
                        # tail/mv must not be reported as a successful
                        # strip (review of 53ff4f7): that would leave the
                        # ORIGINAL, unstripped preamble in the file while
                        # logging "stripped" and still writing it to
                        # today-*.md as though it had been cleaned. On
                        # failure this falls through to the reject branch
                        # below instead, with an explicit WARNING.
                        NDC_STRIPPED_FILE=$(mktemp "${TMPDIR:-/tmp}"/remember-ndc-stripped-XXXXXX)
                        if [ -n "$NDC_STRIPPED_FILE" ] \
                            && tail -n "+$NDC_HEADER_LINE" "$HAIKU_TEXT_FILE" > "$NDC_STRIPPED_FILE" \
                            && mv "$NDC_STRIPPED_FILE" "$HAIKU_TEXT_FILE"; then
                            NDC_LOOKS_LIKE_HEADER=true
                            NDC_TEXT=$(cat "$HAIKU_TEXT_FILE")
                            log "ndc" "preamble stripped ($((NDC_HEADER_LINE - 1)) line(s) before the first '## ')"
                        else
                            rm -f "$NDC_STRIPPED_FILE" 2>/dev/null
                            NDC_LOOKS_LIKE_HEADER=false
                            report_error "ndc" "WARNING: could not strip a short preamble from the NDC reply -- treating it as rejected instead of risking a partially-written file"
                        fi
                    else
                        NDC_LOOKS_LIKE_HEADER=false
                    fi
                fi
                if [ "$IS_SKIP" = "true" ] || [ "${IS_REJECTED:-false}" = "true" ] || [ "$NDC_LOOKS_LIKE_HEADER" = "false" ]; then
                    if [ "$IS_SKIP" = "true" ] || [ "${IS_REJECTED:-false}" = "true" ]; then
                        log "ndc" "REJECTED (provider: ${PROVIDER:-claude}; not a summary -- refusal or clarification): $(head -c 80 "$HAIKU_TEXT_FILE" 2>/dev/null)"
                    else
                        log "ndc" "REJECTED (not a header -- reply does not open with '## '): $(head -c 80 "$HAIKU_TEXT_FILE" 2>/dev/null)"
                    fi
                    keep_rejected_text "$HAIKU_TEXT_FILE" "ndc"
                elif [ -n "$NDC_TEXT" ]; then
                    # Under staging.lock, not save.lock and not nothing (#225).
                    # today-*.md is the file run-consolidation.sh reads and then
                    # retires to .done.md, and it holds a DIFFERENT lock while
                    # doing it. Unlocked, this append could land between that
                    # script's byte count of the file and its `mv`, and be
                    # sealed inside the .done.md — which nothing globs again
                    # and session start never injects. Written to disk, then
                    # unreachable, with nothing logged: #142's signature one
                    # file over. The append is also two operations, so a reader
                    # landing between them sees a trailing blank line and no
                    # summary. lib-staging-lock.sh explains why this is a third
                    # lock rather than save.lock.
                    #
                    # Losing the wait skips the WHOLE round — no append, and
                    # therefore no truncate below either. That is strictly
                    # better than the commit-skip further down: now.md keeps
                    # every byte, the next round re-summarizes the same span,
                    # and today-*.md never sees the duplicate at all.
                    if ! staging_lock_acquire "$STAGING_LOCK_TIMEOUT"; then
                        NDC_STAGED=false
                        log "ndc" "SKIPPED: staging.lock held for the whole ${STAGING_LOCK_TIMEOUT}s wait (a consolidation is retiring staging files) -- today-${NDC_DAY}.md not appended and now.md left untouched, so the next round re-summarizes this span with no duplicate"
                    else
                        NDC_STAGED=true
                        staging_append "$TODAY_FILE" "$HAIKU_TEXT_FILE"
                        staging_lock_release
                    fi
                    # Drop exactly the bytes that were compressed, not the whole
                    # file (#142). now.md was snapshotted before the Haiku call
                    # above, which can take up to NDC_TIMEOUT_SECONDS (180s by
                    # default, #788) — and by then the parent has released the
                    # save lock and exited, so a *newer* save may well have
                    # appended an entry. `: >` erased those entries, and their
                    # position had already been advanced, so they were
                    # unrecoverable and nothing was logged. Keep everything
                    # past the snapshot offset instead.
                    #
                    # The offset arithmetic closes that window. It does NOT
                    # close the commit itself (#223, @Jutiphan's defect (b) in
                    # #173): `tail` reads to EOF, a concurrent save appends —
                    # entitled to, since nothing was held here — and `mv` puts
                    # back a copy predating that append. Same erasure as #142,
                    # in milliseconds instead of minutes. So take the lock back
                    # for the read-and-replace. The parent released it, and this
                    # subshell is a different process: `lock_release`'s ownership
                    # check compares pids, and the EXIT trap that would have
                    # released it early is not inherited by a backgrounded
                    # subshell, so there is nothing to unwind here.
                    #
                    # Not the parent's timeout 0. The parent releases this very
                    # lock a handful of instructions after backgrounding us, so
                    # with 0 the first contender we lose to is our own parent
                    # whenever the Haiku call returns quickly — every such round
                    # would skip and duplicate its span. A bounded wait cannot
                    # deadlock (lock_acquire spins to a deadline and returns 1)
                    # and costs nothing: nothing waits on this subshell.
                    #
                    # It cannot steal the lock from a live save either — steal
                    # needs a dead pid, adoption needs no pid at all — so losing
                    # the wait means someone is genuinely holding it.
                    if [ "$NDC_STAGED" = true ] && lock_acquire "$LOCK_DIR" "$NDC_COMMIT_LOCK_TIMEOUT"; then
                        # Re-read the size under the lock. The offset stays valid as
                        # the START of the kept range no matter what happened during
                        # the Haiku call, but only while now.md still HAS that many
                        # bytes: a file that shrank underneath us (a rotation, or an
                        # earlier NDC round that committed its own tail first) is not
                        # the file the offset describes, and tailing past its end
                        # yields either nothing or a fragment cut mid-line, which the
                        # `mv` would then install over live content.
                        NDC_LIVE_BYTES=$(wc -c < "$MEMORY_FILE" 2>/dev/null | tr -d ' ')
                        if [ -z "$NDC_LIVE_BYTES" ] || [ "${NDC_LIVE_BYTES#*[!0-9]}" != "$NDC_LIVE_BYTES" ]; then
                            NDC_LIVE_BYTES=0
                        fi
                        # #614: size alone cannot tell a legitimate append from
                        # a REPLACEMENT that happens to still be >= this
                        # round's snapshot -- and a replacement is exactly what
                        # another NDC round's own commit produces (its own
                        # tail, written over now.md by its own `mv`). Read
                        # under the same LOCK_DIR this block already holds:
                        # any generation other than the one this round started
                        # against means such a commit has landed since, and
                        # this round's offset no longer describes a real
                        # boundary in the live file, regardless of size.
                        NDC_LIVE_GEN=$(ndc_read_gen)
                        if [ "$NDC_LIVE_BYTES" -lt "$NDC_SRC_BYTES" ]; then
                            log "ndc" "SKIPPED commit: now.md is ${NDC_LIVE_BYTES}b, below the ${NDC_SRC_BYTES}b snapshot this offset was taken from -- left untouched (today-${NDC_DAY}.md may now hold a duplicate of this span)"
                        elif [ "$NDC_SRC_GEN" = "unreadable" ] || [ "$NDC_LIVE_GEN" = "unreadable" ]; then
                            # #619: a marker that EXISTS but could not be read is
                            # not the same fact as one that was never created --
                            # ndc_read_gen only ever returns 0 for the latter. A
                            # failed read tells this round nothing about whether
                            # another round committed since its snapshot, so it
                            # must not be treated as "no commit landed" just
                            # because a bare `cat ... || echo 0` used to produce
                            # that same 0 for both cases.
                            # #626: a durably unreadable marker (crashed
                            # mid-write, replaced by a directory, permissions
                            # never fixed) makes every future round land here
                            # forever, with no hint of the way out -- deleting
                            # it is safe (it only ever resets generation
                            # tracking to 0) and is the one thing an operator
                            # reading this line cannot otherwise know.
                            log "ndc" "SKIPPED commit: could not read ${NDC_GEN_FILE} (src=${NDC_SRC_GEN}, live=${NDC_LIVE_GEN}) -- now.md left untouched, this round cannot tell whether another round committed since its snapshot (today-${NDC_DAY}.md may now hold a duplicate of this span). If this recurs, ${NDC_GEN_FILE} is likely durably unreadable rather than merely racing a writer -- delete it to reset generation tracking to 0 and unblock future commits."
                        elif [ "$NDC_LIVE_GEN" != "$NDC_SRC_GEN" ]; then
                            log "ndc" "SKIPPED commit: another NDC round already committed since this round's snapshot (generation ${NDC_SRC_GEN} -> ${NDC_LIVE_GEN}) -- now.md left untouched, this round's offset no longer describes a real boundary (today-${NDC_DAY}.md may now hold a duplicate of this span)"
                        else
                            # Beside now.md, not in $TMPDIR (#242). #142's whole
                            # argument for why this commit is safe is "mv-over is
                            # atomic on the same filesystem", and its own suggested
                            # fix wrote "$MEMORY_FILE.tmp" — where that is true.
                            # Shipping it under $TMPDIR kept the argument and lost
                            # the property: across filesystems `mv` is not
                            # rename(2), it is copy-then-unlink, so now.md is
                            # destroyed and rewritten in place. $TMPDIR is a
                            # different filesystem in ordinary configurations —
                            # tmpfs /tmp on Fedora/Arch/RHEL, any devcontainer, WSL
                            # with the project under /mnt/c, external data_dir mode
                            # on any platform. Verified against a real second
                            # filesystem with a genuine ENOSPC partway through: BSD
                            # mv unlinks the partial destination, so a 1MB now.md
                            # was gone entirely; GNU mv leaves the prefix instead.
                            #
                            # Same-directory also moves ENOSPC one step earlier,
                            # into the `tail` step below, whose failure arm already
                            # does the right thing (#173). The rename cannot fail
                            # for want of space.
                            #
                            # A crash between mktemp and mv leaves a stray sibling.
                            # It is inert — .remember/.gitignore is '*' and nothing
                            # globs now.md.* (the name deliberately does not end in
                            # .md, so today-*.md and session-start injection cannot
                            # see it) — but it would accumulate forever, so sweep
                            # first. Safe under the lock we already hold: this block
                            # is the only thing that creates these, and it cannot
                            # run without LOCK_DIR.
                            rm -f "${MEMORY_FILE}".ndc-* 2>/dev/null
                            NDC_TAIL=$(mktemp "${MEMORY_FILE}.ndc-XXXXXX")
                            # #643: `{ ...; }` grouping around the `>` -- same class as
                            # #635/above: a failing `>` here (disk full, $NDC_TAIL
                            # removed from under this, etc.) would otherwise leak
                            # bash's own raw diagnostic before `2>/dev/null` takes
                            # effect.
                            if { tail -c +$(( NDC_SRC_BYTES + 1 )) "$MEMORY_FILE" > "$NDC_TAIL"; } 2>/dev/null; then
                                NDC_KEPT=$(wc -c < "$NDC_TAIL" | tr -d ' ')
                                # Same guard as NDC_LIVE_BYTES above. Unsanitized,
                                # a non-numeric NDC_KEPT makes `[ -gt 0 ]` fail the
                                # test rather than error out, which takes the else
                                # arm and deletes the day marker — the exact damage
                                # this whole block is being fixed for, arriving by
                                # a different route.
                                if [ -z "$NDC_KEPT" ] || [ "${NDC_KEPT#*[!0-9]}" != "$NDC_KEPT" ]; then
                                    NDC_KEPT=0
                                fi
                                # The commit's result gates everything below it
                                # (#243). It used to be unread, and under `set +e`
                                # that meant a failed truncate still rewrote the day
                                # stamp and still logged the success line: now.md
                                # kept every byte it had, the #141 marker was moved
                                # or deleted anyway, and the log said "kept Nb
                                # appended during compression" — a byte count taken
                                # off the temp file before the mv, so it prints
                                # whether or not the commit landed. Memory misfiled,
                                # log reads clean: the one class this file has been
                                # hardened against three times (#142, #225, #235).
                                #
                                # Checked locally rather than by narrowing `set +e`.
                                # The subshell is backgrounded, disowned and holding
                                # LOCK_DIR; letting a non-zero kill it would skip
                                # lock_release below and leak the lock until the
                                # adoption timeout, which is strictly worse than the
                                # failure it would be reacting to.
                                if NDC_MV_ERR=$(mv "$NDC_TAIL" "$MEMORY_FILE" 2>&1); then
                                # The stamped day is spent with the bytes it covered.
                                # Anything kept was appended during this compression,
                                # so stamp it with the day it is NOW — not $TODAY_DATE,
                                # which was computed once in the parent before a Haiku
                                # call that can run NDC_TIMEOUT_SECONDS (180s by
                                # default, #788). A compression that started
                                # before midnight would otherwise stamp those newer
                                # bytes with the previous day: not the day they were
                                # appended, not their own day, but a third stale one
                                # belonging to an earlier run. That is the #142-shaped
                                # window, and misfiling is exactly what it costs here.
                                #
                                # Still one stamp for the whole kept range. If two saves
                                # land inside this window on opposite sides of midnight,
                                # the earlier one is filed with the later one's day.
                                # Splitting the range would need each entry to carry its
                                # own day, which is the thing now.md does not have and
                                # the reason this stamp exists — see #141 for the flush
                                # design that would close it.
                                    if [ "$NDC_KEPT" -gt 0 ]; then
                                        # #643: `{ ...; }` grouping -- same class as
                                        # the fresh-stamp write above.
                                        if marker_write_ok "$NOW_DAY_FILE" now-day; then
                                            { printf '%s\n' "$(_remember_date +%Y-%m-%d)" > "$NOW_DAY_FILE"; } 2>/dev/null || true
                                        fi
                                    else
                                        rm -f "$NOW_DAY_FILE"
                                    fi
                                    [ "$NDC_KEPT" -gt 0 ] && log "ndc" "kept ${NDC_KEPT}b appended during compression"
                                    # #614: retire this round's own offset for
                                    # every OTHER live round (there can be at
                                    # most one concurrently reachable given
                                    # the hour-long cooldown, but nothing here
                                    # depends on that staying true). Written
                                    # under the same LOCK_DIR this commit just
                                    # used, right after the mv that makes it
                                    # true.
                                    #
                                    # `10#$NDC_SRC_GEN` (#332's own fix,
                                    # applied here too): the digit-only guard
                                    # above accepts a leading zero ("08"),
                                    # which bash arithmetic reads as octal and
                                    # "08"/"09" are not valid octal digits --
                                    # feeding a bare NDC_SRC_GEN into `$(( ))`
                                    # without that prefix would abort the
                                    # statement instead of bumping the
                                    # counter. record_summary_failure() hit
                                    # this exact shape and fixed it the same
                                    # way (see its own `10#$_prev_count`).
                                    #
                                    # Logged, not `|| true` alone: a failed
                                    # write here leaves the on-disk generation
                                    # at its PRE-commit value even though the
                                    # commit itself already landed (the mv
                                    # above already succeeded) -- silently
                                    # reopening the exact #614 window this
                                    # check exists to close, for any other
                                    # round that snapshotted the same
                                    # generation. Matches the sibling mv
                                    # failure's own logging a few lines above.
                                    if marker_write_ok "$NDC_GEN_FILE" ndc && ! NDC_GEN_ERR=$(echo $(( 10#$NDC_SRC_GEN + 1 )) > "$NDC_GEN_FILE" 2>&1); then
                                        log "ndc" "WARNING: could not bump ${NDC_GEN_FILE} past ${NDC_SRC_GEN} -- a later round that started from this same generation will not detect that this commit already landed: ${NDC_GEN_ERR:-unknown error}"
                                    fi
                                else
                                    # now.md still holds every byte it had, so the
                                    # marker describing that content is still
                                    # correct. Leaving it alone is the fix; moving
                                    # it is the damage. Same trade as the tail arm
                                    # below: the span already appended to
                                    # $TODAY_FILE stays there and may be summarized
                                    # again next round — a visible duplicate, which
                                    # beats silently misfiled memory.
                                    rm -f "$NDC_TAIL"
                                    log "ndc" "ERROR: commit failed, now.md left untouched and the day stamp not changed (today-${NDC_DAY}.md may now hold a duplicate of this span): ${NDC_MV_ERR}"
                                fi
                            else
                                # tail failed (disk, permissions, a full $TMPDIR — #173).
                                # This branch used to be `: > "$MEMORY_FILE"`, the exact
                                # blind truncate #142 removed from the success path above,
                                # reintroduced here as the failure path. now.md is left
                                # completely untouched instead: whatever tail could not
                                # read is safer sitting in now.md than erased.
                                #
                                # Cost: the span already appended to $TODAY_FILE above
                                # (line ~502) stays there, and since now.md keeps every
                                # byte, the next NDC round can summarize the same span
                                # again — a duplicated entry in today-*.md. That trade is
                                # deliberate: a duplicated summary is visible and
                                # recoverable; erased entries are neither. Rolling back
                                # the TODAY_FILE append instead was considered and
                                # rejected — TODAY_FILE can itself receive concurrent
                                # appends during this same NDC_TIMEOUT_SECONDS window
                                # (180s by default, #788; any other save's
                                # own NDC round, or a future flush), and truncating it
                                # back to a byte count captured earlier would risk
                                # erasing exactly that concurrent write: the same #142
                                # class of bug, moved one file over.
                                rm -f "$NDC_TAIL"
                                log "ndc" "ERROR: tail failed, now.md left untouched (today-${NDC_DAY}.md may now hold a duplicate of this span)"
                            fi
                        fi
                        # Released before the summary log line below —
                        # nothing past this point touches now.md.
                        lock_release "$LOCK_DIR" || true
                    elif [ "$NDC_STAGED" = true ]; then
                        log "ndc" "SKIPPED commit: another save held the lock for the whole ${NDC_COMMIT_LOCK_TIMEOUT}s wait, now.md left untouched (today-${NDC_DAY}.md now holds a duplicate of this span -- the routine outcome of losing this race, not an error)"
                    fi
                    NDC_OUT_BYTES=$(wc -c < "$HAIKU_TEXT_FILE" | tr -d ' ')
                    [ "$NDC_SRC_BYTES" -gt 0 ] && log "ndc" "${NDC_SRC_BYTES}->${NDC_OUT_BYTES}b (-$(( (NDC_SRC_BYTES - NDC_OUT_BYTES) * 100 / NDC_SRC_BYTES ))%)"
                else
                    log "ndc" "ERROR: produced empty result"
                fi
                rm -f "$HAIKU_TEXT_FILE"
            fi
            rm -f "$NDC_PROMPT" "$NDC_ERR"
        ) &
        log "ndc" "running (PID $!)"
    else
        log "ndc" "ERROR: prompt empty"
        rm -f "$NDC_PROMPT"
    fi
fi

# --- Release save.lock before housekeeping (#709) ---
# Nothing past this point touches now.md: the NDC subshell above is already
# backgrounded (or never started) and re-acquires the lock itself around its
# own commit (see the "Released before the summary log line" comment inside
# it). Everything below -- the autonomous-log retention sweep and the
# SessionStart cache pre-render -- used to run while the PARENT still held
# save.lock, because the only release was the EXIT trap at the bottom of this
# script. On a tree with hundreds of aged logs under $REMEMBER_DIR/logs/autonomous/, the
# stat-per-file sweep alone measured 231.9s (#709) -- far past both
# NDC_COMMIT_LOCK_TIMEOUT and FORCE_LOCK_TIMEOUT (30s each), so every other
# save and every --force session-end flush timed out behind housekeeping
# rather than behind any real writer.
#
# Guarded on HAVE_LOCK, and HAVE_LOCK is cleared right after, so the EXIT
# trap's own `[ "$HAVE_LOCK" = true ] && lock_release` does not try to
# release a lock this block already gave up -- lock_release's own ownership
# check would just no-op on that double call (it refuses to release a lock
# it does not hold), but clearing the flag keeps cleanup() from attempting a
# release on every ordinary exit for no reason.
if [ "$HAVE_LOCK" = true ]; then
    lock_release "$LOCK_DIR" || true
    HAVE_LOCK=false
fi

# --- Housekeeping: reclaim aged autonomous logs (#487, #488, #498, #502, #914) ---
#
# Runs unconditionally, independent of RUN_NDC/features.ndc_compression
# (#498): this directory's only retention used to live inside the
# `if [ "$RUN_NDC" = true ]` block above by accident of placement, so
# setting features.ndc_compression=false silently disabled ALL
# logs/autonomous/ housekeeping too, with autonomous_log_retention_days
# left configured and doing nothing -- and nothing told an operator the
# setting was inert. Moved out here so it always runs on an ordinary flush,
# regardless of whether NDC compression itself ran this round.
#
# An empty one is swept immediately -- an abandoned run's redirect target
# that never got a header written into it. That used to be this directory's
# ONLY retention (#483), and it stopped covering session-end-*.log the
# moment #483 seeded $_END_LOG with a header before its own subshell ever
# opens the file: every one of those is non-empty by construction now, so
# an empty-only sweep never reclaims that class again, and the
# accumulation is #487's own report of it.
#
# The age-keyed sweep below is the fix for that: over BOTH file classes
# (save-*.log and session-end-*.log share the "*.log" glob), rather than
# keyed to emptiness -- emptiness was always a proxy for staleness, and it
# is the proxy that produced #483 in the first place. A log this script
# itself just wrote (this run's own save-*.log, or the
# session-end-hook.sh-seeded header this same flush is appending into) has
# an mtime of now and is nowhere near the cutoff, so neither branch below
# can delete output a caller might still want to read.
#
# Not `find -mtime "+N" -delete` / `find -empty -delete` (#502): `find` is
# the one command on this path with a real PATH-shadowing risk on Windows
# Git Bash (System32's find.exe takes none of the flags either sweep needs
# and would fail silently into the swallowed stderr the old `2>/dev/null`
# carried, degrading "reclaim" into a silent always-keep with nothing
# surfaced) -- and, independent of shadowing, `find`'s own day-rounding
# `-mtime` arithmetic is one more place for a platform-specific off-by-one
# to hide where nothing would report it.
#
# #914: on the common path below, each surviving file is now compared
# against one shared reference file with the bash builtin `-ot` -- no
# `stat`/`date` process per file. `stat`'s own GNU-first-then-BSD-fallback
# order (the same order session-start-hook.sh's `-mmin` sweep uses,
# doctor.sh:257, lib-lock.sh:183) now lives only in the per-file fallback
# loop below, used when the clock read or the reference file cannot be
# built.
_AUTONOMOUS_LOG_RETENTION_DAYS=$(config ".thresholds.autonomous_log_retention_days" 7)
if [ -z "$_AUTONOMOUS_LOG_RETENTION_DAYS" ] || [ "${_AUTONOMOUS_LOG_RETENTION_DAYS#*[!0-9]}" != "$_AUTONOMOUS_LOG_RETENTION_DAYS" ]; then _AUTONOMOUS_LOG_RETENTION_DAYS=7; fi
# CI (job 100831279309 and its 3.10/3.11/3.12 siblings on PR #499): every
# windows-latest leg left both the backdated file AND this run's own fresh
# log in place -- no deletion at any age, default retention or configured,
# NDC on or off. resolve-paths.sh's own `_remember_normalize_win_path`
# rewrites CLAUDE_PROJECT_DIR to a fully backslash-separated Windows-native
# form on msys/cygwin (Claude Code hands it over as `/c/Users/...`, and
# #263/#448 convert that to `C:\Users\...` so the three shell slug sites
# and Python's `_session_dir` agree with Claude Code's own slugging) --
# and REMEMBER_DIR is lib-memory-dir.sh's legacy `"${proj}/${data_dir}"`,
# so on Windows it is backslash-separated end to end, same as PROJECT_DIR.
#
# Every ordinary file op downstream of that (mkdir -p, >>, stat, rm -f)
# still works with a backslash-laden path, because the MSYS runtime that
# implements those syscalls translates it -- which is exactly why the
# earlier mkdir, the header write and the mtime read in this same flush
# all succeed on that leg. bash's own glob does not get that translation:
# it recognises only '/' as a path-component boundary, on every platform
# including Windows Git Bash, because that is POSIX glob(3)'s own
# definition of a pathname, not a filesystem property -- so
# "${REMEMBER_DIR}/logs/autonomous"/*.log, with REMEMBER_DIR entirely
# backslashes, has no '/' anywhere before "logs", and bash looks for a
# single literal directory ENTRY named the whole backslash string, finds
# none, and the glob expands to nothing: the loop body never runs, for
# any file, at any age, which is exactly the "nothing was ever removed"
# shape both failing assertions and the NDC-disabled variant share.
#
# Forward-slashing only the directory argument fixes the glob without
# touching REMEMBER_DIR itself (every other consumer of that variable
# still gets the form the rest of the script -- and the Windows slug
# matching #263/#448 exist for -- expects). A no-op on POSIX, where this
# never contains a backslash to begin with; pinned portably in
# tests/test_autonomous_log_retention_487.py's own glob-mechanism test,
# since a real Windows-native REMEMBER_DIR cannot be constructed on a
# POSIX filesystem at all (POSIX mkdir/open treat backslash as an
# ordinary filename character rather than a separator, so the two
# platforms would stop disagreeing and the bug would not reproduce).
#
# Gated on $OSTYPE, not applied unconditionally (self-review finding):
# backslash is a perfectly ordinary, legal filename character on POSIX,
# and `_remember_normalize_win_path` above is ITSELF gated the same way,
# for the same reason -- it never rewrites CLAUDE_PROJECT_DIR outside
# msys/cygwin, so REMEMBER_DIR only ever carries a backslash-as-separator
# on those two. An unconditional `${REMEMBER_DIR//\\//}` would silently
# mangle a real POSIX project directory whose name happens to contain a
# literal `\` (e.g. copied from somewhere that allowed it) into a
# different, generally nonexistent path -- turning a working retention
# sweep into a silently broken one for that one directory, on the
# platform this fix has no business touching at all.
if [ "$OSTYPE" = msys ] || [ "$OSTYPE" = cygwin ]; then
    _remember_auto_dir="${REMEMBER_DIR//\\//}"
else
    _remember_auto_dir="$REMEMBER_DIR"
fi
# #914: this loop used to fork a `stat` subshell AND a `_remember_date`
# (date) subshell for EVERY surviving file, every time it ran -- on
# Windows Git Bash, where a fork costs 50-300ms+ (#511's own
# measurement), a directory of ~1,200 files turned one sweep into ~4,000
# process starts and ~140s of wall time, recurring on every flush that
# reached this point. Read the clock ONCE, before the loop (one fork
# total instead of one per file), and build a single reference file
# whose mtime is exactly the retention cutoff: `[ "$f" -ot "$ref" ]` is a
# bash builtin and forks nothing at all. If the clock read or the
# reference file cannot be built, fall back to the original per-file
# stat()+date() comparison below -- correctness over speed when the fast
# path cannot be trusted.
_remember_auto_now=$(_remember_date +%s)
_remember_auto_ref=""
if [ -n "$_remember_auto_now" ] && [[ "$_remember_auto_now" != *[!0-9]* ]]; then
    # 10# on BOTH operands (self-review finding): a config value like "08"
    # or "09" passes the digits-only sanitizer above unchanged, and bash
    # arithmetic treats an unprefixed leading-zero literal as octal, where
    # 8/9 are not valid octal digits -- "value too great for base" aborts
    # this whole conditional (and silently falls through to the per-file
    # fallback) for exactly that class of human-plausible config value.
    #
    # #933: cutoff is (N+1) days, not N -- the fallback loop below floors
    # (now - mtime) / 86400 before its `-gt N` check, so it only reclaims a
    # file once it is a FULL N+1 days old. A cutoff of exactly N days paired
    # with a strict "older than" test would instead reclaim anything over N
    # days by even a second, disagreeing with the fallback for any file
    # aged between N and N+1 days -- which path a given flush happens to
    # take (mktemp/touch -d succeeding or not) is platform-dependent, so
    # that disagreement meant retention silently varied by platform.
    _remember_auto_cutoff=$(( 10#$_remember_auto_now - ((10#$_AUTONOMOUS_LOG_RETENTION_DAYS) + 1) * 86400 ))
    _remember_auto_ref=$(mktemp "${TMPDIR:-/tmp}/remember-retention-ref.XXXXXX" 2>/dev/null) || _remember_auto_ref=""
    if [ -n "$_remember_auto_ref" ]; then
        # Registered with the script's own cleanup() (CLEANUP_FILES, trap
        # EXIT above) rather than relied on solely via the bare `rm -f`
        # after the loop (self-review finding): an abrupt exit between
        # here and that `rm -f` would otherwise leak this file into
        # $TMPDIR forever, since mktemp's name is unique per run and
        # nothing later would ever clean it up.
        CLEANUP_FILES+=("$_remember_auto_ref")
        if ! touch -d "@$_remember_auto_cutoff" "$_remember_auto_ref" 2>/dev/null; then
            # BSD touch has no -d; derive the same instant through BSD
            # date's own -r (GNU-first-then-BSD-fallback, same order used
            # for the stat call this replaces, doctor.sh:257 and
            # lib-lock.sh:183) and feed it to `touch -t`.
            _remember_auto_cutoff_stamp=$(date -r "$_remember_auto_cutoff" +%Y%m%d%H%M.%S 2>/dev/null) || _remember_auto_cutoff_stamp=""
            if [ -z "$_remember_auto_cutoff_stamp" ] || ! touch -t "$_remember_auto_cutoff_stamp" "$_remember_auto_ref" 2>/dev/null; then
                rm -f "$_remember_auto_ref" 2>/dev/null
                _remember_auto_ref=""
            fi
        fi
    fi
else
    log "housekeeping" "WARNING: could not read the clock -- falling back to the per-file retention check"
fi
for _remember_auto_log in "${_remember_auto_dir}/logs/autonomous"/*.log; do
    [ -f "$_remember_auto_log" ] || continue
    if [ ! -s "$_remember_auto_log" ]; then
        rm -f "$_remember_auto_log" 2>/dev/null \
            || log "housekeeping" "WARNING: could not remove empty $_remember_auto_log"
        continue
    fi
    if [ -n "$_remember_auto_ref" ]; then
        # #933: `! -nt` (not newer than == mtime <= ref mtime), not `-ot`
        # (strict mtime < ref mtime) -- the fallback below deletes once a
        # file's floored age in days is "> N", which is true at EXACTLY
        # N+1 days (floor(N+1) > N), not only strictly past it. `-ot`
        # against the (N+1)-day-old $_remember_auto_ref would keep a file
        # whose mtime lands exactly on that reference instant, disagreeing
        # with the fallback for that one case; `! -nt` includes the equal
        # instant and matches the fallback's `-gt` exactly.
        if [ ! "$_remember_auto_log" -nt "$_remember_auto_ref" ]; then
            rm -f "$_remember_auto_log" 2>/dev/null \
                || log "housekeeping" "WARNING: could not remove aged $_remember_auto_log"
        fi
        continue
    fi
    # Fallback path (fast path above unavailable): the original,
    # fork-per-file comparison -- still correct, just not fork-free.
    _remember_auto_mtime=$(stat -c %Y "$_remember_auto_log" 2>/dev/null) \
        || _remember_auto_mtime=$(stat -f %m "$_remember_auto_log" 2>/dev/null) \
        || _remember_auto_mtime=""
    # Could-not-tell (stat failed, or printed something non-numeric) is the
    # safe direction, same as session-start-hook.sh's identical guard: skip
    # this file rather than coerce garbage into a comparable age and risk
    # reclaiming something this read could not actually confirm is old.
    if [ -z "$_remember_auto_mtime" ] || [[ "$_remember_auto_mtime" == *[!0-9]* ]]; then
        log "housekeeping" "WARNING: could not read mtime of $_remember_auto_log -- leaving it in place"
        continue
    fi
    _remember_auto_file_now=$(_remember_date +%s)
    if [ -z "$_remember_auto_file_now" ] || [[ "$_remember_auto_file_now" == *[!0-9]* ]]; then
        log "housekeeping" "WARNING: could not read the clock -- skipping the retention sweep for $_remember_auto_log"
        continue
    fi
    _remember_auto_age_days=$(( (10#$_remember_auto_file_now - 10#$_remember_auto_mtime) / 86400 ))
    if [ "$_remember_auto_age_days" -gt "$_AUTONOMOUS_LOG_RETENTION_DAYS" ]; then
        rm -f "$_remember_auto_log" 2>/dev/null \
            || log "housekeeping" "WARNING: could not remove aged (${_remember_auto_age_days}d) $_remember_auto_log"
    fi
done
rm -f "$_remember_auto_ref" 2>/dev/null
unset _remember_auto_dir _remember_auto_log _remember_auto_mtime _remember_auto_now _remember_auto_age_days _remember_auto_ref _remember_auto_cutoff _remember_auto_cutoff_stamp _remember_auto_file_now

# --- Pre-render the SessionStart MEMORY context cache (#668) ---
# This script only ever runs via `nohup ... & disown` (session-end-hook.sh's
# stop path calls it detached), so everything from here on is already
# outside the interactive session -- the same reasoning session-start-hook.sh
# itself documents for its OWN consolidation trigger. Refreshing the cache
# here, right after the memory files this save may have just written/rotated
# have landed, is what lets the NEXT SessionStart skip re-reading them.
[ -n "${PLUGIN_ROOT:-}" ] || PLUGIN_ROOT="$PIPELINE_DIR"
if source "$(dirname "$0")/lib-memory-context.sh" 2>/dev/null; then
    _remember_memory_paths
    _remember_start_cache_context_publish
fi
