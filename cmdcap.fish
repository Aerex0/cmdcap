# cmdcap for fish — capture your last commands + their output, copy to clipboard.
#
# Install: add this line to ~/.config/fish/config.fish
#   source /path/to/cmdcap.fish
#
# Usage is the same as in bash/zsh: cmdcap, cmdcap N, cmdcap list [N],
# cmdcap help.
#
# fish can't redirect its own output the way bash/zsh do with
# `exec > >(tee ...)`, so here the whole session runs inside `script`, which
# records everything the terminal shows into the log. Because `script`
# gives the shell a real terminal, full-screen programs and colors work
# normally. The parsing and clipboard code lives in cmdcap.sh (run with
# bash), next to this file.

status is-interactive; or return 0
if set -q CMDCAP_DISABLE; and test "$CMDCAP_DISABLE" != 0
    return 0
end

set -q CMDCAP_DIR; or set -g CMDCAP_DIR ~/.cache/cmdcap
set -q CMDCAP_MAX_BLOCKS; or set -g CMDCAP_MAX_BLOCKS 20
set -q CMDCAP_MAX_LINES; or set -g CMDCAP_MAX_LINES 20000

set -g __cmdcap_fish (realpath (status filename) 2>/dev/null; or status filename)
set -g __cmdcap_sh (dirname $__cmdcap_fish)/cmdcap.sh

function __cmdcap_run --description 'run cmdcap.sh with this shell'"'"'s settings'
    env CMDCAP_LOG=$CMDCAP_LOG CMDCAP_DIR=$CMDCAP_DIR CMDCAP_SHELL="fish $version" \
        CMDCAP_MAX_LINES=$CMDCAP_MAX_LINES CMDCAP_MAX_BLOCKS=$CMDCAP_MAX_BLOCKS \
        bash $__cmdcap_sh $argv
end

# ---------------------------------------------------------------------------
# Outside `script`: start the real session inside it.
# ---------------------------------------------------------------------------
# Are we the fish that `script` started? The outer shell exports its own
# pid in __CMDCAP_WRAPPER, and we're that fish if the pid is our grandparent
# (fish -> script -> outer fish). This can't use --init-command to set a
# flag: fish runs that *after* config.fish, which is too late. Once known,
# it's kept in a plain global and the exported variable is dropped, so
# anything launched from inside - tmux, a new terminal window, a nested
# fish - gets its own session.
if not set -q __cmdcap_wrapped; and set -q __CMDCAP_WRAPPER
    set -l parent (command ps -o ppid= -p $fish_pid 2>/dev/null | string trim)
    set -l grandparent (command ps -o ppid= -p $parent 2>/dev/null | string trim)
    if test -n "$grandparent"; and test "$grandparent" = "$__CMDCAP_WRAPPER"
        set -g __cmdcap_wrapped 1
    end
end
set -eg __CMDCAP_WRAPPER

if not set -q __cmdcap_wrapped
    if not isatty stdin; or not isatty stdout
        return 0
    end
    if not command -q script; or not command -q bash
        echo "cmdcap: needs 'script' and 'bash' on PATH; capture is off in this shell." >&2
        return 0
    end
    if not test -f $__cmdcap_sh
        echo "cmdcap: can't find $__cmdcap_sh; capture is off in this shell." >&2
        return 0
    end
    # Backstop against ever nesting sessions without end.
    set -l depth 0
    string match -qr '^[0-9]+$' -- "$__CMDCAP_DEPTH"; and set depth $__CMDCAP_DEPTH
    if test $depth -ge 4
        echo "cmdcap: already $depth capture sessions deep; not starting another." >&2
        return 0
    end

    mkdir -p $CMDCAP_DIR
    set -l log $CMDCAP_DIR/session-$fish_pid.log
    set -l fish_bin (status fish-path 2>/dev/null; or command -s fish)
    set -l login
    status is-login; and set login -l

    # The inner fish is started with a fixed command string, so nothing in
    # it needs quoting; the paths travel in environment variables. The -C
    # step loads cmdcap if config.fish didn't (i.e. it was sourced by hand).
    set -l init 'set -q __cmdcap_wrapped; or source "$__cmdcap_src"'
    set -l inner 'exec "$__cmdcap_fish_bin" $__cmdcap_login -C '"'$init'"
    set -l started (date +%s)
    if script --version 2>/dev/null | string match -q '*util-linux*'
        # util-linux: -f flush every write, -a append (rotation relies on
        # append mode), -q no banner. -c runs the string with $SHELL.
        env __cmdcap_fish_bin=$fish_bin __cmdcap_login=$login \
            __cmdcap_src=$__cmdcap_fish CMDCAP_LOG=$log \
            __CMDCAP_WRAPPER=$fish_pid __CMDCAP_DEPTH=(math $depth + 1) \
            script -q -f -a -c $inner $log
    else
        # BSD / macOS: -t 0 flushes every write; the command is argv.
        env __cmdcap_src=$__cmdcap_fish CMDCAP_LOG=$log \
            __CMDCAP_WRAPPER=$fish_pid __CMDCAP_DEPTH=(math $depth + 1) \
            script -q -a -t 0 $log $fish_bin $login -C $init
    end
    set -l st $status

    # If `script` couldn't start at all, stay in this shell rather than
    # closing the terminal on the user.
    if test $st -ne 0; and test (math (date +%s) - $started) -lt 3
        echo "cmdcap: couldn't start the capture session (script exited $st); continuing without capture." >&2
        command rm -f $log
        return 0
    end
    # The session is over: end this shell too. (`exit` won't do it here -
    # in a sourced file, which config.fish is, it only stops the file.)
    exec sh -c "exit $st"
end

# ---------------------------------------------------------------------------
# Inside `script`: mark where each command starts and ends.
# ---------------------------------------------------------------------------
set -gu CMDCAP_LOG $CMDCAP_LOG  # keep it, but don't pass it on to children
set -e __cmdcap_src __cmdcap_fish_bin __cmdcap_login

set -q __cmdcap_id; or set -g __cmdcap_id 0
set -g __cmdcap_open 0

# Same markers as cmdcap.sh: an OSC "set title" sequence the terminal
# swallows. See docs/DESIGN.md.
function __cmdcap_mark
    printf '\e]0;%s\a' $argv[1]
end

function __cmdcap_preexec --on-event fish_preexec
    set -l cmd (string trim -- $argv[1] | string collect)
    test -n "$cmd"; or return
    string match -qr '^cmdcap(\s|$)' -- $cmd; and return

    set -g __cmdcap_id (math $__cmdcap_id + 1)
    set -g __cmdcap_open 1
    # escape \ and newlines, drop ESC/BEL (see _cmdcap_encode in cmdcap.sh)
    set -l enc (string replace -a -- '\\' '\\\\' $cmd | string collect)
    set enc (string replace -a -- \n '\n' $enc)
    set enc (string replace -a -- \e '' $enc)
    set enc (string replace -a -- \a '' $enc)
    __cmdcap_mark "CMDCAP_START;$__cmdcap_id;$enc"
end

function __cmdcap_postexec --on-event fish_postexec
    set -l st $status
    test "$__cmdcap_open" = 1; or return
    set -g __cmdcap_open 0
    __cmdcap_mark "CMDCAP_END;$__cmdcap_id;$st"

    set -l lines (command wc -l < $CMDCAP_LOG 2>/dev/null)
    if test -n "$lines"; and test "$lines" -gt "$CMDCAP_MAX_LINES"
        __cmdcap_run rotate
    end
end

function cmdcap --description 'copy a recent command and its output to the clipboard'
    __cmdcap_run $argv
end

__cmdcap_run prune
