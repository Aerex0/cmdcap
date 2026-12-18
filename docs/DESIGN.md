# cmdcap — design notes

## Goal
A shell add-on for plain bash/zsh terminals (no tmux, no iTerm2/Kitty/Warp)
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
1. Works in both bash and zsh, auto-detected at source time.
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

- **Command text**: captured via bash's `DEBUG` trap (fires with
  `$BASH_COMMAND` before each command) or zsh's `preexec` hook.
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
- `~/.cache/cmdcap/session.log` — the rolling log (commands + output +
  markers).
- `cmdcap.sh` — the one file you source; sets everything up (idempotent,
  safe to source more than once).

## Known limitations (flagged deliberately, not hidden)
- **Full-screen / TUI programs** (`vim`, `less`, `htop`, `top`, interactive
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
- Commands containing literal newlines or the literal marker substrings
  could confuse the slicer (very unlikely in practice).
- ANSI color codes end up in the captured output verbatim — fine for
  pasting into most AI chat boxes, but worth stripping with `sed` in a
  future version if it's noisy.
- Only covers interactive shells that source `cmdcap.sh`; doesn't capture
  commands run inside non-interactive scripts, or a nested shell unless it
  also sources the file (safe to source multiple times — guarded by env
  var checks).

## Testing performed
All of the following were verified against a real pty-driven interactive
bash session (not just unit-style calls), since the bugs above only
surfaced under genuine terminal timing:
- Basic capture + `cmdcap` / `cmdcap 2` / `cmdcap 3` returning the correct
  command and output.
- `cmdcap list` and `cmdcap help`.
- Unknown-subcommand error path.
- The output-ordering race described above — reproduced, fixed, and
  re-verified clean across 5 repeated runs.
- The `mv`-based rotation bug described above — reproduced, fixed, and
  re-verified across 12 rotations.
- Log rotation keeping exactly the last `CMDCAP_MAX_BLOCKS` commands.

Not yet tested: zsh (no zsh available in the dev sandbox used to build
this); macOS clipboard path (`pbcopy`); WSL path (`clip.exe`). These should
work from code inspection (same hook points via `add-zsh-hook`, same
`command -v` detection pattern) but haven't been run end-to-end.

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
