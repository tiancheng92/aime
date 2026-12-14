"""Run the optional Bash integration with a mock helper in an isolated PTY."""

import os
import pty
import select
import shutil
import signal
import socket
import tempfile
import time
from pathlib import Path


BASH = os.environ.get("BASH_BIN", "/bin/bash")
SCRIPT = Path(__file__).resolve().parents[1] / "Resources/aime-focus.bash"
SOCKET = "Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/focus.sock"
START, STOP = b"\x1b[?1004h", b"\x1b[?1004l"
IN, OUT = b"\x1b[I", b"\x1b[O"
SOURCE = b'source "$HOME/Test App/Resources/aime-focus.bash"'
PROMPT = b"\x1b]0;pre-"


class Shell:
    def __init__(self, home):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(home)
            os.execve(BASH, [BASH, "--noprofile", "--norc", "-i"], {
                "HOME": str(home), "LANG": "en_US.UTF-8", "PATH": "/bin:/usr/bin",
                "TERM": "xterm-256color", "PS1": "test> ", "HISTFILE": "/dev/null",
                "INPUTRC": "/dev/null", "BASH_SILENCE_DEPRECATION_WARNING": "1",
                "PROMPT_COMMAND": r"""printf '\033]0;pre-%s\007' "$?" """,
            })

    def __enter__(self):
        self.prompt()
        return self

    def __exit__(self, *_):
        os.close(self.fd)
        try:
            os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(self.pid, 0)

    def prompt(self, command=b"", terminator=b"\r", exiting=False):
        if command:
            os.write(self.fd, command + terminator)
        output = bytearray()
        deadline = time.monotonic() + 5
        while True:
            if not select.select([self.fd], [], [], max(0, deadline - time.monotonic()))[0]:
                raise AssertionError(f"Bash prompt timed out: {output!r}")
            block = os.read(self.fd, 8192)
            if not block:
                assert exiting, output
                break
            output.extend(block)
            if not exiting and PROMPT in output and output.endswith(b"test> "):
                break
        assert b"bash:" not in output and b"HELPER_NOISE" not in output, output
        return bytes(output)


def exercise(home):
    resources = home / "Test App/Resources"
    resources.mkdir(parents=True)
    shutil.copy(SCRIPT, resources)
    helper = home / "Test App/Helpers/aime-focus"
    helper.parent.mkdir()
    helper.write_text("""#!/bin/sh
echo HELPER_NOISE
echo HELPER_NOISE >&2
printf '%s %s\\n' "$#" "$*" >> "$HOME/events"
test ! -f "$HOME/fail"
""")
    helper.chmod(0o700)
    path = home / SOCKET
    path.parent.mkdir(parents=True, mode=0o700)
    with Shell(home) as shell, socket.socket(socket.AF_UNIX) as server:
        assert START not in shell.prompt(SOURCE + b"; " + SOURCE)
        offline = shell.prompt(b"echo offline")
        assert START not in offline and STOP not in offline and b"\x1b[A" not in offline, offline
        server.bind(str(path))
        assert shell.prompt(b":").count(START) == 1
        output = shell.prompt(b"echo ad\x02" + OUT + IN + b"bc")
        assert b"abcd\r\n" in output and output.index(STOP) < output.index(b"abcd\r\n"), output
        assert (home / "events").read_text() == "1 OUT\n1 IN\n"
        # DEBUG traps alone would miss an explicit subshell.
        output = shell.prompt(b"(printf '\\036child\\037')", b"\n")
        assert output.index(STOP) < output.index(b"\x1echild\x1f") < output.index(START), output
        output = shell.prompt(b"printf 'first\nsecond\\n'")
        assert b"first\r\nsecond\r\n" in output, output
        assert PROMPT + b"1" in shell.prompt(b"false")
        assert b"rc=1\r\n" in shell.prompt(b"echo rc=$?")
        assert STOP in shell.prompt(b"cancel", b"\x03")
        (home / "fail").touch()
        output = shell.prompt(b"echo left" + IN + OUT + b"right")
        assert b"leftright\r\n" in output and STOP in output, output
        assert (home / "events").read_text().endswith("1 IN\n1 IN\n")
        (home / "fail").unlink()
        path.unlink()
        assert START not in shell.prompt(b":")
        offline = shell.prompt(b"echo offline")
        assert START not in offline and STOP not in offline and b"\x1b[A" not in offline, offline
        with socket.socket(socket.AF_UNIX) as restarted:
            restarted.bind(str(path))
            assert START in shell.prompt(b":")
            assert STOP in shell.prompt(b"\x04", b"", exiting=True)

    for conflict in (b"""bind '"\\e[I":end-of-line'""", b"set -o vi", b"trap 'echo ORIGINAL' EXIT"):
        with Shell(home) as shell:
            output = shell.prompt(conflict + b"; " + SOURCE)
            assert START not in output, output
            if conflict.startswith(b"bind"):
                assert b"acb\r\n" in shell.prompt(b"echo ac\x02" + IN + b"b")
            if conflict.startswith(b"trap"):
                assert b"ORIGINAL" in shell.prompt(b"exit", exiting=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aime-", dir="/tmp") as home:
        exercise(Path(home))
    print(f"Terminal Bash focus checks passed ({BASH})")
