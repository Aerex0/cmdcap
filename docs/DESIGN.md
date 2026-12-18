# cmdcap — design notes

## Goal
A shell add-on for plain bash/zsh/fish terminals (no tmux, no iTerm2/Kitty/Warp)
that lets you run one command (`cmdcap`) after any terminal command and get
the command + its full stdout/stderr on the clipboard, ready to paste into
an AI chat. Keeps a short rolling history so older commands can be grabbed
too (`cmdcap 2`, `cmdcap 3`, ...).

## Why build this (survey of existing options)
- **iTerm2** (macOS): native "select output of last command" via Shell
  Integration — but macOS/iTerm2-only.
- **Kitty terminal**: `kitty @ get-text --extent last_cmd_output` — real
  built-in support, but Kitty-only.
- **Warp terminal**: block-based UI with AI-native copy — Warp-only.
- **Atuin**: excellent history search/sync, but stores commands only, not
  their output.
- **sgpt / mods**: require manually piping each command's output
  (`cmd | sgpt ...`) — not automatic capture.
- **tmux capture-pane**: works, but only if already running inside tmux.

None of these fit "plain bash/zsh terminal, no extra terminal emulator,
automatic capture." Hence this small custom shell hook.

## Requirements
1. Works in bash, zsh and fish.
2. Auto-detects the right clipboard tool: `wl-copy` (Wayland), `xclip` /
   `xsel` (X11), falls back to `pbcopy` (macOS) / `clip.exe` (WSL), and
   prints to stdout with a warning if nothing is found.
3. Keeps a rolling history of recent command blocks (not just the last
   one), so `cmdcap 2`, `cmdcap 3`, etc. reach earlier commands.
4. Single public entrypoint: `cmdcap` / `cmdcap N` / `cmdcap list [N]` /
   `cmdcap help`.
5. Low setup friction: one line added to `~/.bashrc` or `~/.zshrc`.
6. Self-trims so the log file doesn't grow unbounded.

## Naming
The command is `cmdcap`, not the shorter `cc`. `cc` is the traditional name
of the C compiler on virtually every Unix-like system; shadowing it with a
shell function is exactly the kind of surprise a published tool shouldn't
ship with, so `cmdcap` doubles as both the project name and the only shell
function it defines (helper functions are prefixed `_cmdcap_` and are not
meant to be called directly).

## Design

### Capture mechanism
Two things are needed per command: the command text, and its output.

- **Command text**: zsh's `preexec` hook hands over the whole command line.
  bash has no real preexec, so it's built from two pieces — see "bash:
  one capture per command line" below.
- **Output**: the whole session's stdout+stderr is duplicated to a log file
  with `exec > >(tee -a "$CMDCAP_LOG") 2>&1` once, at shell startup — this
  keeps everything appearing normally in the terminal *and* appends a copy
  to the log file.
- **Boundaries**: before each command runs, a start marker is written
  (`CMDCAP_START;<id>;<command text>`); after it finishes (via bash's
  `PROMPT_COMMAND` or zsh's `precmd`, both of which fire right after the
  command returns, so `$?` is still the command's real exit code), an end
  marker is written (`CMDCAP_END;<id>;<exit code>`).

### Why markers go through the *same* channel as real output
An earlier version of this script wrote markers through a separate file
descriptor, opened directly on the log file, bypassing the `tee`'d stdout
entirely — the appeal being that they'd never show up on screen. Testing
this against a real pty surfaced a genuine race: `tee` reads asynchronously
from a process-substitution pipe, so by the time the (synchronous)
side-channel write for the end-of-command marker happened, `tee` had
sometimes not yet flushed the command's own output into the log file. The
result: the end marker could land *before* the output it was supposed to
close out, and `cmdcap` would silently copy the wrong (often empty) slice.
This was caught and reproduced reliably in testing before it shipped.

The fix: write markers through the exact same redirected stdout as every
other command, guaranteeing the order on disk matches the order things
actually happened (one writer, one pipe, strict ordering). The remaining
problem — markers would then print as visible clutter — is handled by
wrapping each marker in an OSC "set window title" escape sequence
(`ESC ] 0 ; ... BEL`). Terminals overwhelmingly treat an OSC payload they
don't specifically recognize as a title-set and don't render it into the
scrollback, so in practice the markers are near-invisible, at the cost of
an occasional title-bar flicker. This isn't a universal guarantee across
every terminal emulator — it's a pragmatic tradeoff, not a protocol.

Markers don't end with a newline. An earlier version printed one, which
put a visible blank line before and after every command's output. Since
a marker can now sit in the middle of a line (e.g. right after output
that didn't end in a newline, like `printf foo`), the log is parsed with a
small awk program that scans for markers anywhere in a line and treats
everything between a START and its matching END as the output, byte for
byte. It only recognizes markers with their `ESC ] 0 ;` prefix, so output
that merely contains the text `CMDCAP_START;` (`cat cmdcap.sh`, say) isn't
mistaken for one. The command text inside a START marker has backslashes
and newlines escaped (and ESC/BEL dropped) so multi-line commands survive.

### bash: one capture per command line
bash's `DEBUG` trap fires before every *simple command*, not once per
line you type. The first version used it directly with `$BASH_COMMAND`,
which meant `npm test && echo done` was recorded as two separate commands
(and `cmdcap` copied only `echo done`), pipelines got split, and every
other function in `PROMPT_COMMAND` (direnv, prompt themes) was recorded as
a "command" too — so `cmdcap` often copied a prompt hook.

Now:
- `PS0` (bash 4.4+), which bash expands exactly once after you press Enter
  and before the line runs, sets a flag. It does that with no command
  substitution, using an array-subscript side effect:
  `${_cmdcap_ps0[_cmdcap_armed=1]-}` expands to nothing but evaluates the
  assignment. Empty lines don't expand `PS0`, so they don't arm it.
- The `DEBUG` trap only acts on the first command after the flag is set,
  and clears it. `PROMPT_COMMAND` runs later, unarmed, so its hooks are
  never recorded.
- The text comes from `history 1`, which holds the whole line as typed.
  If the history number didn't move (`HISTCONTROL=ignorespace`, history
  turned off), it falls back to `$BASH_COMMAND`.
- Before bash 4.4 there's no `PS0`; the flag is set at the end of
  cmdcap's prompt hook instead, which is less exact (hooks after it in
  `PROMPT_COMMAND` can still get recorded).

Sharing the `DEBUG` trap: if bash-preexec is loaded (atuin, among others,
uses it), cmdcap adds itself to bash-preexec's `preexec_functions` /
`precmd_functions` instead of touching the trap. Otherwise an existing
`DEBUG` trap is kept and run after cmdcap's. One quirk: in a sourced file,
bash hides the current `DEBUG` trap (`trap -p DEBUG` prints nothing), so
cmdcap can't read it while `.bashrc` is sourcing it. The trap is
installed instead by a one-time step at the start of `PROMPT_COMMAND`
(which runs at the top level, where the trap is visible); that step then
removes itself.

### One log per shell
Each shell writes its own `session-<pid>.log`. With one shared log, two
open terminals interleaved their output in the same file, both counted
commands from 1, and `cmdcap` in one could copy the other's command. Logs
of shells that have exited are cleaned up when a new shell starts.

The "tee is already set up" flag is a plain, unexported shell variable.
It used to be an exported environment variable, which leaked into
everything started from a cmdcap shell — a tmux server, an IDE's terminal,
a new terminal window — and those shells then skipped capture entirely.

### fish: recording through `script`
fish can't do `exec > >(tee ...)`: it has no way to redirect its own
output for the rest of the session. So `cmdcap.fish` does what DESIGN
used to list as a "v2": when sourced in a fresh interactive fish, it runs
a new fish inside `script(1)` (`script -q -f -a -c ...` on util-linux,
`script -q -a -t 0 ...` on BSD/macOS). `script` records everything the
terminal is sent into the log. When that session ends, the outer fish
ends too (via `exec` — `exit` in a sourced file only stops the file). If
`script` fails to start, the outer fish stays usable and says so.

Markers are the same OSC sequences, printed from `fish_preexec` and
`fish_postexec`; `cmdcap` and rotation call `cmdcap.sh` as a program
(`bash cmdcap.sh list` etc., with `CMDCAP_LOG` set) so the parser and
clipboard code exist once. Because the log is a recording of a terminal,
the parser drops the CR before each newline, strips the extra escape
codes fish writes (OSC ending in `ESC \`, DCS, keypad modes), and for
lines with carriage returns keeps what a terminal would end up showing.

Knowing whether a fish is the one inside `script` turned out to be the
tricky part. The first version passed `--init-command 'set -g
__cmdcap_wrapped 1'` to the inner fish — but fish runs `--init-command`
*after* `config.fish`, so the inner fish loaded cmdcap from its config,
didn't see the flag yet, and started another `script` inside itself,
endlessly. (It was caught by a test that loads cmdcap from `config.fish`;
sourcing it by hand at a prompt hid the problem.) Now the outer fish
exports its own pid, and the inner fish only counts as wrapped if that pid
is its grandparent (fish → script → outer fish); the variable is then
dropped so it isn't inherited. A depth counter refuses to nest more than
four sessions as a backstop.

Upside: commands in fish run on a real terminal, so the TUI and color
problems of the `tee` approach don't apply there.

### Picking a clipboard
The first version took the first tool on `PATH`, so e.g. `xclip` was used
with no X display and failed. Now each tool is used only where it can
work: `wl-copy` with `WAYLAND_DISPLAY`, `xclip`/`xsel` with `DISPLAY`,
`pbcopy` unless in an SSH session (it would fill the remote Mac's
clipboard), then `clip.exe`, Termux, tmux's buffer (`load-buffer -w`
forwards to the outer terminal), and finally OSC 52 — an escape sequence
written to `/dev/tty` that asks the terminal emulator to set its own
clipboard, which is what makes SSH sessions work. `CMDCAP_CLIPBOARD`
overrides all of it. If the chosen method fails, the text is printed so
it's not lost, and `cmdcap doctor` shows what was detected.

### Rolling history / rotation
Every `precmd`/`PROMPT_COMMAND` tick checks the log's line count; once it
exceeds a threshold, it rotates by **truncating and rewriting the same
inode** — reading the tail of the file into a temp file, then `cat`-ing
that back over the original path. Rotating via `mv` (write to a temp file,
then rename it over the log) was tried first and is actually wrong here:
`tee`'s file descriptor is opened once at shell startup and stays open for
the life of the shell, so swapping in a new inode via `mv`/`rename()`
silently orphans that descriptor onto the old (now-unlinked) file — every
write after the first rotation vanishes into a file nothing points to
anymore. This was also caught in testing (rotation worked once, then
silently stopped capturing anything). Truncating the existing inode avoids
the problem because `tee`'s already-open, append-mode descriptor just
continues writing at the new, smaller end-of-file.

### File layout
- `~/.cache/cmdcap/session-<pid>.log` — one rolling log per shell
  (commands + output + markers).
- `cmdcap.sh` — the file bash/zsh source; sets everything up (idempotent,
  safe to source more than once). Also runnable as a program, which is
  how fish uses it.
- `cmdcap.fish` — the file fish sources.
- `install.sh` — finds the login shell (via `getent`/`dscl`, since `$SHELL`
  is often inherited from somewhere else) and any other shells with a
  config file, adds the line, and checks dependencies.

## Known limitations (flagged deliberately, not hidden)
- **Full-screen / TUI programs** (bash/zsh only) (`vim`, `less`, `htop`, `top`, interactive
  `ssh` sessions, password prompts that expect a real TTY) can behave oddly
  or render garbled, because `tee` turns the output stream into a pipe
  instead of a real TTY. This is a well-known tradeoff of the
  `exec > >(tee ...)` technique. A more robust (but much heavier) fix would
  re-exec the whole shell under `script`/a pty wrapper instead — noted here
  as a possible v2, not attempted in v1 because it requires replacing the
  shell process at rc-file load time, which is far more invasive to install.
- OSC-wrapped markers are near-invisible on most terminals but not
  guaranteed invisible on every one; an occasional stray blip or title-bar
  flicker is possible.
- Since stdout is a pipe, programs that check `isatty` usually turn off
  color, and some buffer their output until they exit.
- In zsh the prompt is drawn straight to the terminal rather than through
  `tee`, so very occasionally a command's last output could appear after
  the next prompt.
- ANSI color codes are stripped from copied output by default
  (`CMDCAP_KEEP_ANSI=1` keeps them). Carriage-return-based progress bars
  still come through as raw frames.
- Only covers interactive shells that source `cmdcap.sh`; doesn't capture
  commands run inside non-interactive scripts, or a nested shell unless it
  also sources the file (safe to source multiple times — guarded by env
  var checks).

## Testing
`tests/run_tests.py` drives real interactive bash and zsh sessions through
a pty (no rc files, a fake `xclip` on `PATH`) and checks what lands on the
"clipboard". It covers: basic and older-command capture; pipelines, `&&`
chains and compound commands as one capture; output without a trailing
newline; commands with no output; marker-like text in output; ANSI
stripping; `cmdcap list` numbering; asking for more commands than exist;
empty lines and `cmdcap` itself not being recorded; no blank lines on
screen; two shells not mixing; the tee flag not being exported; rotation;
other `PROMPT_COMMAND` entries; an existing `DEBUG` trap being kept;
`HISTCONTROL=ignorespace`; sourcing twice; `set -u`; starship loaded
before or after cmdcap; the clipboard override, OSC 52 fallback and
print-if-all-else-fails; `cmdcap doctor`; and for fish, loading from
`config.fish`, commands getting a real terminal, the wrapper variable not
leaking, `exit` closing the session, and surviving a broken `script`. bash-preexec tests run when
`CMDCAP_TEST_BASH_PREEXEC` points at a copy of it.

Run on Linux with bash 5.3, zsh and fish 4, and with awk in strict POSIX mode
(`gawk --posix`) as a stand-in for non-GNU awks. Not yet run: macOS
(`pbcopy`, BSD awk), WSL (`clip.exe`), and bash older than 4.4.

## Installation
Add one line to `~/.bashrc` (or `~/.zshrc`):
```
source /path/to/cmdcap.sh
```
Then open a new terminal (or `source` the rc file manually).

## Usage
- `cmdcap` — copy the last command + its output to the clipboard.
- `cmdcap 2` — copy the 2nd-most-recent command + output.
- `cmdcap list [N]` — list recent captured commands (default 10).
- `cmdcap help` — usage.
