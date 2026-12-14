"""Exercise the optional zsh integration in a private PTY and temporary HOME."""

import os
import pty
import select
import signal
import socket
import stat
import sys
import tempfile
import time
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "Resources/aime-terminal.zsh"
SOCKET = "Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/focus.sock"
START, STOP = b"\x1b[?1004h", b"\x1b[?1004l"
IN, OUT = b"\x1b[I", b"\x1b[O"
SOURCE = b'source "$CHECK_SCRIPT"'
FOCUS_ONLY = b'source "${CHECK_SCRIPT:h}/aime-focus.zsh"'


class Shell:
    def __init__(self, home):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(home)
            os.execve("/bin/zsh", ["zsh", "-fi"], {
                "HOME": str(home), "ZDOTDIR": str(home), "PATH": "/bin:/usr/bin",
                "TERM": "xterm-256color", "PS1": "test> ", "HISTFILE": "/dev/null",
                "CHECK_SCRIPT": str(SCRIPT), "CHECK_PYTHON": sys.executable,
                "CHECK_FILE": str(Path(__file__).resolve()),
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

    def prompt(self, command=None):
        if command is not None:
            os.write(self.fd, command + (b"" if command.endswith(b"\x03") else b"\n"))
        output = bytearray()
        deadline = time.monotonic() + 5
        # Stock zsh enables bracketed paste after the line-init hooks run.
        while b"\x1b[?2004h" not in output:
            if not select.select([self.fd], [], [], max(0, deadline - time.monotonic()))[0]:
                raise AssertionError(f"zsh did not return to its prompt: {output!r}")
            block = os.read(self.fd, 8192)
            assert block, output
            output.extend(block)
        assert b"test> " in output, output
        return bytes(output)


def connected(server):
    conn, _ = server.accept()
    conn.settimeout(3)
    return conn


def expect_end(conn, events=b""):
    # EOF at the end of *each* line proves the connection wasn't kept open.
    with conn, conn.makefile("rb") as stream:
        assert stream.read() == b"READY\n" + events + b"END\n"


def exercise(home):
    path = home / SOCKET
    path.parent.mkdir(mode=0o700, parents=True)
    with Shell(home) as shell, socket.socket(socket.AF_UNIX) as server:
        # Existing init/finish hooks and an unrelated custom widget must survive.
        shell.prompt(b'init_check() { print init >> "$HOME/hooks" }; autoload -Uz add-zle-hook-widget; '
                     b'add-zle-hook-widget line-init init_check')
        shell.prompt(b'finish_check() { print done >> "$HOME/hooks" }; zle -N zle-line-finish finish_check')
        shell.prompt(b'check_fd() { "$CHECK_PYTHON" "$CHECK_FILE" "$_aime_focus_fd" && LBUFFER+=X }; '
                     b'zle -N check_fd; bindkey "^G" check_fd')
        assert START not in shell.prompt(SOURCE + b"; " + SOURCE)
        server.bind(str(path))
        server.listen()
        server.settimeout(3)
        assert shell.prompt(b":").count(START) == 1
        conn = connected(server)
        (home / "hooks").write_text("")
        # Move left, switch focus, invoke the existing widget, then insert a letter.
        output = shell.prompt(b"print -r -- ad\x02" + OUT + IN + b"\x07c")
        assert b"\naXcd\r\n" in output, output
        assert output.count(STOP) == output.count(START) == 1, output
        assert (home / "hooks").read_text() == "done\ninit\n"
        expect_end(conn, b"OUT\nIN\n")

        # A lost receiver must not kill the shell or leave focus bytes in the line.
        with connected(server) as lost:
            assert lost.recv(6) == b"READY\n"
        output = shell.prompt(b"print -r -- one" + OUT + IN + b"two")
        assert b"\nonetwo\r\n" in output and START in output, output
        conn = connected(server)
        shell.prompt(b"bindkey -v")
        expect_end(conn)
        conn = connected(server)
        output = shell.prompt(b"print -r -- vi" + OUT + b"\x1bh" + IN + b"Aok")
        assert b"\nviok\r\n" in output, output
        expect_end(conn, b"OUT\nIN\n")

        conn = connected(server)
        output = shell.prompt(b"discard\x03")
        assert STOP in output and START in output, output
        expect_end(conn)
        conn = connected(server)
        shell.prompt(b"finish_check() { return 1 }")
        expect_end(conn)
        conn = connected(server)
        server.close()  # Stale socket path, no listener.
        output = shell.prompt(b"print -r -- recovered")
        assert STOP + b"recovered\r\n" in output and START not in output, output
        assert b"zsocket:" not in output, output
        expect_end(conn)

    path.unlink()
    # With both services listening and UTF-8 enabled, the old focus entry
    # must still send focus events without connecting to the completion socket.
    with Shell(home) as shell, socket.socket(socket.AF_UNIX) as server, socket.socket(socket.AF_UNIX) as completion:
        server.bind(str(path))
        server.listen()
        server.settimeout(3)
        completion.bind(str(path.with_name("completion.sock")))
        completion.listen()
        output = shell.prompt(b'export LANG=en_US.UTF-8; ' + FOCUS_ONLY)
        assert output.count(START) == 1, output
        conn = connected(server)
        shell.prompt(b":" + OUT + IN)
        expect_end(conn, b"OUT\nIN\n")
        assert not select.select([completion], [], [], 0)[0]

    path.unlink()
    with Shell(home) as shell, socket.socket(socket.AF_UNIX) as server:
        server.bind(str(path))
        server.listen()
        output = shell.prompt(b'own() { LBUFFER+=Z }; zle -N own; bindkey "^[[I" own; ' + SOURCE)
        assert START not in output, output
        assert b"\naZb\r\n" in shell.prompt(b"print -r -- a" + IN + b"b")
        assert not select.select([server], [], [], 0)[0]


if __name__ == "__main__":
    if len(sys.argv) == 2:
        # Executed from a widget while ZLE is active, before line-finish.
        try:
            assert not stat.S_ISSOCK(os.fstat(int(sys.argv[1])).st_mode)
        except OSError:
            pass
    else:
        with tempfile.TemporaryDirectory(prefix="aime-", dir="/tmp") as home:
            exercise(Path(home))
        print("Terminal shell focus checks passed")
