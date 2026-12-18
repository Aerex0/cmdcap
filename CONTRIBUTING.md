# Contributing to cmdcap

Thanks for considering it. This is a small, single-file shell tool, so the
bar for contributing is low — but a couple of things matter because of what
this project got wrong early on (see `docs/DESIGN.md`):

## Please test against a real interactive shell, not just a one-off call

Two real bugs in this project (an output-ordering race, and a rotation bug
that silently stopped logging) only showed up when the hooks ran under a
genuine interactive shell loop — manually calling the internal `_cmdcap_*`
functions in a script, or running commands non-interactively, hid both of
them completely. If you're changing the hook mechanism, rotation, or marker
format, test it by driving a real pty, not just by calling the functions
directly. `tests/run_tests.py` does exactly that — run it before sending a
PR, and add a test there for whatever you fixed:

```bash
python3 tests/run_tests.py
```

## Scope

- bash, zsh and fish are all supported and should stay that way; a change
  that only works in some needs a documented reason or a fallback.
- `cmdcap.sh` holds the log parsing and clipboard code; `cmdcap.fish` calls
  into it rather than duplicating it. Avoid adding a required dependency
  unless there's truly no portable way around it.

## Reporting issues

Please include:
- The output of `cmdcap doctor`
- Shell (`bash`/`zsh`/`fish`) and version
- Terminal emulator
- OS
- What `cmdcap list 20` shows, if the issue is about which command/output
  got captured

## Pull requests

- Keep changes focused; update `docs/DESIGN.md` if you change the capture
  mechanism, marker format, or rotation strategy — that file is meant to
  explain *why* things are built the way they are, not just restate the
  code.
- Update `README.md`'s usage table if you add or change a subcommand.
