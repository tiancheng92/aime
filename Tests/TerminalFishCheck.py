"""Verify optional fish hooks under a private controlling PTY, without user config."""

import os
import pty
import re
import select
import shutil
import signal
import socket
import subprocess
import tempfile
import time
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "Resources/aime-focus.fish"
HELPER = Path(os.getenv("AIME_FOCUS_HELPER", SCRIPT.parents[1] / "dist/AIME.app/Contents/Helpers/aime-focus"))
SOCKET = "Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/focus.sock"
START, STOP = b"\x1b[?1004h", b"\x1b[?1004l"
IN, OUT = b"\x1b[I", b"\x1b[O"
SOURCE = b'source "$CHECK_SCRIPT"'
PROMPT = b"AIME_FISH> "


class Fish:
    def __init__(self, binary, home, script):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(home)
            setup = ("set -g fish_greeting; set -g fish_autosuggestion_enabled 0; "
                     "function fish_prompt; echo -n 'AIME_FISH> '; end")
            os.execve(binary, [binary, "--no-config", "-i", "-C", setup], {
                "HOME": str(home), "PATH": "/bin:/usr/bin", "LANG": "en_US.UTF-8",
                "TERM": "xterm-256color", "CHECK_SCRIPT": str(script),
            })

    def __enter__(self):
        return self

    def __exit__(self, *_):
        os.close(self.fd)
        try:
            os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(self.pid, 0)

    def prompt(self, command=None, exiting=False):
        if command is not None:
            os.write(self.fd, command + (b"" if command.endswith((b"\x03", b"\x04")) else b"\n"))
        data = bytearray()
        deadline = time.monotonic() + 5
        # Answer the terminal device-attributes and cursor-position queries.
        # Otherwise recent fish can buffer input waiting for a terminal reply.
        while True:
            left = deadline - time.monotonic()
            ready = not exiting and PROMPT in data
            if left <= 0 or not select.select([self.fd], [], [], min(0.05, left) if ready else left)[0]:
                assert ready, bytes(data)
                break
            block = os.read(self.fd, 8192)
            if not block:
                assert exiting, bytes(data)
                break
            offset = len(data)
            data.extend(block)
            for query, reply in [(b"\x1b[6n", b"\x1b[1;1R"), (b"\x1b[0c", b"\x1b[?1;2c")]:
                if query in data[max(0, offset - len(query) + 1):]:
                    os.write(self.fd, reply)
        assert b"LEAK" not in data and b"fish: " not in data, bytes(data)
        return bytes(data)


def exercise(binary, home):
    bundle = home / "Test App"
    script = bundle / "Resources/aime-focus.fish"
    helper = bundle / "Helpers/aime-focus"
    script.parent.mkdir(parents=True)
    helper.parent.mkdir()
    shutil.copyfile(SCRIPT, script)
    # A failing sender must be silent and must never receive terminal input.
    helper.write_text("""#!/bin/sh
echo LEAK
echo LEAK >&2
if test -t 0 || test -t 1 || test -t 2; then exit 1; fi
printf '%s %s %s\\n' "$PPID" "$#" "$1" >> "$HOME/events"
exit 1
""")
    helper.chmod(0o700)
    sock = home / SOCKET
    sock.parent.mkdir(mode=0o700, parents=True)
    link = home / "integration.fish"
    link.symlink_to(script)
    subprocess.run([binary, "--no-config", "-c",
                    'source "$CHECK_SCRIPT"; not functions -q __aime_focus_start'],
                   env={"HOME": str(home), "CHECK_SCRIPT": str(link)}, check=True)
    with Fish(binary, home, link) as fish, socket.socket(socket.AF_UNIX) as server:
        native = START in fish.prompt()
        fish.prompt(b"function previous --on-event fish_focus_in; echo yes >> $HOME/previous; end")
        fish.prompt(b"bind ctrl-g 'commandline -i X'")
        assert (START in fish.prompt(SOURCE + b"; " + SOURCE)) == native
        server.bind(str(sock))
        server.listen()
        output = fish.prompt(b"true")
        assert output.count(START) == 1, output
        output = fish.prompt(b"echo a" + OUT + IN + b"\x07b > $HOME/line")
        assert output.count(STOP) == output.count(START) == 1, output
        assert (home / "events").read_text() == f"{fish.pid} 1 OUT\n{fish.pid} 1 IN\n"
        assert (home / "previous").read_text() == "yes\n"
        assert (home / "line").read_text() == "aXb\n"
        # Letting go of the prompt must happen before running a command.
        output = fish.prompt(b"echo running")
        assert output.index(STOP) < output.rindex(b"running\r\n") < output.index(START)
        helper.chmod(0o600)
        output = fish.prompt(b"echo c" + OUT + IN + b"d > $HOME/line")
        assert (home / "line").read_text() == "cd\n"
        assert (START in output) == native
        helper.chmod(0o700)
        assert START in fish.prompt(b"true")
        server.close()
        sock.unlink()
        output = fish.prompt(b"true")
        assert STOP in output and (START in output) == native, output
        with socket.socket(socket.AF_UNIX) as second:
            second.bind(str(sock))
            second.listen()
            assert START in fish.prompt(b"true")
            if HELPER.is_file():
                # scripts/check.sh builds the actual reporter. Accept and close each
                # event while fish still owns the prompt, as the input method does.
                shutil.copy(HELPER, helper)
                second.settimeout(2)
                os.write(fish.fd, b"echo left" + IN + OUT + b"right > $HOME/line\n")
                for expected in (b"ENTER\n", b"LEAVE\n"):
                    peer, _ = second.accept()
                    with peer:
                        peer.settimeout(2)
                        assert peer.recv(64) == expected
                fish.prompt()
                assert (home / "line").read_text() == "leftright\n"
            assert STOP in fish.prompt(b"\x04", exiting=True)


if __name__ == "__main__":
    binary = os.environ.get("FISH_BIN") or shutil.which("fish")
    if binary is None:
        print("Skipping fish PTY checks (set FISH_BIN to a fish 4+ executable)")
    else:
        with tempfile.TemporaryDirectory(prefix="aime-", dir="/tmp") as directory:
            binary = str(Path(binary).resolve())
            version = subprocess.check_output([binary, "--version"], env={"HOME": directory}, text=True)
            if re.search(r"version [0-3]\.", version):
                print("Skipping fish PTY checks (requires fish 4+)")
            else:
                exercise(binary, Path(directory))
                print("Fish terminal focus checks passed")
