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
built in. Plain bash/zsh in an ordinary terminal doesn't, and history tools
like [atuin](https://github.com/atuinsh/atuin) only store the command, not
its output. `cmdcap` fills that specific gap: a small shell hook, no new
terminal required.

## Install

```bash
git clone https://github.com/<you>/cmdcap.git ~/.cmdcap
echo 'source ~/.cmdcap/cmdcap.sh' >> ~/.bashrc   # or ~/.zshrc
```

Or run the installer, which does the same thing and avoids adding the line
twice:

```bash
./install.sh
```

Then open a new terminal (or `source ~/.bashrc`).

**Requires** one clipboard tool on your system: `xclip`, `xsel`, or
`wl-clipboard` on Linux (most distros have one preinstalled or a one-line
install, e.g. `sudo apt install xclip`); `pbcopy` ships with macOS;
`clip.exe` is available by default under WSL.

## Usage

| Command             | Result                                         |
|----------------------|-------------------------------------------------|
| `cmdcap`             | Copy the most recent command + its output       |
| `cmdcap 2`           | Copy the 2nd most recent command + its output   |
| `cmdcap list`        | List the last 10 captured commands              |
| `cmdcap list 20`     | List the last 20 captured commands              |
| `cmdcap help`        | Show usage                                      |

## How it works

In short: your shell's debug/preexec hooks record each command's text, and
`tee` duplicates your session's output into a small rolling log file (kept
at `~/.cache/cmdcap/session.log`, capped and auto-trimmed) while still
showing everything normally on screen. `cmdcap` slices the right block out
of that log and pipes it to whichever clipboard tool it finds.

Full details, the two real bugs this ran into while being built (and how
they were caught and fixed), and the known limitations are written up in
[`docs/DESIGN.md`](docs/DESIGN.md).

## Known limitations

- Full-screen/TUI programs (`vim`, `less`, `htop`, interactive `ssh`,
  password prompts) can render oddly while `cmdcap` is active — see
  `docs/DESIGN.md` for why, and the tradeoff behind it.
- Only captures interactive shells that source `cmdcap.sh` — not
  non-interactive scripts.
- Tested end-to-end on bash; the zsh hook path uses the same mechanism
  (`add-zsh-hook`) but hasn't been run end-to-end yet — issues/PRs welcome.

## Configuration

Environment variables (set before sourcing `cmdcap.sh`):

| Variable              | Default                        | Meaning                         |
|------------------------|---------------------------------|----------------------------------|
| `CMDCAP_DIR`           | `~/.cache/cmdcap`               | Where the log file lives         |
| `CMDCAP_MAX_BLOCKS`    | `20`                             | Commands kept after rotation     |
| `CMDCAP_MAX_LINES`     | `20000`                         | Log size (lines) that triggers rotation |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

[MIT](LICENSE)
