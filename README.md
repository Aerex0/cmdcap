# cmdcap

Copy your last terminal command *and its output* to the clipboard with one
word — so you stop manually selecting, copying, and re-pasting terminal
output into AI chats, bug reports, or Slack messages.

```
$ npm test
...
3 tests failed
$ cmdcap
cmdcap: copied command #1 ("npm test") and its output to clipboard.
```

Paste that straight into whatever you're working in.

## Why

Terminal emulators like iTerm2, Kitty, and Warp have some version of this
built in. Plain bash, zsh or fish in an ordinary terminal doesn't, and history tools
like [atuin](https://github.com/atuinsh/atuin) only store the command, not
its output. `cmdcap` fills that specific gap: a small shell hook, no new
terminal required.

## Install

```bash
git clone https://github.com/Aerex0/cmdcap.git ~/.cmdcap
~/.cmdcap/install.sh
```

Then open a new terminal.

The installer works out your setup rather than assuming one:

- It sets up your **login shell** (read from the system, not `$SHELL`),
  plus any other of bash / zsh / fish you already have a config file for.
- It writes to the right file: `~/.bashrc` (`~/.bash_profile` on macOS),
  `$ZDOTDIR/.zshrc`, or `~/.config/fish/config.fish`.
- It checks for what's missing (a clipboard tool for your Wayland/X
  session, `script` for fish) and prints the install command for your
  package manager.
- Running it again is harmless; `--shell fish` limits it to one shell;
  `--uninstall` removes it everywhere.

To do it by hand instead, add one line to your shell's config:

```bash
source ~/.cmdcap/cmdcap.sh      # bash: ~/.bashrc, zsh: ~/.zshrc
source ~/.cmdcap/cmdcap.fish    # fish: top of ~/.config/fish/config.fish
```

### Clipboard

cmdcap picks whichever of these works on your machine, in order:

| Situation | Used |
|-----------|------|
| `CMDCAP_CLIPBOARD` set | that command (gets the text on stdin) |
| Wayland session | `wl-copy` (package `wl-clipboard`) |
| X11 session | `xclip` or `xsel` |
| macOS (not over SSH) | `pbcopy` |
| WSL | `clip.exe` |
| Termux | `termux-clipboard-set` |
| inside tmux | the tmux buffer, passed on to your terminal's clipboard |
| anything else, e.g. over SSH | OSC 52: asks your terminal to set its clipboard (kitty, WezTerm, Alacritty, foot, iTerm2, Windows Terminal, ...) |

If none of them works, the text is printed so it isn't lost.
`cmdcap doctor` shows what was picked and why.

## Usage

| Command             | Result                                         |
|----------------------|-------------------------------------------------|
| `cmdcap`             | Copy the most recent command + its output       |
| `cmdcap 2`           | Copy the 2nd most recent command + its output   |
| `cmdcap list`        | List the last 10 captured commands              |
| `cmdcap list 20`     | List the last 20 captured commands              |
| `cmdcap doctor`      | Show the detected shell, log and clipboard      |
| `cmdcap help`        | Show usage                                      |

The numbers in `cmdcap list` are the ones you pass to `cmdcap N` (1 is the
newest), and commands that failed show their exit code:

```
$ cmdcap list
  3  git status
  2  npm test  [exit 1]
  1  ls -la
$ cmdcap 2
cmdcap: copied command #2 ("npm test") and its output to clipboard.
```

Pipelines and `&&` chains count as one command, and color codes are
stripped from what gets copied.

## How it works

In short: your shell's preexec hook (in bash, `PS0` plus the `DEBUG` trap;
in fish, `fish_preexec`) records each command line, and the session's
output is copied into a small rolling log file (one per shell, at
`~/.cache/cmdcap/session-<pid>.log`, capped and auto-trimmed) while still
showing everything normally on screen. bash and zsh copy their output
with `tee`; fish can't redirect its own output, so the fish session runs
inside `script`, which records the terminal. `cmdcap` slices the right block out
of that log and pipes it to whichever clipboard tool it finds.

Full details, the bugs this ran into while being built (and how they were
caught and fixed), and the known limitations are written up in
[`docs/DESIGN.md`](docs/DESIGN.md).

## Known limitations

- In bash and zsh, full-screen/TUI programs (`vim`, `less`, `htop`,
  interactive `ssh`, password prompts) can render oddly while `cmdcap` is
  active — see `docs/DESIGN.md` for why, and the tradeoff behind it. fish
  doesn't have this problem, since its session runs in a real terminal.
- In bash and zsh, output goes through a pipe, so programs that check for
  a terminal (`ls`, `grep`, `git`, ...) usually turn their colors off, and
  some (Python, for one) buffer output until they finish.
- In fish, a new terminal starts two fish processes (one waits for the
  session inside `script` to end), so startup is a little slower.
- Only captures interactive shells that source `cmdcap.sh` — not
  non-interactive scripts.
- Tested end-to-end on Linux with bash 5.3, zsh and fish 4, alongside
  starship.
  The macOS (`pbcopy`) and WSL (`clip.exe`) clipboard paths, and bash older
  than 4.4, haven't been run yet — issues/PRs welcome.
- Load cmdcap *after* bash-preexec (atuin and others use it), so it can
  plug into bash-preexec's hooks.

## Configuration

Environment variables (set before sourcing `cmdcap.sh`):

| Variable              | Default                        | Meaning                         |
|------------------------|---------------------------------|----------------------------------|
| `CMDCAP_DIR`           | `~/.cache/cmdcap`               | Where the log files live         |
| `CMDCAP_MAX_BLOCKS`    | `20`                             | Commands kept after rotation     |
| `CMDCAP_MAX_LINES`     | `20000`                         | Log size (lines) that triggers rotation |
| `CMDCAP_KEEP_ANSI`     | `0`                              | Set to `1` to keep color codes in copied output |
| `CMDCAP_CLIPBOARD`     | (auto)                           | Command to copy with, e.g. `wl-copy -p` |
| `CMDCAP_DISABLE`       | (unset)                          | fish: set to `1` to start a shell without capture |

## Tests

```bash
python3 tests/run_tests.py          # bash, zsh and fish
python3 tests/run_tests.py bash     # just one
```

The tests start real interactive shells in a pseudo-terminal and check
what lands on a fake clipboard. To also test alongside bash-preexec, set
`CMDCAP_TEST_BASH_PREEXEC=/path/to/bash-preexec.sh`.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

[MIT](LICENSE)
