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
#   cmdcap doctor       show what was detected (shell, log, clipboard)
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

# ---------------------------------------------------------------------------
# Clipboard auto-detect
# ---------------------------------------------------------------------------
_cmdcap_have() { command -v "$1" >/dev/null 2>&1; }

# Pick how to reach the clipboard on this machine. Prints one word.
_cmdcap_clipboard_method() {
    if [ -n "${CMDCAP_CLIPBOARD:-}" ]; then echo custom; return; fi
    local ssh=
    [ -n "${SSH_TTY:-}${SSH_CONNECTION:-}" ] && ssh=1
    if [ -n "${WAYLAND_DISPLAY:-}" ] && _cmdcap_have wl-copy; then echo wl-copy
    elif [ -n "${DISPLAY:-}" ] && _cmdcap_have xclip; then echo xclip
    elif [ -n "${DISPLAY:-}" ] && _cmdcap_have xsel; then echo xsel
    elif [ -z "$ssh" ] && _cmdcap_have pbcopy; then echo pbcopy
    elif _cmdcap_have clip.exe; then echo clip.exe
    elif _cmdcap_have termux-clipboard-set; then echo termux
    elif [ -n "${TMUX:-}" ] && _cmdcap_have tmux; then echo tmux
    elif _cmdcap_have base64 && { : > /dev/tty; } 2>/dev/null; then echo osc52
    else echo none
    fi
}

# OSC 52 asks the terminal itself to set the clipboard, so it works over
# SSH and with no clipboard tool installed. Most modern terminals support
# it (kitty, WezTerm, Alacritty, foot, iTerm2, Windows Terminal, ...);
# some cap the size at around 100 KB.
_cmdcap_osc52() {
    local data
    data=$(base64 | tr -d '\r\n')
    if [ -n "${STY:-}" ]; then
        # GNU screen: pass it through to the outer terminal
        printf '\033P\033]52;c;%s\007\033\\' "$data" > /dev/tty
    else
        printf '\033]52;c;%s\007' "$data" > /dev/tty
    fi
}

_cmdcap_clipboard_copy() {
    case "$1" in
        custom) sh -c "$CMDCAP_CLIPBOARD" ;;
        wl-copy) wl-copy ;;
        xclip) xclip -selection clipboard ;;
        xsel) xsel --clipboard --input ;;
        pbcopy) pbcopy ;;
        clip.exe) clip.exe ;;
        termux) termux-clipboard-set ;;
        # -w also hands it to the outer terminal's clipboard (tmux 3.2+)
        tmux) tmux load-buffer -w - 2>/dev/null || tmux load-buffer - ;;
        osc52) _cmdcap_osc52 ;;
        *) return 1 ;;
    esac
}

# Remove logs left behind by shells that have since exited.
_cmdcap_prune() {
    [ -n "${ZSH_VERSION:-}" ] && setopt localoptions nullglob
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

_cmdcap_rotate() {
    local lines
    lines=$(wc -l < "$CMDCAP_LOG" 2>/dev/null || echo 0)
    if [ "$lines" -gt "$CMDCAP_MAX_LINES" ]; then
        local start
        start=$(grep -anF "$(printf '\033')]0;CMDCAP_START;" "$CMDCAP_LOG" | tail -n "$CMDCAP_MAX_BLOCKS" | head -1 | cut -d: -f1)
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
# Public command: cmdcap [N | list [N] | help]
# ---------------------------------------------------------------------------
# The log is parsed in one awk pass. Markers are only recognised with their
# ESC ] 0 ; prefix, so output that merely contains the text "CMDCAP_START;"
# (say, `cat cmdcap.sh`) can't be mistaken for one. A marker can sit
# anywhere in a line; everything between a START and its END is the
# command's output, byte for byte.
#
#   mode=copy  n=N  -> prints "$ <cmd>" and the output of the Nth newest
#                      command; exits 3 (printing the count) if there are
#                      fewer than N
#   mode=list  n=N  -> prints the newest N commands, numbered so the number
#                      is what you'd pass to `cmdcap N`
_cmdcap_awk='
function decode(s,    out, i, c) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\" && i < length(s)) {
            i++
            c = substr(s, i, 1)
            out = out (c == "n" ? "\n" : c)
        } else {
            out = out c
        }
    }
    return out
}
BEGIN {
    S = "\033]0;CMDCAP_START;"
    E = "\033]0;CMDCAP_END;"
    nb = 0
    open = 0
}
{
    line = $0
    sub("\r$", "", line)   # logs recorded through a pty (fish) have CRLF
    while (1) {
        ps = index(line, S)
        pe = index(line, E)
        if (ps == 0 && pe == 0) break
        if (ps && (pe == 0 || ps < pe)) { p = ps; kind = "S"; ml = length(S) }
        else { p = pe; kind = "E"; ml = length(E) }

        if (open) out[nb] = out[nb] substr(line, 1, p - 1)
        rest = substr(line, p + ml)
        b = index(rest, "\007")
        if (b) { payload = substr(rest, 1, b - 1); line = substr(rest, b + 1) }
        else { payload = rest; line = "" }
        sc = index(payload, ";")
        id = substr(payload, 1, sc - 1)
        val = substr(payload, sc + 1)

        if (kind == "S") {
            nb++
            open = 1
            bid[nb] = id
            cmd[nb] = val
            out[nb] = ""
            ec[nb] = ""
        } else if (open && id == bid[nb]) {
            open = 0
            ec[nb] = val
        }
    }
    if (open) out[nb] = out[nb] line "\n"
}
END {
    if (mode == "copy") {
        if (nb < n) { print nb; exit 3 }
        i = nb - n + 1
        o = out[i]
        if (!keep_ansi) {
            gsub("\033\\[[0-?]*[ -/]*[@-~]", "", o)                # CSI: colors, cursor
            gsub("\033\\][^\007\033]*(\007|\033\\\\)", "", o)   # OSC: titles etc.
            gsub("\033[P_^][^\033]*\033\\\\", "", o)              # DCS/APC/PM
            gsub("\033[()][0-9A-Za-z]", "", o)                    # charset select
            gsub("\033[=>78]", "", o)                             # keypad, save/restore
        }
        # Carriage returns: keep what a terminal would end up showing on each
        # line (progress bars, and the \r a pty puts before every \n).
        nl = split(o, L, "\n")
        o = ""
        for (j = 1; j <= nl; j++) {
            l = L[j]
            sub("\r+$", "", l)
            while ((k = index(l, "\r")) > 0) l = substr(l, k + 1)
            o = o l (j < nl ? "\n" : "")
        }
        sub("\n$", "", o)
        print "$ " decode(cmd[i])
        if (o != "") print o
    } else if (mode == "count") {
        print nb
    } else if (mode == "list") {
        first = nb - n + 1
        if (first < 1) first = 1
        for (i = first; i <= nb; i++) {
            c = decode(cmd[i])
            gsub("\n", " ⏎ ", c)
            status = (ec[i] != "" && ec[i] != "0") ? "  [exit " ec[i] "]" : ""
            printf "%3d  %s%s\n", nb - i + 1, c, status
        }
    }
}
'

_cmdcap_copy() {
    local n="${1:-1}"
    n="${n#-}"
    case "$n" in
        ''|*[!0-9]*|0)
            echo "cmdcap: '${1:-}' isn't a valid command number (try 'cmdcap list')." >&2
            return 1 ;;
    esac

    local content rc
    content=$(awk -v mode=copy -v n="$n" -v keep_ansi="${CMDCAP_KEEP_ANSI:-0}" \
        "$_cmdcap_awk" "$CMDCAP_LOG" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 3 ]; then
        echo "cmdcap: only $content command(s) captured so far." >&2
        return 1
    elif [ "$rc" -ne 0 ]; then
        echo "cmdcap: couldn't read $CMDCAP_LOG" >&2
        return 1
    fi

    local cmd=${content%%$'\n'*} method
    cmd=${cmd#\$ }
    method=$(_cmdcap_clipboard_method)
    if [ "$method" = none ] || ! printf '%s\n' "$content" | _cmdcap_clipboard_copy "$method"; then
        printf '%s\n' "$content"
        echo "cmdcap: couldn't reach a clipboard ($method); printed it above instead. Run 'cmdcap doctor' for details." >&2
        return 1
    fi
    case "$method" in
        osc52) echo "cmdcap: sent command #$n (\"$cmd\") to your terminal's clipboard (OSC 52)." >&2 ;;
        tmux) echo "cmdcap: copied command #$n (\"$cmd\") to the tmux buffer and clipboard." >&2 ;;
        *) echo "cmdcap: copied command #$n (\"$cmd\") and its output to clipboard." >&2 ;;
    esac
}

_cmdcap_list() {
    local count="${1:-10}"
    case "$count" in ''|*[!0-9]*) count=10 ;; esac
    local out
    out=$(awk -v mode=list -v n="$count" "$_cmdcap_awk" "$CMDCAP_LOG" 2>/dev/null)
    if [ -z "$out" ]; then
        echo "cmdcap: no captured commands yet." >&2
        return 1
    fi
    printf '%s\n' "$out"
}

_cmdcap_doctor() {
    local shell=${CMDCAP_SHELL:-}
    [ -z "$shell" ] && [ -n "${ZSH_VERSION:-}" ] && shell="zsh $ZSH_VERSION"
    [ -z "$shell" ] && [ -n "${BASH_VERSION:-}" ] && shell="bash $BASH_VERSION"
    local method hint=
    method=$(_cmdcap_clipboard_method)
    case "$method" in
        none)
            hint="nothing usable found"
            if [ -n "${WAYLAND_DISPLAY:-}" ]; then hint="$hint - install wl-clipboard"
            elif [ -n "${DISPLAY:-}" ]; then hint="$hint - install xclip or xsel"
            fi ;;
        osc52) hint="terminal escape sequence; needs a terminal with OSC 52 support" ;;
        custom) hint="CMDCAP_CLIPBOARD=$CMDCAP_CLIPBOARD" ;;
    esac
    echo "shell:      $shell"
    echo "log:        ${CMDCAP_LOG:-(not set)}"
    if [ -n "${CMDCAP_LOG:-}" ] && [ -f "$CMDCAP_LOG" ]; then
        echo "captured:   $(awk -v mode=count "$_cmdcap_awk" "$CMDCAP_LOG" 2>/dev/null) command(s), $(wc -l < "$CMDCAP_LOG" | tr -d ' ') log lines (limit $CMDCAP_MAX_LINES)"
    fi
    echo "clipboard:  $method${hint:+ ($hint)}"
    [ -n "${SSH_TTY:-}${SSH_CONNECTION:-}" ] && echo "ssh:        yes"
    [ -n "${TMUX:-}" ] && echo "tmux:       yes"
    return 0
}

_cmdcap_help() {
    cat <<'EOF'
cmdcap — capture your last N shell commands + their output, copy to clipboard

Usage:
  cmdcap              Copy the most recent command + its output
  cmdcap N             Copy the Nth most recent command + its output
  cmdcap list [N]      List the last N captured commands (default 10)
  cmdcap doctor        Show what cmdcap detected (shell, log, clipboard)
  cmdcap help          Show this message
EOF
}

cmdcap() {
    case "${1:-}" in
        ''|[0-9]*) _cmdcap_copy "${1:-}" ;;
        list) shift; _cmdcap_list "$@" ;;
        doctor) _cmdcap_doctor ;;
        help|-h|--help) _cmdcap_help ;;
        *) echo "cmdcap: unknown argument '$1' (try 'cmdcap help')" >&2; return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Run as a program instead of being sourced:
#   bash cmdcap.sh [N | list [N] | help | rotate | prune]
# with CMDCAP_LOG pointing at a log. cmdcap.fish uses this so the parsing
# and clipboard code only live in one place.
# ---------------------------------------------------------------------------
if [ -n "${BASH_VERSION:-}" ] && [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
    case "${1:-}" in
        help|-h|--help) _cmdcap_help; exit ;;
    esac
    if [ -z "${CMDCAP_LOG:-}" ]; then
        echo "cmdcap: CMDCAP_LOG isn't set (source this file from your shell's rc file instead)" >&2
        exit 2
    fi
    case "${1:-}" in
        rotate) _cmdcap_rotate ;;
        prune) _cmdcap_prune ;;
        *) cmdcap "$@" ;;
    esac
    exit
fi

# Only interactive shells. In a script there's no prompt to hook, and
# redirecting the script's output through tee would just get in the way.
case $- in
    *i*) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac


# One log per shell. A shared log meant two open terminals interleaved their
# output and `cmdcap` in one could hand you the other one's command.
# CMDCAP_LOG is deliberately not exported, so a nested shell gets its own.
: "${CMDCAP_LOG:="$CMDCAP_DIR/session-$$.log"}"

mkdir -p "$CMDCAP_DIR" 2>/dev/null
touch "$CMDCAP_LOG" 2>/dev/null
_cmdcap_prune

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
_cmdcap_open=0

# Markers are wrapped in an OSC "set title" escape (ESC ] 0 ; ... BEL).
# Terminals overwhelmingly treat unrecognized OSC payloads as "set the
# window title" and don't print them into the scrollback — so in practice
# they're near-invisible, at the cost of a momentary title flicker. This
# isn't guaranteed on every terminal emulator (see docs/DESIGN.md).
#
# No newline after the marker: it used to print one, which showed up as a
# blank line before and after every command. The parser below copes with
# markers sitting in the middle of a line.
_cmdcap_mark() {
    printf '\033]0;%s\007' "$1"
}

# Make a command line safe to put inside a marker: escape backslashes and
# newlines (decoded again by the parser) and drop ESC/BEL, which would end
# the escape sequence early.
_cmdcap_encode() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//$'\n'/\\n}
    s=${s//$'\a'/}
    s=${s//$'\e'/}
    REPLY=$s
}

# Called with the full command line, right before it runs.
_cmdcap_start() {
    local cmd=$1
    # trim leading whitespace
    cmd=${cmd#"${cmd%%[![:space:]]*}"}
    case "$cmd" in
        '') return ;;
        cmdcap|cmdcap[[:space:]]*) return ;;
    esac
    _cmdcap_id=$((_cmdcap_id + 1))
    _cmdcap_open=1
    _cmdcap_encode "$cmd"
    _cmdcap_mark "CMDCAP_START;${_cmdcap_id};${REPLY}"
}

_cmdcap_precmd() {
    local ec=$?
    _cmdcap_armed=${_cmdcap_arm_after_prompt:-0}
    if [ "$_cmdcap_open" = 1 ]; then
        _cmdcap_open=0
        _cmdcap_mark "CMDCAP_END;${_cmdcap_id};${ec}"
        _cmdcap_rotate
    fi
    return $ec
}

# ---------------------------------------------------------------------------
# Hook into bash or zsh
# ---------------------------------------------------------------------------
# bash has no real "preexec". The DEBUG trap fires before *every simple
# command* — so `a | b`, `a && b` and loop bodies each fire it, and so does
# everything in PROMPT_COMMAND. Using it naively split pipelines into
# separate captures and recorded other prompt hooks as commands.
#
# Instead, PS0 (expanded once, right after you press Enter and before the
# line runs; bash 4.4+) arms a flag through an arithmetic side effect, and
# the DEBUG trap only acts on the first command after that. The command text
# comes from history, which holds the whole line as typed.
_cmdcap_bash_debug() {
    local ec=$?
    if [ "${_cmdcap_armed:-0}" = 1 ]; then
        _cmdcap_armed=0
        if [ "$1" != _cmdcap_precmd ]; then
            local h num line
            h=$(HISTTIMEFORMAT= builtin history 1 2>/dev/null)
            h=${h#"${h%%[![:space:]]*}"}
            num=${h%%[!0-9]*}
            line=${h#"$num"}
            line=${line#\*}
            line=${line#"${line%%[![:space:]]*}"}
            # If the history number didn't move, this line wasn't saved
            # (HISTCONTROL=ignorespace, `set +o history`) and `history 1`
            # is some older line. Keep it only if it plausibly is this one
            # (ignoredups), otherwise fall back to $BASH_COMMAND.
            if [ -z "$num" ] || { [ "$num" = "${_cmdcap_histnum:-}" ] && case "$line" in *"$1"*) false ;; *) true ;; esac; }; then
                line=$1
            fi
            _cmdcap_histnum=$num
            _cmdcap_start "$line"
        fi
    fi
    return $ec
}

# $1 is the output of `trap -p DEBUG`, taken at the top level. Keeps any
# existing DEBUG trap, running it after ours with $? preserved.
_cmdcap_install_trap() {
    PROMPT_COMMAND=${PROMPT_COMMAND/'; _cmdcap_install_trap "$(trap -p DEBUG)"'/}
    local prev=
    case "$1" in
        *_cmdcap_bash_debug*) return ;;  # already ours
        trap\ *)
            eval "_cmdcap_trap_arg() { prev=\$2; }; _cmdcap_trap_arg ${1#trap }"
            unset -f _cmdcap_trap_arg
            ;;
    esac
    trap "_cmdcap_bash_debug \"\$BASH_COMMAND\"${prev:+; $prev}" DEBUG
}

if [ -n "${BASH_VERSION:-}" ]; then
    _cmdcap_histnum=$(HISTTIMEFORMAT= builtin history 1 2>/dev/null)
    _cmdcap_histnum=${_cmdcap_histnum#"${_cmdcap_histnum%%[![:space:]]*}"}
    _cmdcap_histnum=${_cmdcap_histnum%%[!0-9]*}

    if [ -n "${bash_preexec_imported:-}${__bp_imported:-}" ]; then
        # bash-preexec (used by atuin, starship, ...) owns the DEBUG trap;
        # plug into its hook arrays instead of fighting over it.
        case " ${preexec_functions[*]} " in
            *" _cmdcap_start "*) ;;
            *) preexec_functions+=(_cmdcap_start) ;;
        esac
        case " ${precmd_functions[*]} " in
            *" _cmdcap_precmd "*) ;;
            *) precmd_functions=(_cmdcap_precmd "${precmd_functions[@]}") ;;
        esac
    else
        case "${PROMPT_COMMAND:-}" in
            *_cmdcap_precmd*) ;; # already installed
            *) PROMPT_COMMAND="_cmdcap_precmd${PROMPT_COMMAND:+; $PROMPT_COMMAND}" ;;
        esac

        if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 4 ]; }; then
            case "${PS0:-}" in
                *_cmdcap_armed*) ;;
                *) PS0='${_cmdcap_ps0[_cmdcap_armed=1]-}'"${PS0:-}" ;;
            esac
        else
            # No PS0 before bash 4.4: arm at the end of our prompt hook
            # instead. Hooks that run after ours in PROMPT_COMMAND may get
            # recorded as commands there.
            _cmdcap_arm_after_prompt=1
            _cmdcap_armed=1
        fi

        # The DEBUG trap itself is installed at the first prompt rather than
        # here: inside a sourced file bash hides the current DEBUG trap
        # (`trap -p DEBUG` prints nothing), so we couldn't see - and would
        # silently clobber - one that was already set. PROMPT_COMMAND runs at
        # the top level, where it's visible. The step removes itself after.
        case "$PROMPT_COMMAND" in
            *_cmdcap_install_trap*) ;;
            *) PROMPT_COMMAND=${PROMPT_COMMAND/_cmdcap_precmd/_cmdcap_precmd; _cmdcap_install_trap \"\$(trap -p DEBUG)\"} ;;
        esac
    fi
elif [ -n "${ZSH_VERSION:-}" ]; then
    autoload -Uz add-zsh-hook
    add-zsh-hook preexec _cmdcap_start
    add-zsh-hook precmd _cmdcap_precmd
fi

