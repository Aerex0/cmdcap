#!/usr/bin/env bash
# cmdcap — capture your last N shell commands + their output, copy to clipboard.
#
# Install: add this line to ~/.bashrc or ~/.zshrc
#   source /path/to/cmdcap.sh
#
# Usage:
#   cmdcap              copy the most recent command + its output
#   cmdcap 2            copy the 2nd most recent command + its output
#   cmdcap list [N]      list the last N captured commands (default 10)
#   cmdcap help         show usage
#
# Known limitations (see docs/DESIGN.md for the full reasoning):
#   - Full-screen/TUI programs (vim, less, htop, ssh, password prompts) can
#     render oddly while this is active, because the session's output is
#     duplicated through `tee`, which isn't a real TTY.
#   - Markers are wrapped in an OSC escape sequence so terminals generally
#     swallow them instead of printing them, but this isn't 100% universal
#     across every terminal emulator; you may occasionally see a stray blip.

: "${CMDCAP_DIR:="$HOME/.cache/cmdcap"}"
: "${CMDCAP_MAX_BLOCKS:=20}"
: "${CMDCAP_MAX_LINES:=20000}"

# One log per shell. A shared log meant two open terminals interleaved their
# output and `cmdcap` in one could hand you the other one's command.
# CMDCAP_LOG is deliberately not exported, so a nested shell gets its own.
: "${CMDCAP_LOG:="$CMDCAP_DIR/session-$$.log"}"

mkdir -p "$CMDCAP_DIR" 2>/dev/null
touch "$CMDCAP_LOG" 2>/dev/null

# Remove logs left behind by shells that have since exited.
_cmdcap_prune() {
    [ -n "$ZSH_VERSION" ] && setopt localoptions nullglob
    local f pid
    for f in "$CMDCAP_DIR"/session-*.log; do
        [ -e "$f" ] || continue
        pid=${f##*/session-}
        pid=${pid%.log}
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        [ "$pid" = "$$" ] && continue
        kill -0 "$pid" 2>/dev/null || rm -f "$f"
    done
}
_cmdcap_prune

# ---------------------------------------------------------------------------
# Clipboard auto-detect
# ---------------------------------------------------------------------------
_cmdcap_clipboard_copy() {
    if [ -n "$WAYLAND_DISPLAY" ] && command -v wl-copy >/dev/null 2>&1; then
        wl-copy
    elif command -v xclip >/dev/null 2>&1; then
        xclip -selection clipboard
    elif command -v xsel >/dev/null 2>&1; then
        xsel --clipboard --input
    elif command -v pbcopy >/dev/null 2>&1; then
        pbcopy
    elif command -v clip.exe >/dev/null 2>&1; then
        clip.exe
    else
        cat
        echo "cmdcap: no clipboard tool found (install xclip, xsel, or wl-clipboard); printed above instead." >&2
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Logging setup (idempotent — safe to source more than once)
# ---------------------------------------------------------------------------
# IMPORTANT: markers are written to the SAME redirected stdout as regular
# command output (never a separate file descriptor). An earlier version of
# this script wrote markers through a side-channel fd for a "cleaner" log,
# but that introduced a real race: `tee` (reading asynchronously from a
# process-substitution pipe) can lag behind a synchronous side-channel
# write, so the end-of-command marker could land in the log *before* the
# command's own output. Funneling everything through one fd guarantees the
# order on disk matches the order things actually happened.
#
# The "already set up" flag is a plain shell variable, not exported: an
# exported flag leaked into anything started from this shell (tmux, an IDE,
# a new terminal window) and those shells then silently skipped capture.
if [ -z "${_cmdcap_tee_active:-}" ]; then
    exec > >(tee -a "$CMDCAP_LOG") 2>&1
    _cmdcap_tee_active=1
fi

_cmdcap_id=${_cmdcap_id:-0}
_cmdcap_skip=0

# Markers are wrapped in an OSC "set title" escape (ESC ] 0 ; ... BEL).
# Terminals overwhelmingly treat unrecognized OSC payloads as "set the
# window title" and don't print them into the scrollback — so in practice
# they're near-invisible, at the cost of a momentary title flicker. This
# isn't guaranteed on every terminal emulator (see docs/DESIGN.md).
_cmdcap_mark() {
    printf '\033]0;%s\007\n' "$1"
}

_cmdcap_preexec() {
    local cmd="$1"
    case "$cmd" in
        # bash's DEBUG trap also fires when it runs $PROMPT_COMMAND itself —
        # this is that spurious self-trigger, not a real user command, so
        # bail out without touching _cmdcap_skip/_cmdcap_id.
        _cmdcap_precmd) return ;;
        cmdcap|cmdcap\ *) _cmdcap_skip=1; return ;;
        *) _cmdcap_skip=0 ;;
    esac
    _cmdcap_id=$((_cmdcap_id + 1))
    _cmdcap_mark "CMDCAP_START;${_cmdcap_id};${cmd}"
}

_cmdcap_precmd() {
    local ec=$?
    if [ "$_cmdcap_skip" -eq 0 ]; then
        _cmdcap_mark "CMDCAP_END;${_cmdcap_id};${ec}"
        _cmdcap_rotate
    fi
    return $ec
}

_cmdcap_rotate() {
    local lines
    lines=$(wc -l < "$CMDCAP_LOG" 2>/dev/null || echo 0)
    if [ "$lines" -gt "$CMDCAP_MAX_LINES" ]; then
        local start
        start=$(grep -an 'CMDCAP_START;' "$CMDCAP_LOG" | tail -n "$CMDCAP_MAX_BLOCKS" | head -1 | cut -d: -f1)
        if [ -n "$start" ]; then
            # Rotate by truncating-and-rewriting the SAME inode, never by
            # `mv`-ing a replacement file into place. The `tee` pipe is a
            # long-lived file descriptor opened once at shell startup;
            # swapping in a new inode via `mv` would silently orphan it
            # onto the old (deleted) file, and every write after the first
            # rotation would vanish into the void.
            local tmpfile
            tmpfile=$(mktemp "${CMDCAP_LOG}.XXXXXX") || return
            tail -n +"$start" "$CMDCAP_LOG" > "$tmpfile"
            cat "$tmpfile" > "$CMDCAP_LOG"
            rm -f "$tmpfile"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Hook into bash or zsh
# ---------------------------------------------------------------------------
if [ -n "$BASH_VERSION" ]; then
    # Set up PROMPT_COMMAND *before* installing the DEBUG trap, so this
    # setup code itself doesn't get captured as a bogus "command".
    case "$PROMPT_COMMAND" in
        *_cmdcap_precmd*) ;; # already installed
        *) PROMPT_COMMAND="_cmdcap_precmd${PROMPT_COMMAND:+; $PROMPT_COMMAND}" ;;
    esac
    trap '_cmdcap_preexec "$BASH_COMMAND"' DEBUG
elif [ -n "$ZSH_VERSION" ]; then
    autoload -Uz add-zsh-hook
    add-zsh-hook preexec _cmdcap_preexec
    add-zsh-hook precmd _cmdcap_precmd
fi

# ---------------------------------------------------------------------------
# Public command: cmdcap [N | list [N] | help]
# ---------------------------------------------------------------------------
_cmdcap_copy() {
    local n="${1:-1}"
    n="${n#-}"
    case "$n" in
        ''|*[!0-9]*) n=1 ;;
    esac
    [ "$n" -lt 1 ] && n=1

    if [ ! -s "$CMDCAP_LOG" ]; then
        echo "cmdcap: no captured commands yet." >&2
        return 1
    fi

    local target_line line_no rest id cmd end_rel end_line output
    target_line=$(grep -an 'CMDCAP_START;' "$CMDCAP_LOG" | tail -n "$n" | head -1)
    if [ -z "$target_line" ]; then
        echo "cmdcap: only fewer than $n command(s) captured so far." >&2
        return 1
    fi

    line_no="${target_line%%:*}"
    rest="${target_line#*:}"
    id=$(printf '%s\n' "$rest" | sed -E 's/.*CMDCAP_START;([0-9]+);.*/\1/')
    cmd=$(printf '%s\n' "$rest" | sed -E 's/.*CMDCAP_START;[0-9]+;//' | tr -d '\007')

    end_rel=$(tail -n +"$((line_no + 1))" "$CMDCAP_LOG" | grep -an "CMDCAP_END;${id};" | head -1 | cut -d: -f1)

    if [ -n "$end_rel" ]; then
        end_line=$((line_no + end_rel - 1))
        output=$(sed -n "$((line_no + 1)),${end_line}p" "$CMDCAP_LOG")
    else
        output=$(tail -n +"$((line_no + 1))" "$CMDCAP_LOG")
    fi

    { printf '$ %s\n' "$cmd"; printf '%s\n' "$output"; } | _cmdcap_clipboard_copy
    echo "cmdcap: copied command #$n (\"$cmd\") and its output to clipboard." >&2
}

_cmdcap_list() {
    local count="${1:-10}"
    if [ ! -s "$CMDCAP_LOG" ]; then
        echo "cmdcap: no captured commands yet." >&2
        return 1
    fi
    grep -a 'CMDCAP_START;' "$CMDCAP_LOG" \
        | tail -n "$count" \
        | sed -E 's/.*CMDCAP_START;[0-9]+;//' \
        | tr -d '\007' \
        | nl -ba -s': ' \
        | tac
}

_cmdcap_help() {
    cat <<'EOF'
cmdcap — capture your last N shell commands + their output, copy to clipboard

Usage:
  cmdcap              Copy the most recent command + its output
  cmdcap N             Copy the Nth most recent command + its output
  cmdcap list [N]      List the last N captured commands (default 10)
  cmdcap help          Show this message
EOF
}

cmdcap() {
    case "$1" in
        ''|[0-9]*) _cmdcap_copy "$1" ;;
        list) shift; _cmdcap_list "$@" ;;
        help|-h|--help) _cmdcap_help ;;
        *) echo "cmdcap: unknown argument '$1' (try 'cmdcap help')" >&2; return 1 ;;
    esac
}
