#!/usr/bin/env python3
"""Drive real interactive shells through a pty and check what cmdcap copies.

Usage: python3 tests/run_tests.py [bash] [zsh]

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
OSC_RE = re.compile(rb"\x1b\][^\x07]*\x07")
CSI_RE = re.compile(rb"\x1b\[[0-9;?]*[A-Za-z]")
PROMPT_SP_RE = re.compile(rb"%? *\r \r")  # zsh's "missing newline" marker


class Shell:
    def __init__(self, shell, tmp, rc="", env=None):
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
        }
        e.update(env or {})
        argv = {
            "bash": ["bash", "--norc", "--noprofile", "-i"],
            "zsh": ["zsh", "-f", "-i"],
        }[shell]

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
        self.run("source '%s/cmdcap.sh'" % ROOT)

    def _read(self, timeout):
        r, _, _ = select.select([self.fd], [], [], timeout)
        if r:
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                return False
            self.buf += data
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
        os.write(self.fd, line.encode() + b"\n")
        self.wait_prompts(before + 1)
        out = self.buf[start:]
        out = out[: out.rfind(PROMPT)]
        out = OSC_RE.sub(b"", out)
        out = CSI_RE.sub(b"", out)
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
    s.run("for i in 1 2; do echo $i; done")
    eq(s.copy()[0], "$ for i in 1 2; do echo $i; done\n1\n2\n")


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
    eq(s.run("env | grep -ci tee_active").strip(), "0")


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
    if "other_hook" in s.run("cmdcap list"):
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


def main():
    shells = sys.argv[1:] or ["bash", "zsh"]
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

            def new(rc="", env=None):
                s = Shell(sh, tmp, rc=rc, env=env)
                shells_open.append(s)
                return s

            try:
                fn(new)
                print("ok    %s %s" % (sh, name))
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
