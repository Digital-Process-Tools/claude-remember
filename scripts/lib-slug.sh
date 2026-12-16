#!/usr/bin/env bash
#
# lib-slug.sh — session_dir_slug, in ONE place (#158).
#
# This used to live in detect-tools.sh, with a second, naive copy inlined in
# lib-memory-dir.sh for callers that had not sourced it. That copy was the
# pre-#144 implementation and kept every bug #156 fixed — and it was not dead:
# user-prompt-hook.sh reaches lib-memory-dir.sh without detect-tools.sh, so in
# external-storage mode ({slug} in data_dir) that one hook resolved a
# DIFFERENT REMEMBER_DIR than every other. Split-brain memory rather than a
# clean failure, which is harder to notice than a silent no-op.
#
# Sourcing detect-tools.sh from lib-memory-dir.sh is not the fix: detect-tools
# runs Python detection at source time and calls `exit 1` when it finds none,
# which would take down whatever sourced it. Hence a file of its own.
#
# The Python side of this algorithm lives in pipeline/slug.py, which is also
# what this calls for the over-long-path hash below.

[ -n "${_REMEMBER_LIB_SLUG_LOADED:-}" ] && return 0
_REMEMBER_LIB_SLUG_LOADED=1

# #898 round 5: "${PYTHON:-python3}" as a bare command word is a computed
# program name (UNPINNED_NPX). This file is sourceable WITHOUT
# detect-tools.sh (see the header above), so it has its own literal-dispatch
# runner; lib-memory-dir.sh and log.sh, which both source this file, share
# it (#898). Unset PYTHON means python3; an unrecognised one, a silent 127.
_remember_slug_run_python() {
    # This runner also works without detect-tools.sh; keep the plugin immutable.
    local PYTHONDONTWRITEBYTECODE=1
    export PYTHONDONTWRITEBYTECODE
    if [ "${PYTHON:-python3}" = python3 ]; then
        python3 "$@"
    elif [ "${PYTHON:-python3}" = python ]; then
        python "$@"
    elif [ "${PYTHON:-python3}" = "py -3" ]; then
        py -3 "$@"
    elif [ "${PYTHON:-python3}" = py ]; then
        py "$@"
    else
        return 127
    fi
}

# --- CRLF-safe session dir slug ---
# Replaces all non-alphanumeric chars with dashes. Must match Claude Code's
# own slug pattern for its ~/.claude/projects/<slug>/ session directories.
#
# Unix: Claude Code slugs the native path directly (e.g., /home/u/p → -home-u-p).
#
# Windows: Claude Code slugs the native Windows path with the drive letter
# lowercased (e.g., D:\Users\p → d--Users-p). Hook scripts on Git Bash / MSYS
# receive the path in Unix form (/d/Users/p), which would slug differently
# (-d-Users-p). Convert back to the Windows form via cygpath before slugging
# so we match the actual directory Claude Code created.
# The sed program for the slug, assembled ONCE at source time. It used to be
# built inside session_dir_slug, where every $(printf) forked a subshell — ~20
# of them on a function the post-tool hook used to call on every single tool
# call. Since #913, post-tool-hook.sh caches its own resolved SESSION_DIR and
# calls this only on a cache miss (once per project/config/HOME triple, not
# once per tool call) -- the per-call COST this comment describes is
# unchanged, only how OFTEN that cost is now paid.
# #665 (part of #660) removes those forks too: 22 x $(printf '\NNN') here
# each forked a subshell just to capture one byte bash's own ANSI-C quoting
# (dollar-single-quote octal escapes -- a lexer-level substitution, no
# process at all) already produces without one. Every span below is a
# straight transcription of the old $(printf '\NNN') / $(printf
# '\NNN')-$(printf '\MMM') calls it replaces -- proved byte-identical
# against the old builder, restored verbatim as a reference, by
# tests/test_session_start_fork_tax_665.py::test_slug_sed_program_is_byte_identical_to_the_old_printf_builder.
# A dollar-single-quote span cannot appear INSIDE a double-quoted "..." span
# and be expanded there -- it is a lexer-level word of its own, so each byte
# range below is its own bare dollar-single-quote token concatenated (no
# space) against the surrounding "..." pieces, the same way "a" followed
# immediately by a dollar-single-quote newline span followed immediately by
# "b" -- never one span embedding the other -- is the only shape that
# actually embeds a real newline.
_remember_build_slug_sed() {
    local cont=$'\200-\277'
    local r220_277=$'\220-\277'
    local r361_363=$'\361-\363'
    local r200_217=$'\200-\217'
    local r240_277=$'\240-\277'
    local r341_354=$'\341-\354'
    local r200_237=$'\200-\237'
    local r356_357=$'\356-\357'
    local r302_337=$'\302-\337'
    _REMEMBER_SLUG_SED=(
        -e "s/"$'\360'"[$r220_277][$cont][$cont]/--/g"
        -e "s/[$r361_363][$cont][$cont][$cont]/--/g"
        -e "s/"$'\364'"[$r200_217][$cont][$cont]/--/g"
        -e "s/"$'\340'"[$r240_277][$cont]/-/g"
        -e "s/[$r341_354][$cont][$cont]/-/g"
        -e "s/"$'\355'"[$r200_237][$cont]/-/g"
        -e "s/[$r356_357][$cont][$cont]/-/g"
        -e "s/[$r302_337][$cont]/-/g"
        -e 's/[^a-zA-Z0-9]/-/g'
    )
}
_remember_build_slug_sed

# Where Claude Code keeps its session transcripts. CLAUDE_CONFIG_DIR relocates
# that whole tree, projects/ included — people use it to run a separate account
# per project — and the plugin used to hardcode ~/.claude, so it listed a
# directory with no current transcripts and the save pipeline silently no-oped
# (issue #166: five days, ~2000 hook invocations, zero saves, nothing in the
# logs). Worse than nothing found: a stale transcript left in the default tree
# with enough lines would have been summarized into memory as if it were the
# live session.
claude_projects_dir() {
    local _root
    if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
        _root="$CLAUDE_CONFIG_DIR"
    else
        _root="$HOME/.claude"
    fi

    # CLAUDE_CONFIG_DIR is inherited from the environment, so on Windows it
    # arrives in whatever form the user typed — usually the native
    # `C:\Users\x\.claude-alt`. Concatenating "/projects" onto that produced a
    # mixed-separator path, while PROJECT_DIR gets converted deliberately
    # before it is slugged. MSYS translates both forms in syscalls, so this may
    # never have failed — but "probably fine" is what the last four
    # session-directory bugs were, and each one surfaced as memory that simply
    # stopped saving (#144, #166, #157, #169). One conversion costs nothing.
    if command -v cygpath >/dev/null 2>&1; then
        local _converted
        _converted=$(cygpath -u "$_root" 2>/dev/null) && [ -n "$_converted" ] \
            && _root="$_converted"
    fi

    # A trailing separator would give "…//projects", which is harmless on POSIX
    # and not always harmless elsewhere. Strip both kinds; the loop matters
    # because a path can end in more than one.
    #
    # With a floor: a value that is nothing BUT separators would otherwise strip
    # to the empty string and turn "/projects" into a path at the filesystem
    # root. `\` alone is a relative path, and silently promoting it to an
    # absolute one is the kind of quiet reinterpretation every bug in this file
    # has been. Nothing left to keep means keep what we were given.
    local _stripped="$_root"
    while [ "${_stripped%[/\\]}" != "$_stripped" ]; do
        _stripped="${_stripped%[/\\]}"
    done
    if [ -n "$_stripped" ]; then
        _root="$_stripped"
    else
        # "/" or "///" — the filesystem root, and "/projects" is what that
        # means. Empty is the right value to append to.
        # "\" alone is a RELATIVE path. Stripping it to nothing would turn
        # it into an absolute one, quietly pointing somewhere else entirely,
        # so it stays exactly as it arrived.
        if [ "${_root#/}" != "$_root" ]; then
            _root=""
        fi
    fi

    printf '%s/projects' "$_root"
}

# Non-ASCII: Claude Code slugs with `s.replace(/[^a-zA-Z0-9]/g, '-')` — checked
# in the installed CLI bundle, and note there is no /u flag. So it replaces one
# UTF-16 CODE UNIT per dash, not one character: BMP characters (é, 日, プ) give
# one dash, but anything astral (emoji, and the Extension-B kanji that turn up
# in Japanese name registries) is a surrogate PAIR and gives two.
# Getting sed to agree portably is the whole problem, because every locale
# answer is wrong somewhere:
#   * ambient — on Git Bash/MSYS sed matched byte-wise even under
#     LC_CTYPE=C.UTF-8, so a CJK path got three dashes per character, the slug
#     missed ~/.claude/projects/<slug>/ entirely and the pipeline silently
#     never ran (issue #144);
#   * LC_ALL=C.utf8 — absent on macOS, and a missing locale falls back to C,
#     which is byte-wise: the same bug, moved;
#   * LC_ALL=en_US.UTF-8 — present on macOS, but then [a-z] follows collation
#     and matches accented letters, so "café" keeps its é and never matches
#     the slug Claude Code wrote.
# So force byte semantics and collapse UTF-8 sequences by hand: a 4-byte
# sequence is one surrogate pair, hence two dashes; a 2- or 3-byte sequence is
# one BMP character, hence one. Deterministic under any locale, and verified
# byte-identical to the real regex run under node.
# Should this path be checked for ill-formed UTF-8 (#186)?
#
# Only where such a path can exist. macOS enforces well-formed UTF-8 in
# filenames and Windows paths come from UTF-16; Linux enforces nothing, so it is
# the only platform that can hand us one. $OSTYPE is a bash variable, not a
# fork, and that matters. Measured with scripts/bench-slug.sh (macOS, bash 3.2,
# 200 calls each) — absolute numbers are machine-specific and subprocess-spawn
# dominated; the ratios are the point:
#
#   platform      ASCII    valid non-ASCII    ill-formed
#   non-Linux     2.1ms    2.1ms              2.2ms        (never checked)
#   Linux         2.0ms    8.7ms              71ms         (iconv, then python)
#
# So an ASCII path pays nothing anywhere, a macOS or Windows user pays nothing
# at all, and the ~6.5ms belongs only to a Linux user with a non-ASCII path —
# where the bug is actually reachable. The 71ms case is a path that is already
# broken and would otherwise have saved nothing at all.
#
# REMEMBER_UTF8_STRICT=1 forces it on anyway. Without that the behaviour would
# be untestable everywhere except a Linux runner, and a fix nobody can exercise
# locally is a fix nobody maintains.
_remember_should_check_utf8() {
    # ${OSTYPE:-}: bash always sets it, but this file is sourced by callers
    # running under `set -u`, and one unguarded expansion there aborts the hook.
    local _os="${OSTYPE:-}"
    [ "${REMEMBER_UTF8_STRICT:-0}" = "1" ] || [ "${_os#linux}" != "$_os" ]
}

# The two alphabets, for the drive-letter fold below. Held as constants so the
# fold is a pair of parameter expansions and not a fork: session_dir_slug used
# to run on every single tool call via post-tool-hook.sh; since #913 that
# caller only reaches it on a cache miss, but the other sourcing site
# (session-start-hook.sh, once per session) and the cost of a fork here are
# both unchanged, so the no-fork discipline still earns its keep.
#
# `${x,,}` would be one expansion and is what this used to use — but it is bash
# 4 syntax, a runtime "bad substitution" on macOS's bash 3.2. The CYGPATH_STUB
# in tests/test_config_dir_normalisation.py already avoids it for exactly that
# reason; used here it made the cygpath branch unrunnable on the platform this
# is developed on, so that branch had no local coverage at all.
_REMEMBER_DRIVE_UPPER="ABCDEFGHIJKLMNOPQRSTUVWXYZ"
_REMEMBER_DRIVE_LOWER="abcdefghijklmnopqrstuvwxyz"

session_dir_slug() {
    local path="$1"
    local _drive_at
    if command -v cygpath >/dev/null 2>&1; then
        local winpath
        winpath=$(cygpath -w "$path" 2>/dev/null) || winpath="$path"
        # An exit status is not the only way cygpath declines to answer: it can
        # exit 0 and print nothing, and that emptied the path outright — the
        # slug became "" and resolved to ~/.claude/projects/ itself. The same
        # guard is already on claude_projects_dir's cygpath call a hundred
        # lines above; this one did not have it. Nothing back means keep what
        # we were given (#294).
        [ -n "$winpath" ] || winpath="$path"
        # Past MAX_PATH, `cygpath -w` answers in the Win32 long-path spelling:
        # \\?\C:\dev\... for a drive path, \\?\UNC\server\share\... for a UNC
        # one. Strip that back off before anything below looks at the string,
        # with parameter expansions rather than a fork — this runs on every
        # single tool call (#294).
        #
        # The prefix is OURS. Claude Code slugs the cwd it holds and never adds
        # it, so a slug carrying it names a directory that does not exist —
        # four leading dashes and a different hash, the #157/#166 silent miss.
        # And the fold below is `case "$path" in ?:*)`, which \\?\C: cannot
        # match, so the drive letter also stopped folding: #263's condition,
        # reintroduced for exactly the deep paths the 200-char truncation
        # exists to protect.
        #
        # \\?\UNC\ maps back to \\ and not to nothing: it IS \\server\share,
        # spelled for Win32, and dropping the two leading separators would slug
        # one directory two ways just as surely — the same argument as #263,
        # with no drive letter to fold.
        #
        # Inside the cygpath branch on purpose: this undoes what cygpath just
        # did, and nothing more. A backslash is an ordinary filename byte on
        # Linux, so a directory literally named \\?\C: can exist there and
        # Claude Code would slug it literally. Stripping unconditionally would
        # rename that store. Same reason pipeline/slug.py is untouched — it
        # never runs cygpath, so it never sees a prefix this plugin put there.
        # Expansion tests with each prefix held in a variable, not quoted
        # literals in a case pattern (#898 round 9, a directory-scanner
        # hold shape). The UNC form is tested first: it also starts with
        # the plain long-path prefix.
        local _unc_pfx='\\?\UNC\' _long_pfx='\\?\'
        if [ "${winpath#"$_unc_pfx"}" != "$winpath" ]; then
            winpath='\\'"${winpath#"$_unc_pfx"}"
        elif [ "${winpath#"$_long_pfx"}" != "$winpath" ]; then
            winpath="${winpath#"$_long_pfx"}"
        fi
        path="$winpath"
    fi
    # Lowercase the drive letter to match Claude Code — unconditionally, not
    # only when cygpath happens to be on PATH (#263).
    #
    # That condition is what let one machine produce both spellings. With
    # cygpath present every shape converges here and there is no bug; with it
    # absent this step was skipped entirely, so a path resolve-paths.sh had
    # uppercased stayed uppercase while a shape it could not match stayed
    # lowercase. The store split in two, and only git could see it.
    #
    # The direction is not a free choice. Git for Windows ships cygpath, so the
    # working majority already has the lowercase spelling on disk; uppercasing
    # would fix one reporter and rename every other store — trading a loud bug
    # for a quiet one. Only the drive letter is touched: every component after
    # it keeps its case, on Windows and in Claude Code's slug alike.
    # `?:` and not `[A-Z]:`: a bracket range in a glob pattern follows the
    # locale's collation, and under en_US.UTF-8 `[A-Z]` matches lower-case
    # letters too — the same trap that made the slug sed locale-proof by hand
    # above. The membership test below is the range check, done with a literal
    # substring and therefore collation-free: a first character that is not an
    # upper-case ASCII letter leaves the whole prefix intact and nothing is
    # folded. Without that, a locale-widened match would index past the end of
    # the lower-case alphabet and silently DELETE the drive letter.
    if [ "${path#?:}" != "$path" ]; then
        _drive_at="${_REMEMBER_DRIVE_UPPER%%"${path:0:1}"*}"
        if [ "$_drive_at" != "$_REMEMBER_DRIVE_UPPER" ]; then
            path="${_REMEMBER_DRIVE_LOWER:${#_drive_at}:1}${path:1}"
        fi
    fi
    # The UTF-8 well-formedness table, one expression per row. Ranges matter:
    # a lead byte does not accept every continuation. \355 (U+D800-DFFF, the
    # surrogate block) and the overlong \340/\360 forms are not valid UTF-8,
    # and the decoder emits one replacement character per byte for them — so
    # they must fall through to the catch-all below rather than collapse here.
    # Each lead also takes EXACTLY its own continuations: an unbounded run
    # would swallow the lone continuation bytes after a valid sequence, which
    # again are one replacement character each.
    #
    # Verified against the real regex under node over several thousand generated
    # paths: identical for ALL well-formed UTF-8. What still differs is a lead
    # byte not followed by the continuations it requires — anywhere in the
    # string, not only at the end. The decoder folds that into a single
    # replacement character by the maximal-subpart rule; this gives one dash per
    # byte. Expressing it needs the decoder's state machine, which sed does not
    # have.
    #
    # macOS enforces well-formed UTF-8 and Windows paths come from UTF-16, but
    # Linux enforces nothing: every byte except / and NUL is a legal filename,
    # so a legacy-encoded or corrupted directory name reaches this. Tracked in
    # #186. When it happens the slug misses and the missing-session-directory
    # warning says so, rather than the pipeline sitting silent — which is the
    # difference that matters.
    # A raw newline is a legal byte in a POSIX filename (only / and NUL are
    # not) and is sed's own record separator, so it splits the input before any
    # s/// rule sees it and would survive into the slug untouched — missing the
    # directory exactly the way the locale bug did. Convert it here, where bash
    # still has the string whole.
    local _orig="$path"

    # The byte table below is exact for well-formed UTF-8 and only for that. A
    # lead byte missing its continuations gets one dash per byte here, where the
    # real decoder folds it into a single replacement character by the
    # maximal-subpart rule. macOS enforces well-formed UTF-8 and Windows paths
    # come from UTF-16, but Linux enforces nothing — every byte except / and NUL
    # is a legal filename, so a legacy-encoded or corrupted directory name gets
    # here (#186).
    #
    # Expressing maximal-subpart needs the decoder's state machine, which sed
    # does not have and Python does. So: ask Python, but only for a path that is
    # both non-ASCII AND actually malformed. An all-ASCII path — the overwhelming
    # majority, and this function runs on every tool call — never even reaches
    # the `iconv` check, let alone the subprocess.
    if _remember_should_check_utf8; then
    # Any byte at or above 0x80 — anything that could be part of a multi-byte
    # sequence. The earlier form (`[!$' \t'-~]`) also caught DEL and the C0
    # controls, which are always valid single-byte ASCII and could never be what
    # this looks for; they paid for a check that can only answer yes.
    #
    # The range starts at \001, not \000, and that is not a style choice: bash
    # cannot hold a NUL in a string, so $'\000' expands to NOTHING and the
    # bracket degenerates into `[!-\177]` — "any character except - and DEL" —
    # which matches essentially every path. The tightest-looking form of this
    # test is the loosest one, and it costs a fork per tool call. A NUL cannot
    # appear in an argv string anyway, so starting at \001 loses nothing.
    # Detect under LC_ALL=C, then act.
    #
    # What is established: on the macOS CI runners this same expression matched
    # plain ASCII paths and forked `iconv` on every one, while answering
    # correctly on a local macOS box. Three consecutive runs failed
    # (30235721355, 30236170724, 30237326112) and the run that added LC_ALL=C
    # passed (30237861167), all on the same test.
    #
    # What is NOT established is the mechanism. The obvious candidate is that a
    # bracket RANGE is matched by collation order rather than byte value — the
    # same trap this file already documents for `[a-z]` in the sed program
    # below — but a sweep of all 55 installed locales under bash 3.2 failed to
    # reproduce it, so the runner must differ in bash build or locale data in
    # some way not identified. Forcing byte semantics fixes it either way and
    # costs nothing; the honest label is "empirically necessary, mechanism
    # unconfirmed".
    #
    # The result is stashed in a flag rather than acted on inside the test,
    # because the branch below can return early and would leave the caller's
    # locale changed.
    local _high_byte=0 _lc_was_set="${LC_ALL+set}" _lc_prev="${LC_ALL:-}"
    LC_ALL=C
    # The bracket is built in a variable, unquoted in the pattern so it stays
    # a pattern: the same bytes $'\001'-$'\177' the old `case` arm held.
    local _hb_glob="[!"$'\001'"-"$'\177'"]"
    if [[ "$path" == *$_hb_glob* ]]; then
        _high_byte=1
    fi
    if [ -n "$_lc_was_set" ]; then LC_ALL="$_lc_prev"; else unset LC_ALL; fi

    if [ "$_high_byte" = 1 ]; then
        if command -v iconv >/dev/null 2>&1 \
            && ! printf '%s' "$path" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
            local _py_slug="${PIPELINE_DIR:-}/pipeline/slug.py"
            if [ -f "$_py_slug" ]; then
                local _decoded
                # Resolves PYTHON on first use (#662); no-op outside lazy
                # mode, same as lib-memory-dir.sh's copy of this guard.
                declare -f _remember_python >/dev/null 2>&1 && _remember_python
                _decoded=$(_remember_slug_run_python "$_py_slug" "$path" 2>/dev/null) \
                    && [ -n "$_decoded" ] && { printf '%s\n' "$_decoded"; return 0; }
            fi
            # No Python to ask: fall through to the byte table, which is
            # wrong for this input in a known and documented way rather than
            # failing.
        fi
    fi
    fi

    path=${path//$'\n'/-}
    local _slug
    _slug=$(printf '%s\n' "$path" | LC_ALL=C sed "${_REMEMBER_SLUG_SED[@]}")

    # Past 200 characters Claude Code keeps the first 200 and appends a hash of
    # the ORIGINAL path. Nothing here truncated, so any project whose slugged
    # path was longer computed a directory Claude Code never created: the hook
    # found no transcript and memory silently never saved (#157). Reachable
    # without anything exotic — deep module nesting under a long home directory
    # gets there.
    #
    # The hash needs signed-32-bit wraparound and base36, which bash does not
    # do well, so it comes from pipeline/slug.py — the same implementation the
    # Python side uses, rather than a second transcription of the algorithm.
    # Only over-long paths pay the subprocess; the common path never forks.
    if [ ${#_slug} -le 200 ]; then
        printf '%s\n' "$_slug"
        return 0
    fi

    local _hash _slug_py="${PIPELINE_DIR:-}/pipeline/slug.py"
    if [ -f "$_slug_py" ]; then
        # Resolves PYTHON on first use (#662); no-op outside lazy mode.
        declare -f _remember_python >/dev/null 2>&1 && _remember_python
        _hash=$(_remember_slug_run_python "$_slug_py" --hash "$_orig" 2>/dev/null) || _hash=""
    else
        _hash=""
    fi

    # The hash comes from another file resolved through PIPELINE_DIR, so a stale
    # or wrong-version plugin copy could return anything at all and it would be
    # appended verbatim — a NEW wrong directory rather than the old wrong one.
    # Base36 is the whole alphabet a real hash can use, so anything else is not
    # one, and falling back is safer than trusting it.
    if [[ "$_hash" == *[!0-9a-z]* ]]; then
        _hash=""
    fi

    # No usable hash (no Python, no plugin dir): emit the untruncated slug —
    # wrong, but exactly as wrong as before, and the missing-session-directory
    # warning (#156) will say so rather than leaving it invisible.
    if [ -z "$_hash" ]; then
        printf '%s\n' "$_slug"
        return 0
    fi
    printf '%s-%s\n' "${_slug:0:200}" "$_hash"
}
