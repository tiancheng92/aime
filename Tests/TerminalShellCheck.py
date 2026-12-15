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
EDIT_SOURCE = b'export LANG=en_US.UTF-8; KEYTIMEOUT=5; ' + SOURCE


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


def late_start_checks(home):
    # AIME can be selected after the shell has already drawn its prompt.
    directory = (home / SOCKET).parent
    directory.mkdir(mode=0o700, parents=True)
    with Shell(home) as shell, socket.socket(socket.AF_UNIX) as focus, socket.socket(socket.AF_UNIX) as edits:
        assert START not in shell.prompt(EDIT_SOURCE)
        focus.bind(str(home / SOCKET))
        edits.bind(str(directory / "edit.sock"))
        for server in (focus, edits):
            server.listen()
            server.settimeout(3)
        os.write(shell.fd, b"x")
        with connected(edits) as conn, conn.makefile("rb") as stream, connected(focus) as events:
            assert events.recv(64) == b"READY\n"
            assert stream.readline() == b"EDIT\t1\n"
            assert START in os.read(shell.fd, 8192)
            conn.sendall(b"READ\t1\t1\n")
            assert stream.readline() == b"TEXT\t1\t1\tx\t\n"
            os.write(shell.fd, OUT)
            assert stream.readline() == b"OUT\n"
            conn.sendall(f"WRITE\t1\t2\t0\t1\tunexpected\t{int(time.time()*1000)+1000}\n".encode())
            assert stream.readline() == b"DENY\t2\n"
            os.write(shell.fd, IN)
            with events.makefile("rb") as reports:
                assert reports.readline() == b"OUT\n" and reports.readline() == b"IN\n"
        # Reselecting AIME without opening a new prompt closes both sockets.
        # The next edit must revive the focus channel as well as the line.
        time.sleep(.55)
        os.write(shell.fd, b"y")
        with connected(edits) as conn, conn.makefile("rb") as stream, connected(focus) as events:
            assert events.recv(64) == b"READY\n"
            assert stream.readline() == b"EDIT\t1\n"
            output = os.read(shell.fd, 8192)
            assert output.rfind(START) > output.rfind(STOP)
            os.write(shell.fd, OUT)
            assert stream.readline() == b"OUT\n"
            assert events.recv(64) == b"OUT\n"


def edit_checks(home):
    directory = (home / SOCKET).parent
    directory.mkdir(mode=0o700, parents=True)
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(directory / "edit.sock"))
        server.listen()
        server.settimeout(3)
        # The compatibility scripts retain their existing, narrower protocols.
        with Shell(home) as legacy:
            legacy.prompt(b'export LANG=en_US.UTF-8; ' + FOCUS_ONLY +
                          b'; source "${CHECK_SCRIPT:h}/aime-completion.zsh"')
            assert not select.select([server], [], [], 0)[0]

        with Shell(home) as shell, socket.socket(socket.AF_UNIX) as focus:
            focus.bind(str(home / SOCKET))
            focus.listen()
            focus.settimeout(3)
            setup = (b'check_edit_fd() { "$CHECK_PYTHON" "$CHECK_FILE" "$_aime_edit_fd" && LBUFFER+=X }; '
                     b'zle -N check_edit_fd; bindkey "^G" check_edit_fd "^XW" send-break; ')
            assert START in shell.prompt(setup + EDIT_SOURCE + b"; " + SOURCE)
            events = connected(focus)
            focus.close()

            def paste(value):
                os.write(shell.fd, b"\x1b[200~" + value.encode() + b"\x1b[201~")

            def discard():
                # Queue a widget instead of signalling the shell in an fd callback.
                os.write(shell.fd, b"\x18W")
                shell.prompt()
                assert stream.read() == b""

            def expect(value):
                actual = stream.readline()
                assert actual == (value + "\n").encode(), (actual, value)

            def deadline():
                return "\t" + str(int(time.time() * 1000) + 1000)

            def request(value, reply):
                if value.startswith("WRITE\t"):
                    value += deadline()
                conn.sendall((value + "\n").encode())
                expect(reply)

            with connected(server) as conn, conn.makefile("rb") as stream:
                assert not select.select([conn, server], [], [], 0)[0]
                paste("甲ab🙃乙")
                expect("EDIT\t1")
                request("WRITE\t1\t1\t0\t1\tx", "DENY\t1")
                request("READ\t1\t2", "TEXT\t1\t2\t甲ab🙃乙\t")
                os.write(shell.fd, b"\x02")  # Only the cursor changed.
                expect("EDIT\t2")
                request("READ\t1\t3", "DENY\t3")
                request("WRITE\t2\t4\t1\t2\tskipped", "DENY\t4")
                request("READ\t2\t5", "TEXT\t2\t5\t甲ab🙃\t乙")
                request("WRITE\t2\t6\t1\t2\t人🦊", "DONE\t3\t6")
                # No unsolicited EDIT after DONE. Cycling and restoring do
                # not require resending the whole buffer on each step.
                request("WRITE\t3\t7\t1\t2\tab", "DONE\t4\t7")
                request("READ\t4\t8", "TEXT\t4\t8\t甲ab\t🙃乙")
                request("WRITE\t2\t9\t1\t1\tx", "DENY\t9")
                for bad in ["-1\t1\tx", "1+1\t1\tx", "00\t1\tx", "1\t0\tx", "1\t99999\tx",
                            "4\t2\tx", "0\t1\t", "0\t1\ta\tb", "0\t1\t\x1b", "0\t1\t\x00",
                            "0\t1\t\r", "0\t1\t\u2028"]:
                    request("WRITE\t4\t10\t" + bad, "DENY\t10")
                conn.sendall(b"WRITE\t4\t11\t0\t1\t\xff" + deadline().encode() + b"\n")
                expect("DENY\t11")
                for expired in [b"1000000000000", b"1+99999999999", b"999999999999999999999"]:
                    conn.sendall(b"WRITE\t4\t11\t0\t1\tlate\t" + expired + b"\n")
                    expect("DENY\t11")
                request("READ\t4\t12", "TEXT\t4\t12\t甲ab\t🙃乙")
                os.write(shell.fd, OUT)
                expect("OUT")
                request("READ\t4\t13", "DENY\t13")
                os.write(shell.fd, IN)
                request("WRITE\t4\t14\t1\t1\tx", "DENY\t14")
                os.write(shell.fd, b"\x01")
                expect("EDIT\t5")
                request("READ\t5\t15", "TEXT\t5\t15\t\t甲ab🙃乙")
                # A literal result can look like shell syntax. Do not run it.
                literal = "$(touch SHOULD_NOT_EXIST)"
                wire = ("WRITE\t5\t16\t0\t5\t" + literal + deadline() + "\n").encode()
                conn.sendall(wire[:7])
                conn.sendall(wire[7:] + b"READ\t6\t17\n")
                expect("DONE\t6\t16")
                expect("TEXT\t6\t17\t" + literal + "\t")
                assert not (home / "SHOULD_NOT_EXIST").exists()
                os.write(shell.fd, b"\x07")
                expect("EDIT\t7")
                request("READ\t7\t18", "TEXT\t7\t18\t" + literal + "X\t")
                discard()
            expect_end(events, b"OUT\nIN\n")

            for line in ["one\ntwo", "example --token dummy", "curl -u mock", "VAR=value hello", "这是密码",
                         "ssh demo", "cat .env", "配置 --header demo", 'zip -P"example"', "zip -pvalue",
                         'example --pass"word"', "界" * 700]:
                with connected(server) as conn, conn.makefile("rb") as stream:
                    paste(line)
                    expect("EDIT\t1")
                    # A wrapped line can fill the PTY output queue before
                    # ZLE returns to servicing its socket.
                    while select.select([shell.fd], [], [], .015)[0]:
                        os.read(shell.fd, 8192)
                    request("READ\t1\t1", "DENY\t1")
                    discard()

            with connected(server) as conn, conn.makefile("rb") as stream:
                paste("原始")
                expect("EDIT\t1")
                request("READ\t1\t1", "TEXT\t1\t1\t原始\t")
            # Drop the peer mid-line. The next redraw after the backoff
            # advertises the current line on a fresh, unverified connection.
            time.sleep(.55)
            os.write(shell.fd, b"\x02")
            with connected(server) as conn, conn.makefile("rb") as stream:
                expect("EDIT\t1")
                request("WRITE\t1\t2\t0\t1\tx", "DENY\t2")
                request("READ\t1\t3", "TEXT\t1\t3\t原\t始")

        # A line may already contain text when the integration starts.
        # A conflicting focus binding and a custom keymap belong to the user.
        with Shell(home) as shell:
            setup = (
                b'export LANG=en_US.UTF-8; autoload -Uz add-zle-hook-widget; '
                b'seed() { BUFFER="seed"; CURSOR=2 }; add-zle-hook-widget line-init seed; '
                b'own() { LBUFFER+=Z }; zle -N own; bindkey "^[[I" own; '
                b'bindkey -N private-map main; lock_view() { zle -K private-map; LBUFFER+=Q }; '
                b'zle -N lock_view; bindkey "^XK" lock_view; '
            )
            assert START not in shell.prompt(setup + SOURCE)
            with connected(server) as conn, conn.makefile("rb") as stream:
                expect("EDIT\t1")
                conn.sendall(b"READ\t1\t0\nREAD\t1\t12345678901\n")
                request("READ\t1\t4294967295", "TEXT\t1\t4294967295\tse\ted")
                request("WRITE\t1\t1\t0\t2\t👩‍💻", "DONE\t2\t1")
                request("READ\t2\t2", "TEXT\t2\t2\t👩‍💻\ted")
                os.write(shell.fd, IN)
                expect("EDIT\t3")
                request("READ\t3\t3", "TEXT\t3\t3\t👩‍💻Z\ted")
                os.write(shell.fd, b"\x18K")
                expect("EDIT\t4")
                request("READ\t4\t4", "DENY\t4")

        # Manual completion must stay silent until Tab. After a replacement
        # Tab must still reach the completion widget with the updated line.
        with Shell(home) as shell, socket.socket(socket.AF_UNIX) as completion:
            completion.bind(str(directory / "completion.sock"))
            completion.listen()
            completion.settimeout(3)
            shell.prompt(EDIT_SOURCE)
            with connected(server) as conn, conn.makefile("rb") as stream, \
                    connected(completion) as menu, menu.makefile("rb") as messages:
                menu.sendall(b"MODE\tTAB\n")
                assert messages.readline() == b"HIDE\t1\n"
                paste("git xx")
                expect("EDIT\t1")
                request("READ\t1\t1", "TEXT\t1\t1\tgit xx\t")
                request("WRITE\t1\t2\t4\t2\tsw", "DONE\t2\t2")
                os.write(shell.fd, b"\t")
                command = messages.readline().split(b"\t")
                assert command[:3] == [b"OPEN", b"2", b"6"] and command[4] == b"git sw", command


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
        with tempfile.TemporaryDirectory(prefix="aime-", dir="/tmp") as home:
            edit_checks(Path(home))
        with tempfile.TemporaryDirectory(prefix="aime-", dir="/tmp") as home:
            late_start_checks(Path(home))
        print("Terminal shell focus and editing checks passed")
