#!/usr/bin/env python3
"""Drive real interactive shells through a pty and check what cmdcap copies.

Usage: python3 tests/run_tests.py [bash] [zsh] [fish]

Each test spawns a fresh interactive shell (no rc files) in a pty, sources
cmdcap.sh, types commands at it, and checks what ends up on the "clipboard"
(a fake xclip on PATH that writes to a file).
"""
import os
import pty
import re
import select
import shutil
import sys
import tempfile
import time
import traceback

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROMPT = b"@@READY@@ "
OSC_RE = re.compile(rb"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
CSI_RE = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
ESC_RE = re.compile(rb"\x1b[=>78]")
# zsh's and fish's "missing newline" markers
PROMPT_SP_RE = re.compile(rb"(?:%|\xe2\x8f\x8e)? *\r(?:\xe2\x8f\x8e)? \r")


class Shell:
    def __init__(self, shell, tmp, rc="", env=None, after="", from_config=False):
        self.shell = shell
        self.tmp = tmp
        self.clip = os.path.join(tmp, "clip")
        bindir = os.path.join(tmp, "bin")
        os.makedirs(bindir, exist_ok=True)
        fake = os.path.join(bindir, "xclip")
        with open(fake, "w") as f:
            f.write('#!/bin/sh\ncat > "$CLIP_OUT"\n')
        os.chmod(fake, 0o755)

        e = {
            "PATH": bindir + ":" + os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": tmp,
            "TERM": "xterm",
            "LANG": "C.UTF-8",
            "CLIP_OUT": self.clip,
            "CMDCAP_DIR": os.path.join(tmp, "cache"),
            "PS1": PROMPT.decode(),
            "DISPLAY": ":0",
        }
        e.update(env or {})
        e = {k: v for k, v in e.items() if v is not None}
        argv = {
            "bash": ["bash", "--norc", "--noprofile", "-i"],
            "zsh": ["zsh", "-f", "-i"],
            "fish": ["fish", "-i"],
        }[shell]
        if shell == "fish":
            cfg = os.path.join(tmp, "config", "fish")
            os.makedirs(cfg, exist_ok=True)
            with open(os.path.join(cfg, "config.fish"), "w") as f:
                f.write("function fish_prompt; echo -n '%s'; end\n"
                        "function fish_greeting; end\n" % PROMPT.decode())
                if from_config:
                    f.write("source '%s/cmdcap.fish'\n" % ROOT)
            e["XDG_CONFIG_HOME"] = os.path.join(tmp, "config")

        pid, fd = pty.fork()
        if pid == 0:
            os.execvpe(argv[0], argv, e)
        self.pid, self.fd = pid, fd
        self.buf = b""
        self.wait_prompts(1)
        if shell == "zsh":
            # zsh -f ignores PS1 from the environment.
            self.run("PS1='@@READY''@@ '")
        for line in rc.splitlines():
            if line.strip():
                self.run(line)
        if not from_config:
            self.run("source '%s/cmdcap.%s'" % (ROOT, "fish" if shell == "fish" else "sh"))
        for line in after.splitlines():
            if line.strip():
                self.run(line)

    def _read(self, timeout):
        r, _, _ = select.select([self.fd], [], [], timeout)
        if r:
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                return False
            self.buf += data
            # fish asks the terminal to identify itself and waits for the
            # answer; play terminal.
            for _ in range(data.count(b"\x1b[0c") + data.count(b"\x1b[c")):
                os.write(self.fd, b"\x1b[?62;22c")
            return bool(data)
        return False

    def wait_prompts(self, count, timeout=5):
        end = time.time() + timeout
        while self.buf.count(PROMPT) < count:
            if time.time() > end:
                raise AssertionError(
                    "timed out waiting for prompt; screen so far:\n%r" % self.buf[-2000:]
                )
            self._read(0.1)

    def run(self, line):
        """Type a line, wait for the next prompt, return what was printed."""
        before = self.buf.count(PROMPT)
        start = len(self.buf)
        data = line.encode()
        if self.shell == "fish" and data:
            # paste it, so fish doesn't auto-close quotes and brackets
            data = b"\x1b[200~" + data + b"\x1b[201~"
        os.write(self.fd, data + b"\r")
        self.wait_prompts(before + 1)
        out = self.buf[start:]
        out = out[: out.rfind(PROMPT)]
        out = OSC_RE.sub(b"", out)
        out = CSI_RE.sub(b"", out)
        out = ESC_RE.sub(b"", out)
        out = PROMPT_SP_RE.sub(b"", out)
        out = out.replace(b"\r", b"")
        # drop the echoed input line
        nl = out.find(b"\n")
        out = out[nl + 1:] if nl != -1 else b""
        return out.decode(errors="replace")

    def copy(self, arg=""):
        """Run cmdcap [arg]; return (clipboard text or None, screen output)."""
        time.sleep(0.2)  # let tee catch up (zsh draws its prompt directly)
        if os.path.exists(self.clip):
            os.remove(self.clip)
        out = self.run(("cmdcap " + arg).strip())
        if not os.path.exists(self.clip):
            return None, out
        with open(self.clip) as f:
            return f.read(), out

    def close(self):
        try:
            os.write(self.fd, b"exit\n")
            time.sleep(0.1)
        except OSError:
            pass
        try:
            os.kill(self.pid, 9)
        except OSError:
            pass
        try:
            os.waitpid(self.pid, 0)
        except OSError:
            pass
        os.close(self.fd)


# ---------------------------------------------------------------------------
# tests: each takes a factory `new(rc="", env=None)` returning a Shell
# ---------------------------------------------------------------------------

def eq(got, want):
    if got != want:
        raise AssertionError("got  %r\nwant %r" % (got, want))


def test_basic(new):
    s = new()
    s.run("echo hello")
    eq(s.copy()[0], "$ echo hello\nhello\n")


def test_older_command(new):
    s = new()
    s.run("echo one")
    s.run("echo two")
    s.run("echo three")
    eq(s.copy("3")[0], "$ echo one\none\n")
    eq(s.copy("2")[0], "$ echo two\ntwo\n")


def test_pipeline_is_one_command(new):
    s = new()
    s.run("printf 'a\\nb\\n' | grep b")
    eq(s.copy()[0], "$ printf 'a\\nb\\n' | grep b\nb\n")


def test_and_list_is_one_command(new):
    s = new()
    s.run("echo one && echo two")
    eq(s.copy()[0], "$ echo one && echo two\none\ntwo\n")


def test_compound_command(new):
    s = new()
    if new.shell == "fish":
        cmd = "for i in 1 2; echo $i; end"
    else:
        cmd = "for i in 1 2; do echo $i; done"
    s.run(cmd)
    eq(s.copy()[0], "$ %s\n1\n2\n" % cmd)


def test_output_without_trailing_newline(new):
    s = new()
    s.run("printf foo")
    eq(s.copy()[0], "$ printf foo\nfoo\n")


def test_command_with_no_output(new):
    s = new()
    s.run("echo before")
    s.run("true")
    eq(s.copy()[0], "$ true\n")


def test_marker_text_in_output(new):
    s = new()
    s.run("echo 'CMDCAP_START;99;fake' 'CMDCAP_END;99;0'")
    eq(s.copy()[0], "$ echo 'CMDCAP_START;99;fake' 'CMDCAP_END;99;0'\n"
                    "CMDCAP_START;99;fake CMDCAP_END;99;0\n")


def test_ansi_stripped(new):
    s = new()
    s.run("printf '\\033[31mred\\033[0m\\n'")
    eq(s.copy()[0], "$ printf '\\033[31mred\\033[0m\\n'\nred\n")


def test_list_numbers_match_cmdcap_n(new):
    s = new()
    for w in ("alpha", "beta", "gamma"):
        s.run("echo " + w)
    out = s.run("cmdcap list")
    lines = [l.strip() for l in out.strip().splitlines()]
    # the number shown next to a command must be the N you pass to `cmdcap N`
    nums = {}
    for l in lines:
        m = re.match(r"(\d+)[:\s]+(.*)", l)
        if m:
            nums[m.group(2).strip()] = m.group(1)
    eq(nums.get("echo gamma"), "1")
    eq(nums.get("echo alpha"), "3")


def test_too_few_commands_is_an_error(new):
    s = new()
    s.run("echo a")
    s.run("echo b")
    clip, out = s.copy("5")
    eq(clip, None)
    if "only" not in out:
        raise AssertionError("expected an error message, got %r" % out)


def test_cmdcap_not_captured(new):
    s = new()
    s.run("echo real")
    s.copy()
    eq(s.copy()[0], "$ echo real\nreal\n")


def test_empty_line_not_captured(new):
    s = new()
    s.run("echo real")
    s.run("")
    s.run("")
    eq(s.copy()[0], "$ echo real\nreal\n")
    if "_cmdcap" in s.run("cmdcap list"):
        raise AssertionError("internal function showed up in the list")


def test_no_blank_lines_on_screen(new):
    s = new()
    out = s.run("echo hi")
    eq(out, "hi\n")


def test_separate_shells_dont_mix(new):
    a = new()
    b = new()
    a.run("echo from-a")
    b.run("echo from-b")
    eq(a.copy()[0], "$ echo from-a\nfrom-a\n")
    eq(b.copy()[0], "$ echo from-b\nfrom-b\n")


def test_tee_flag_not_exported(new):
    s = new()
    eq(s.run("env | grep -ci 'tee_active\\|cmdcap_wrapped'").strip(), "0")


def test_rotation_keeps_capturing(new):
    s = new(env={"CMDCAP_MAX_LINES": "40", "CMDCAP_MAX_BLOCKS": "3"})
    for i in range(25):
        s.run("seq 5")
    s.run("echo final")
    eq(s.copy()[0], "$ echo final\nfinal\n")
    eq(s.copy("3")[0], "$ seq 5\n1\n2\n3\n4\n5\n")


def test_bash_other_prompt_command_entries(new):
    s = new(rc="other_hook() { :; }\nPROMPT_COMMAND=other_hook")
    s.run("PROMPT_COMMAND+='; other_hook'")
    s.run("echo real")
    eq(s.copy()[0], "$ echo real\nreal\n")
    listed = [l.split(None, 1)[-1] for l in s.run("cmdcap list").splitlines()]
    if "other_hook" in listed:
        raise AssertionError("PROMPT_COMMAND entry was captured as a command")
test_bash_other_prompt_command_entries.only = "bash"


def test_bash_existing_debug_trap_kept(new):
    s = new(rc="trap 'n=$((n+1))' DEBUG")
    s.run("n=0")
    s.run("echo x")
    out = s.run("echo n=$n")
    if out.strip() in ("n=0", "n="):
        raise AssertionError("existing DEBUG trap stopped running: %r" % out)
    eq(s.copy("2")[0], "$ echo x\nx\n")
test_bash_existing_debug_trap_kept.only = "bash"


def test_bash_ignorespace(new):
    s = new(rc="HISTCONTROL=ignorespace")
    s.run("echo first")
    s.run(" echo second")
    eq(s.copy()[0], "$ echo second\nsecond\n")
test_bash_ignorespace.only = "bash"


def test_sourcing_twice_is_harmless(new):
    s = new()
    s.run("source '%s/cmdcap.%s'" % (ROOT, "fish" if new.shell == "fish" else "sh"))
    s.run("echo once")
    eq(s.copy()[0], "$ echo once\nonce\n")
    eq(s.copy("2")[0] is None or "source" in s.copy("2")[0], True)


def test_nounset_shell(new):
    if new.shell == "fish":
        raise Skip("no set -u in fish")
    s = new(rc="set -u")
    out = s.run("echo ok")
    eq(out, "ok\n")
    eq(s.copy()[0], "$ echo ok\nok\n")


def test_bash_prompt_command_cleaned_up(new):
    s = new()
    s.run("true")
    eq(s.run("echo \"$PROMPT_COMMAND\""), "_cmdcap_precmd\n")
test_bash_prompt_command_cleaned_up.only = "bash"


def test_fish_commands_get_a_real_terminal(new):
    s = new()
    eq(s.run("test -t 1; and echo tty; or echo pipe"), "tty\n")
test_fish_commands_get_a_real_terminal.only = "fish"


def test_fish_loaded_from_config(new):
    s = new(from_config=True)
    s.run("echo hi | tr a-z A-Z")
    eq(s.copy()[0], "$ echo hi | tr a-z A-Z\nHI\n")
    os.write(s.fd, b"exit\r")
    end = time.time() + 5
    while time.time() < end:
        if os.waitpid(s.pid, os.WNOHANG)[0]:
            return
        s._read(0.1)
    raise AssertionError("shell still running after exit")
test_fish_loaded_from_config.only = "fish"


def test_fish_wrapper_var_not_inherited(new):
    s = new(from_config=True)
    eq(s.run("env | grep -c __CMDCAP_WRAPPER"), "0\n")
test_fish_wrapper_var_not_inherited.only = "fish"


def test_fish_survives_broken_script(new):
    bindir = os.path.join(new.tmp, "bin")
    os.makedirs(bindir, exist_ok=True)
    with open(os.path.join(bindir, "script"), "w") as f:
        f.write("#!/bin/sh\nexit 1\n")
    os.chmod(os.path.join(bindir, "script"), 0o755)
    s = new()
    if "couldn't start the capture session" not in s.buf.decode(errors="replace"):
        raise AssertionError("expected a warning")
    eq(s.run("echo still-here"), "still-here\n")
test_fish_survives_broken_script.only = "fish"


def test_fish_exit_closes_session(new):
    s = new()
    os.write(s.fd, b"exit\r")
    end = time.time() + 5
    while time.time() < end:
        pid, _ = os.waitpid(s.pid, os.WNOHANG)
        if pid:
            return
        s._read(0.1)
    raise AssertionError("outer shell still running after exit")
test_fish_exit_closes_session.only = "fish"


def test_custom_clipboard_command(new):
    s = new(env={"CMDCAP_CLIPBOARD": 'tr a-z A-Z > "$CLIP_OUT"'})
    s.run("echo hi")
    eq(s.copy()[0], "$ ECHO HI\nHI\n")


def test_osc52_when_no_clipboard_tool(new):
    import base64
    s = new(env={"DISPLAY": None, "SSH_CONNECTION": "1.2.3.4 5 6.7.8.9 22"})
    s.run("echo over-ssh")
    clip, out = s.copy()
    eq(clip, None)
    want = base64.b64encode(b"$ echo over-ssh\nover-ssh\n")
    if b"\x1b]52;c;" + want not in s.buf:
        raise AssertionError("no OSC 52 sequence with the right content")
    if "OSC 52" not in out:
        raise AssertionError("message should say how it was copied: %r" % out)


def test_prints_when_nothing_works(new):
    s = new(env={"CMDCAP_CLIPBOARD": "exit 1"})
    s.run("echo fallback")
    clip, out = s.copy()
    if "$ echo fallback" not in out or "printed it above" not in out:
        raise AssertionError("expected the text printed instead: %r" % out)


def test_doctor(new):
    s = new()
    out = s.run("cmdcap doctor")
    if "clipboard:  xclip" not in out or "log:" not in out:
        raise AssertionError(out)
    want = {"bash": "bash", "zsh": "zsh", "fish": "fish"}[new.shell]
    if "shell:      " + want not in out:
        raise AssertionError(out)


# --- optional: other tools that hook the same places -----------------------
# Set CMDCAP_TEST_BASH_PREEXEC=/path/to/bash-preexec.sh to run those tests.

def _check_hooked(s):
    s.run("printf 'a\\nb\\n' | grep b")
    s.run("echo done")
    eq(s.copy("2")[0], "$ printf 'a\\nb\\n' | grep b\nb\n")
    eq(s.copy()[0], "$ echo done\ndone\n")
    listed = [l.split(None, 1)[-1] for l in s.run("cmdcap list").splitlines()]
    eq(listed[-2:], ["printf 'a\\nb\\n' | grep b", "echo done"])
    for l in listed:
        if l.startswith(("starship", "__bp", "_cmdcap")):
            raise AssertionError("hook function captured as a command: %r" % l)


def _starship(new, first):
    if not shutil.which("starship"):
        raise Skip("starship not installed")
    cfg = os.path.join(tempfile.mkdtemp(prefix="cmdcap-starship-"), "starship.toml")
    with open(cfg, "w") as f:
        f.write('add_newline = false\nformat = "@@READY@@ "\n')
    init = 'eval "$(starship init bash --print-full-init)"'
    return new(rc=init if first else "", env={"STARSHIP_CONFIG": cfg}, after="" if first else init)


def test_bash_starship_before(new):
    _check_hooked(_starship(new, True))
test_bash_starship_before.only = "bash"


def test_bash_starship_after(new):
    _check_hooked(_starship(new, False))
test_bash_starship_after.only = "bash"


def _bash_preexec(new, first):
    path = os.environ.get("CMDCAP_TEST_BASH_PREEXEC")
    if not path:
        raise Skip("CMDCAP_TEST_BASH_PREEXEC not set")
    line = "source '%s'" % path
    return new(rc=line if first else "", after="" if first else line)


def test_bash_preexec_before(new):
    _check_hooked(_bash_preexec(new, True))
test_bash_preexec_before.only = "bash"


def test_bash_preexec_after(new):
    _check_hooked(_bash_preexec(new, False))
test_bash_preexec_after.only = "bash"


class Skip(Exception):
    pass


def main():
    shells = sys.argv[1:] or ["bash", "zsh", "fish"]
    tests = [(n, f) for n, f in globals().items() if n.startswith("test_")]
    failed = 0
    total = 0
    for sh in shells:
        if not shutil.which(sh):
            print("skip %s: not installed" % sh)
            continue
        for name, fn in tests:
            if getattr(fn, "only", sh) != sh:
                continue
            total += 1
            tmp = tempfile.mkdtemp(prefix="cmdcap-test-")
            shells_open = []

            def new(rc="", env=None, after="", from_config=False):
                s = Shell(sh, tmp, rc=rc, env=env, after=after, from_config=from_config)
                shells_open.append(s)
                return s
            new.shell = sh
            new.tmp = tmp

            try:
                fn(new)
                print("ok    %s %s" % (sh, name))
            except Skip as e:
                total -= 1
                print("skip  %s %s (%s)" % (sh, name, e))
            except Exception:
                failed += 1
                print("FAIL  %s %s" % (sh, name))
                print("      " + traceback.format_exc().strip().replace("\n", "\n      "))
            finally:
                for s in shells_open:
                    s.close()
                shutil.rmtree(tmp, ignore_errors=True)
    print("\n%d/%d passed" % (total - failed, total))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
