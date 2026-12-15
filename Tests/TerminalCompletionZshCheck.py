"""Exercise ZLE and a fake local service in a private PTY, without user rc files."""

import os
import re
import select
import socket
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

from TerminalShellCheck import FOCUS_ONLY, IN, OUT, SOURCE, START, Shell, SOCKET, connected, expect_end

COMPLETION_ONLY = b'source "${CHECK_SCRIPT:h}/aime-completion.zsh"'
ACCEPT, NEXT = b"\r", b"\t"
UP, DOWN = b"\x1b[A", b"\x1b[B"
CLEAR, LEFT, PROBE = b"\x18W", b"\x02", b"\x07"


def paste(value):
    return b"\x1b[200~" + value.encode() + b"\x1b[201~"


def frame(*parts):
    return ("\t".join(map(str, parts)) + "\n").encode()


def apply(version, position, suffix):
    return frame("APPLY", version, position, position, suffix)


# Record calls and simulate a plugin adding text. The Enter widget never
# executes a sample command, even on a regression that forwards the key.
FIXTURE = (
    b'export LANG=en_US.UTF-8; KEYTIMEOUT=5; '
    b'native() { print -r -- "$WIDGET" >> "$HOME/calls"; if [[ $WIDGET == lazy-tab ]]; then LBUFFER+=Z; fi }; '
    b'for w in native-tab native-enter native-up native-down lazy-tab; do zle -N "$w" native; done; '
    b'bindkey "^I" native-tab "^M" native-enter "^[[A" native-up "^[[B" native-down; '
    b'wipe() { BUFFER="" }; zle -N wipe; bindkey "^XW" wipe; '
    b'probe() { print -r -- "$CURSOR:$BUFFER" >> "$HOME/result" }; zle -N probe; bindkey "^G" probe; '
    b'suggest() { ( BUFFER="preview"; _aime_completion_changed ) }; zle -N suggest; bindkey "^XT" suggest; '
)


class Session:
    def __init__(self, home, shell, conn, stream):
        self.home, self.shell, self.conn, self.stream = home, shell, conn, stream

    def send(self, keys):
        assert os.write(self.shell.fd, keys) == len(keys)

    def expect(self, *parts):
        actual = self.stream.readline()
        expected = frame(*parts)
        assert actual == expected, (actual, expected)

    def line(self, kind, revision, text, cursor=None, explicit=True, offer="PATHS"):
        offset = len(text) if cursor is None else cursor
        tail = [offer] if explicit and kind in ("OPEN", "FILTER") else []
        self.expect(kind, revision, offset, self.home.resolve(), text, *tail)

    def reply(self, *parts):
        self.conn.sendall(frame(*parts))

    def check(self, text, calls=(), cursor=None):
        # A probe queued behind the tested keys is a synchronization barrier.
        result = self.home / "result"
        result.unlink(missing_ok=True)
        self.send(PROBE)
        deadline = time.monotonic() + 2
        while not result.exists() or not result.stat().st_size:
            assert time.monotonic() < deadline, "ZLE failed to answer the buffer probe"
            time.sleep(.005)
        actual = result.read_text()
        assert actual == f"{len(text) if cursor is None else cursor}:{text}\n", actual
        log = self.home / "calls"
        observed = log.read_text().splitlines() if log.exists() else []
        assert observed == list(calls), (observed, calls)

    def open(self, text="git sta"):
        self.send(paste(text))
        self.line("EDIT", 2, text)
        self.send(NEXT)
        self.line("OPEN", 3, text)
        self.reply("SHOW", 3)


@contextmanager
def session(late_start=False, lazy=False, focus=None, mode="AUTO", extra=b"", source=SOURCE):
    with tempfile.TemporaryDirectory(prefix="aime-", dir="/tmp") as tmp:
        home = Path(tmp)
        path = (home / SOCKET).with_name("completion.sock")
        path.parent.mkdir(mode=0o700, parents=True)
        with Shell(home) as shell, socket.socket(socket.AF_UNIX) as server, socket.socket(socket.AF_UNIX) as events:
            def listen(sock, address):
                sock.bind(str(address))
                sock.listen()
                sock.settimeout(3)

            if not late_start:
                listen(server, path)
            # With an explicit expectation, provide a real listener even
            # when the entry point should leave focus reporting disabled.
            if focus is not None:
                listen(events, home / SOCKET)
            setup = FIXTURE + source + extra
            if lazy:
                # fzf-tab reads main's old Tab before binding itself, after line-init.
                setup += (b'; lazy() { bindkey -M main "^I" > "$HOME/original"; bindkey -M main "^I" lazy-tab }; '
                          b'add-zle-hook-widget line-init lazy')
            output = shell.prompt(setup)
            if focus is not None:
                assert output.count(START) == int(focus), output
                assert bool(select.select([events], [], [], 0)[0]) == focus
            if late_start:
                listen(server, path)
                os.write(shell.fd, paste("git sw"))
            with connected(server) as conn, conn.makefile("rb") as stream:
                s = Session(home, shell, conn, stream)
                s.reply("MODE", mode)
                if not late_start:
                    s.expect("HIDE", 1)
                    assert not select.select([server], [], [], 0)[0], "duplicate completion connection"
                yield s
                if focus:
                    with connected(events) as reports:
                        shell.prompt(b"\x03")
                        expect_end(reports, b"OUT\nIN\n")


def entry_points():
    # Every command survives the bulk import, including numeric prefixes
    # and punctuation. No evaluation of catalog entries is needed.
    with session(extra=b'; print -rl -- "${(@k)_aime_commands}" > "$HOME/names"') as s:
        catalog = Path(__file__).resolve().parents[1] / "Resources/TerminalCatalog/commands.txt"
        assert set((s.home / "names").read_text().splitlines()) == set(catalog.read_text().splitlines())

    for scripts in (
        (SOURCE, SOURCE),
        (FOCUS_ONLY, COMPLETION_ONLY),
        (COMPLETION_ONLY, FOCUS_ONLY),
        (FOCUS_ONLY, SOURCE, COMPLETION_ONLY),
        (COMPLETION_ONLY, SOURCE, FOCUS_ONLY),
    ):
        with session(source=b"; ".join(scripts), focus=True) as s:
            s.open()
            s.send(OUT + IN + NEXT)
            s.expect("NEXT", 3)
            s.check("git sta")

    # The old completion entry is independent. A busy focus key also
    # leaves completion available and must still invoke its original widget.
    conflict = b'bindkey "^[[I" native-up; ' + SOURCE
    for script in (COMPLETION_ONLY, conflict):
        with session(source=script, focus=False) as s:
            s.open()
            s.send(ACCEPT)
            s.expect("ACCEPT", 3)
            s.conn.sendall(apply(3, 7, "tus"))
            s.expect("HIDE", 4)
            if script == conflict:
                s.send(IN)
            s.check("git status", ["native-up"] if script == conflict else [])


def reload_integration():
    # Model a prompt with the pre-path, unversioned integration installed.
    # Keep its hooks in place, as in a tab left open during an app update.
    legacy = (b"; unset _aime_completion_revision; _aime_commands[obsolete]=1; "
              b"unset '_aime_commands[bat]'; _aime_completion_supported() { return 1 }; "
              b"zle -D zle-aime-collect; ")
    extra = (legacy + SOURCE +
             b"; (( ${+_aime_commands[bat]} && ! ${+_aime_commands[obsolete]} )) || touch BAD; "
             b"reload_same() { " + SOURCE + b" }; zle -N reload_same; bindkey '^XR' reload_same")
    with session(mode="TAB", focus=True, extra=extra) as s:
        (s.home / "example.txt").touch()
        s.send(paste("bat") + NEXT)
        s.line("OPEN", 2, "bat ", offer="BARE")
        s.reply("LIST", 2, "files")
        names = s.stream.readline().decode().rstrip("\n").split("\t")
        assert names[:2] == ["FILES", "2"] and sorted(names[2:]) == ["Library/", "example.txt"]
        s.reply("SHOW", 2)
        # Sourcing this exact revision inside a live menu must be a no-op.
        s.send(b"\x18R" + OUT + IN + NEXT)
        s.expect("NEXT", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("PICK", 2, names[2:].index("example.txt") + 1)
        s.expect("HIDE", 3)
        s.check("bat example.txt")
        s.send(CLEAR + paste("unknown-test-command ") + NEXT)
        s.check("unknown-test-command ", ["native-tab"])


def selection():
    with session(focus=True) as s:
        s.open("git st")
        s.send(OUT + IN + b"\x18T")  # Nested suggestions cannot hide the active menu.
        for key, action in [(NEXT, "NEXT"), (DOWN, "NEXT"), (UP, "PREV"),
                            (b"\x1bOB", "NEXT"), (b"\x1bOA", "PREV")]:
            s.send(key)
            s.expect(action, 3)
        s.send(b"a")
        s.line("FILTER", 4, "git sta")
        s.reply("SHOW", 4)
        s.check("git sta")
        s.send(ACCEPT)
        s.expect("ACCEPT", 4)
        s.conn.sendall(apply(3, 7, "old") + apply(4, 6, "wrong"))
        response = apply(4, 7, "tus")
        s.conn.sendall(response[:-2])
        s.conn.sendall(response[-2:] + response)
        s.expect("HIDE", 5)
        s.check("git status")
        s.send(ACCEPT)
        s.check("git status", ["native-enter"])

    with session() as s:
        # No Tab is needed when AIME opens the panel automatically.
        s.send(paste("git sw"))
        s.line("EDIT", 2, "git sw")
        s.reply("SHOW", 2)
        # Do not use a probe before the first key. It can mask a delayed
        # keymap change made from ZLE's asynchronous file descriptor handler.
        time.sleep(.05)
        s.send(UP)
        s.expect("PREV", 2)
        s.send(b"\x1b")
        s.expect("HIDE", 3)
        s.send(UP + DOWN + ACCEPT)
        s.check("git sw", ["native-up", "native-down", "native-enter"])

    # Enter can beat the fd callback even though SHOW is already queued.
    # Never send a probe between SHOW and Enter, or give the callback a delay.
    for queued in (b"", b"\x18T"):
        with session() as s:
            s.send(paste("git sw"))
            s.line("EDIT", 2, "git sw")
            if queued:
                s.send(queued)
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.conn.sendall(apply(2, 6, "itch"))
            s.expect("HIDE", 3)
            s.check("git switch")

    with session(late_start=True) as s:
        s.line("EDIT", 1, "git sw")
        # A burst queued before the first SHOW must not submit the command.
        s.send(NEXT + NEXT + UP + ACCEPT)
        s.line("OPEN", 2, "git sw")
        s.reply("SHOW", 2)
        s.expect("NEXT", 2)
        s.expect("PREV", 2)
        s.expect("ACCEPT", 2)
        s.conn.sendall(apply(2, 6, "itch"))
        s.check("git switch")


def redraws():
    # Count actual lexer calls in ZLE instead of timing a busy CI machine.
    trace = (b'; functions[parse_segment]=$functions[_aime_completion_segment]; '
             b'_aime_completion_segment() { print segment >> "$HOME/trace"; parse_segment "$@" }; '
             b'functions[parse_literal]=$functions[_aime_completion_literal]; '
             b'_aime_completion_literal() { print literal >> "$HOME/trace"; parse_literal "$@" }; '
             b'functions[decode_span]=$functions[_aime_completion_decode]; '
             b'_aime_completion_decode() { print decode >> "$HOME/trace"; decode_span "$@" }')
    with session(mode="TAB", extra=trace) as s:
        s.check("")
        text = 'echo ok &&' + ' ' * 16 + 'bat "几个 目录/' + '长路径/' * 10 + '文'
        s.send(paste(text))
        s.check(text)
        trace_file = s.home / "trace"
        assert not trace_file.exists()
        s.send(NEXT)
        s.line("OPEN", 2, "bat _")
        s.reply("LIST", 2, "files")
        s.expect("FILES", 2)
        s.reply("SHOW", 2)
        s.send(DOWN + UP)
        s.expect("NEXT", 2)
        s.expect("PREV", 2)
        s.check(text)
        assert trace_file.read_text().splitlines() == ["segment", "literal"]

    with session(extra=trace) as s:
        s.send(paste("bat src"))
        s.line("EDIT", 2, "bat src")
        s.send(b'"')
        s.expect("HIDE", 3)
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.check('bat src"', ["native-enter"])
        assert "literal" not in (s.home / "trace").read_text()
        assert not select.select([s.conn], [], [], .03)[0]


def manual():
    with session(mode="TAB") as s:
        s.send(paste("brew ins") + NEXT)
        s.line("OPEN", 2, "brew ins")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.conn.sendall(apply(2, 8, "tall"))
        s.expect("HIDE", 3)
        s.check("brew install")
        s.send(CLEAR + paste("curl --request G") + NEXT)
        s.line("OPEN", 4, "curl --request G")
        s.reply("SHOW", 4)
        s.send(ACCEPT)
        s.expect("ACCEPT", 4)
        s.conn.sendall(apply(4, 16, "ET"))
        s.expect("HIDE", 5)
        s.check("curl --request GET")

    with session(mode="TAB", lazy=True) as s:
        s.send(paste("git sw"))
        s.check("git sw")
        s.send(UP + DOWN + ACCEPT)
        s.check("git sw", ["native-up", "native-down", "native-enter"])
        # No per-keystroke EDIT before Tab. The first request owns the line.
        s.send(NEXT)
        s.line("OPEN", 2, "git sw")
        s.reply("SHOW", 2)
        s.send(b"i")
        s.line("FILTER", 3, "git swi")
        s.reply("SHOW", 3)
        s.send(ACCEPT)
        s.expect("ACCEPT", 3)
        s.conn.sendall(apply(3, 7, "tch"))
        s.expect("HIDE", 4)
        s.check("git switch", ["native-up", "native-down", "native-enter"])
        s.send(NEXT)
        s.line("OPEN", 5, "git switch")
        s.reply("CLOSE", 5)
        s.check("git switchZ", ["native-up", "native-down", "native-enter", "lazy-tab"])
        s.reply("MODE", "AUTO")
        time.sleep(.04)
        s.send(b"t")
        s.line("EDIT", 6, "git switchZt")

    with session(mode="TAB") as s:
        s.send(paste("git sw") + NEXT)
        s.line("OPEN", 2, "git sw")
        s.reply("SHOW", 2)
        s.send(b"\x01" + NEXT)  # No prefix at the beginning of the line.
        s.expect("HIDE", 3)
        s.check("git sw", ["native-tab"], cursor=0)


@contextmanager
def at_cursor(before, after, *, mode="TAB", extra=b"", lazy=False):
    # Jump in one widget so no intermediate cursor positions trigger edits.
    extra += (f"; jump() {{ CURSOR={len(before)} }}; zle -N jump; bindkey '^XJ' jump").encode()
    with session(mode=mode, extra=extra, lazy=lazy) as s:
        s.send(paste(before + after) + b"\x18J")
        yield s


def inside_word():
    # Inspect the whole token for unsafe syntax even when the cursor splits it.
    for before, after in (("git --to", "ken=hidden"), ("bat a\\", "$b$HOME.txt"),
                          ("bat a\\", "(`touch BAD`\\).txt"),
                          ('bat "a', '$HOME"'), ('bat "ab', '$(touch BAD)"')):
        with at_cursor(before, after) as s:
            s.send(NEXT)
            s.check(before + after, ["native-tab"], cursor=len(before))
            assert not select.select([s.conn], [], [], .03)[0]

    # The service sees both sides of the word, but never later arguments.
    for mode, before, tail in (
        ("TAB", "git sw", ""),
        ("TAB", "git sw", " main"),
        ("TAB", "echo 中文; g sw", " main && echo ok"),
        ("AUTO", "git sw", " && echo ok"),
    ):
        with at_cursor(before, "ch" + tail, mode=mode, extra=b"; alias g=git") as s:
            if mode == "TAB":
                s.send(NEXT)
            s.line("OPEN" if mode == "TAB" else "EDIT", 2, "git swch", cursor=6)
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            # Reject an incompatible ending and a zero-length insertion.
            s.conn.sendall(apply(2, 6, "it") + apply(2, 6, "ch") + apply(2, 6, "itch"))
            s.expect("HIDE", 3)
            completed = before + "itch"
            s.check(completed + tail, cursor=len(completed))

    for ending in ("itch", "xyz"):
        with at_cursor("git sw", ending + " && echo ok") as s:
            s.send(NEXT)
            s.line("OPEN", 2, "git sw" + ending, cursor=6)
            s.reply("CLOSE", 2)
            s.check("git sw" + ending + " && echo ok", ["native-tab"], cursor=6)

    # Local candidates must match both sides and add at least one character.
    with at_cursor("zx", "fn --help", extra=b"; zxfn() {}; zxlivefn() {}; zxother() {}") as s:
        s.send(NEXT)
        s.expect("OPEN", 2, 0, "/", "", "BARE", "ZSH")
        s.reply("QUERY", 2, "words")
        s.expect("ARGS", 2, "zxlivefn", "函数")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("ARG", 2, 1)
        s.expect("HIDE", 3)
        s.check("zxlivefn --help", cursor=len("zxlivefn"))

    with at_cursor("bat ./样", ".txt | sort") as s:
        for name in ("样.txt", "样 本.txt", "样.log"):
            (s.home / name).touch()
        s.send(NEXT)
        s.line("OPEN", 2, "bat ./样.txt", cursor=len("bat ./样"), offer="FILES")
        s.reply("LIST", 2, "files")
        s.expect("FILES", 2, "样 本.txt")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("PICK", 2, 1)
        s.expect("HIDE", 3)
        s.check(r"bat ./样\ 本.txt | sort", cursor=len(r"bat ./样\ 本.txt"))

    # A separator belongs after the word, whether or not it was already typed.
    for ending in ("ge", "ge="):
        with at_cursor("bat --la", ending + " data") as s:
            s.send(NEXT)
            s.line("OPEN", 2, "bat --la" + ending, cursor=8)
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.conn.sendall(apply(2, 8, "nguage="))
            s.expect("HIDE", 3)
            s.check("bat --language= data", cursor=len("bat --language="))

    for ending in ("es", "es/"):
        with at_cursor("bat sam", ending) as s:
            (s.home / "samples").mkdir()
            s.send(NEXT)
            s.line("OPEN", 2, "bat sam" + ending, cursor=7)
            s.reply("LIST", 2, "files")
            s.expect("FILES", 2, "samples/")
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.reply("PICK", 2, 1)
            s.line("FILTER", 3, "bat samples/")
            s.reply("CLOSE", 3)
            s.check("bat samples/")


def quoted_paths():
    # Quote only the gap. Both sides of the token (including any earlier
    # quote boundaries or escaped spaces) must survive byte for byte.
    for before, after, name, completed in (
        ('"my ex', '.txt"', 'my example file.txt', '"my example file.txt"'),
        ("'my ex", " file.txt'", "my example file.txt", "'my example file.txt'"),
        (r"my\ ex", r"\ file.txt", "my example file.txt", r"my\ example\ file.txt"),
        ("my", r"\ file.txt", "my example file.txt", r"my\ example\ file.txt"),
        ('"my', ' file.txt"', "my example file.txt", '"my example file.txt"'),
        ('"my "', '.txt', 'my example file.txt', r'"my "example\ file.txt'),
        ("'ab", ".txt'", "ab'c.txt", r"'ab'\''c.txt'"),
        ('"ab', '.txt"', 'ab"$test.txt', r'"ab\"\$test.txt"'),
        (r'"新\"', '.txt"', '新"版.txt', r'"新\"版.txt"'),
        ("'中文$", ".txt'", '中文$版本.txt', "'中文$版本.txt'"),
    ):
        head, rest = "echo 中文 && bat ", "  -n | sort"
        with at_cursor(head + before, after + rest) as s:
            (s.home / name).touch()
            (s.home / "my other.pdf").touch()
            s.send(NEXT)
            s.line("OPEN", 2, "bat _")
            s.reply("LIST", 2, "files")
            s.expect("FILES", 2, name)
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.conn.sendall(apply(2, 5, "bad") + frame("PICK", 2, 1))
            s.expect("HIDE", 3)
            s.check(head + completed + rest, cursor=len(head + completed))

    # After choosing a directory the next insert must still be inside the quotes.
    with at_cursor('bat "新', '录" && echo end') as s:
        (s.home / "新 目录").mkdir()
        (s.home / "新 目录" / "子 文件.txt").touch()
        s.send(NEXT)
        for kind, rev, name in (("OPEN", 2, "新 目录/"), ("FILTER", 3, "子 文件.txt")):
            s.line(kind, rev, "bat _")
            s.reply("LIST", rev, "files")
            s.expect("FILES", rev, name)
            s.reply("SHOW", rev)
            s.send(ACCEPT)
            s.expect("ACCEPT", rev)
            s.reply("PICK", rev, 1)
        s.expect("HIDE", 4)
        result = 'bat "新 目录/子 文件.txt"'
        s.check(result + " && echo end", cursor=len(result))

    with at_cursor("git 'sw", "ch'") as s:
        s.send(NEXT)
        s.line("OPEN", 2, "git _")
        s.reply("CLOSE", 2)
        s.check("git 'swch'", ["native-tab"], cursor=len("git 'sw"))


def split_escaped_space():
    before, after = "echo 中文 && bat My\\", " Notes.txt | sort"
    choices = ["My FinalNotes.txt", "My Team Notes.txt", "MyExtra MoreNotes.txt", "MyOne Notes.txt"]
    for pick in [None, *choices]:
        with at_cursor(before, after) as s:
            for name in [*choices, "My Notes.txt", "MyNewNotes.txt", "My Team Notes.md"]:
                (s.home / name).touch()
            s.send(NEXT)
            s.line("OPEN", 2, "bat _")
            s.reply("LIST", 2, "files")
            s.expect("FILES", 2, *choices)
            s.reply("SHOW", 2)
            if pick is None:
                s.send(b"\x1b")
                s.expect("HIDE", 3)
                s.check(before + after, cursor=len(before))
                continue
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.reply("PICK", 2, choices.index(pick) + 1)
            s.expect("HIDE", 3)
            completed = "echo 中文 && bat " + pick.replace(" ", r"\ ")
            s.check(completed + " | sort", cursor=len(completed))


def split_escaped_symbols():
    # The text after the backslash is literal, including glob metacharacters.
    # Only filenames containing that character inside the missing part match.
    for prompt, name, expected in (
        (r"报\│(稿\).txt", "报告(终稿).txt", r"报告\(终稿\).txt"),
        (r"报\(终\│).txt", "报(终稿).txt", r"报\(终稿\).txt"),
        (r"foo\│[2\].txt", "foo[v2].txt", r"foo\[v2\].txt"),
        (r"foo\[v\│].txt", "foo[v2].txt", r"foo\[v2\].txt"),
        (r"foo\│[v].txt", "foo bar[v].txt", r"foo\ bar\[v].txt"),
        (r"a\│*b.txt", "a**b.txt", r"a\*\*b.txt"),
        (r"a\│?b.txt", "a(1)?b.txt", r"a\(1\)\?b.txt"),
        (r"a\│$b.txt", "a$1b.txt", r"a\$1b.txt"),
        (r"a\│\b.txt", "a\\[1]b.txt", r"a\\\[1\]b.txt"),
        (r'a\│`b.txt', 'a`1b.txt', r'a\`1b.txt'),
        (r'"a\│"b.txt"', 'a $" 1b.txt', r'"a \$\" 1b.txt"'),
    ):
        left, right = prompt.split("│")
        with at_cursor("bat " + left, right + " && echo ok") as s:
            (s.home / name).touch()
            (s.home / "aWRONGb.txt").touch()
            s.send(NEXT)
            s.line("OPEN", 2, "bat _")
            s.reply("LIST", 2, "files")
            s.expect("FILES", 2, name)
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.reply("PICK", 2, 1)
            s.expect("HIDE", 3)
            s.check("bat " + expected + " && echo ok", cursor=len("bat " + expected))


def directory_components():
    # A directory with an existing child path ends the menu. No suffix
    # lookup, second slash, descent or rewriting of the rest of the line.
    for prompt, name, completed, request in (
        (r"My\ Pro│ct/src/main.swift", "My Project", r"My\ Project│/src/main.swift", "cat _"),
        (r"My\ Pro│/src/main.swift", "My Project", r"My\ Project│/src/main.swift", "cat _"),
        ('"My Pro│ct/src/main.swift"', "My Project", '"My Project│/src/main.swift"', "cat _"),
        ("'My Pro│ct'/src/main.swift", "My Project", "'My Project'│/src/main.swift", "cat _"),
        (r"My\│ ct//中\ 文/🌟.txt", "My Project", r"My\ Project│//中\ 文/🌟.txt", "cat _"),
        (r"我的\│[1\]/子目录/a", "我的项目[v1]", r"我的项目\[v1\]│/子目录/a", "cat _"),
        ("repo/Pro│ct/src/main.swift", "Project", "repo/Project│/src/main.swift", "cat repo/Proct/src/main.swift"),
    ):
        head, rest = "echo ok && cat ", "  -n | sort"
        left, right = prompt.split("│")
        with at_cursor(head + left, right + rest) as s:
            parent = s.home / "repo" if left.startswith("repo/") else s.home
            (parent / name).mkdir(parents=True)
            if "ject" in name:
                (parent / name.replace("ject", "duct")).touch()
            s.send(NEXT)
            s.line("OPEN", 2, request, cursor=len("cat " + left) if left.startswith("repo/") else None)
            s.reply("LIST", 2, "files")
            s.expect("FILES", 2, name + "/")
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.reply("PICK", 2, 1)
            s.expect("HIDE", 3)
            new_left, new_right = completed.split("│")
            s.check(head + new_left + new_right + rest, cursor=len(head + new_left))


def empty_directory_component():
    # Both slashes are already in the buffer. Even a final slash must
    # survive filtering without advancing to a child directory.
    for tail in ("/main.swift", "/"):
        with at_cursor("cat src/", tail + " | sort") as s:
            for name in ("docs", "utils"):
                (s.home / "src" / name).mkdir(parents=True)
            (s.home / "src" / "main.swift").touch()
            s.send(NEXT)
            for rev, typed, choices in ((2, "", ["docs/", "utils/"]), (3, "u", ["utils/"])):
                left = "cat src/" + typed
                s.line("OPEN" if rev == 2 else "FILTER", rev, left + tail, cursor=len(left))
                s.reply("LIST", rev, "files")
                s.expect("FILES", rev, *choices)
                s.reply("SHOW", rev)
                if rev == 2:
                    s.send(b"u")
            s.send(ACCEPT)
            s.expect("ACCEPT", 3)
            s.reply("PICK", 3, 1)
            s.expect("HIDE", 4)
            s.check("cat src/utils" + tail + " | sort", cursor=len("cat src/utils"))

    with at_cursor('cat "src/', '/" && echo done') as s:
        (s.home / "src" / "新 目录").mkdir(parents=True)
        s.send(NEXT)
        s.line("OPEN", 2, "cat _")
        s.reply("LIST", 2, "files")
        s.expect("FILES", 2, "新 目录/")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("PICK", 2, 1)
        s.expect("HIDE", 3)
        s.check('cat "src/新 目录/" && echo done', cursor=len('cat "src/新 目录'))


def command_segments():
    # Only the active command may cross the socket, with offsets local to the
    # expanded alias regardless of quoting or multibyte text elsewhere.
    for left, typed, right in (
        ("", "bat -", "| sort"),
        ("", "bat -", "  && echo 'x;y|z'"),
        ('echo "中文|&&;"; ', "bview -", " || echo 结束"),
        (r"echo x\;y |& ", "bat -", "|& sort"),
        ("echo first || ", "bat -", "  ; echo last"),
        ('echo "123" | ', "bview -", ""),
        ("echo 中文|", "bview -", ""),
        (r"echo x\|y |&   ", "bview -", ""),
        ("echo 'a|b' | sort | ", "bview -", ""),
        ("echo 'x&&y;z'&&", "bview -", ""),
        ('echo "a||b" || ', "bview -", ""),
        (r"echo x\;y;   ", "bview -", ""),
    ):
        with at_cursor(left + typed, right, extra=b"; alias bview=bat") as s:
            s.send(NEXT)
            s.line("OPEN", 2, "bat -")
            s.reply("SHOW", 2)
            s.send(b"-la")
            s.line("FILTER", 3, "bat --")
            s.reply("SHOW", 3)
            s.line("FILTER", 4, "bat --l")
            s.reply("SHOW", 4)
            s.line("FILTER", 5, "bat --la")
            s.reply("SHOW", 5)
            s.send(ACCEPT)
            s.expect("ACCEPT", 5)
            s.conn.sendall(apply(5, 8, "nguage="))
            s.expect("HIDE", 6)
            completed = left + typed + "-language="
            s.check(completed + right, cursor=len(completed))

    for left, right in (("echo foo|", ""), ("", "|& sort"), ("echo 中文 && ", "  ; echo end")):
        with at_cursor(left + "ba", right, extra=b"; bat() { touch BAD }") as s:
            s.send(NEXT)
            s.expect("OPEN", 2, 0, "/", "", "BARE", "ZSH")
            s.reply("QUERY", 2, "words")
            assert s.stream.readline().split(b"\t")[:3] == [b"ARGS", b"2", b"bat"]
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.reply("ARG", 2, 1)
            s.expect("HIDE", 3)
            s.check(left + "bat" + right, cursor=len(left + "bat"))
            (s.home / "result").unlink()
            s.send(NEXT)
            s.line("OPEN", 4, "bat ", offer="BARE")
            s.reply("LIST", 4, "files")
            s.expect("FILES", 4, "Library/")
            s.reply("SHOW", 4)
            s.send(b"\x1b[Z")
            s.expect("PAGE", 4)
            s.send(ACCEPT)
            s.expect("ACCEPT", 4)
            s.conn.sendall(apply(4, 4, "--language="))
            s.expect("HIDE", 5)
            completed = left + "bat --language="
            s.check(completed + right, cursor=len(completed))
            assert not (s.home / "BAD").exists()

    with session() as s:
        s.send(paste('echo "123" | bat -'))
        s.line("EDIT", 2, "bat -")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.conn.sendall(apply(2, 5, "-language="))
        s.expect("HIDE", 3)
        s.check('echo "123" | bat --language=')

    # Word completion also preserves later arguments in the same segment.
    with at_cursor("git sw", " main && echo ok") as s:
        s.send(NEXT)
        s.line("OPEN", 2, "git sw")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.conn.sendall(apply(2, 6, "itch"))
        s.expect("HIDE", 3)
        s.check("git switch main && echo ok", cursor=len("git switch"))

    with at_cursor("echo 中文 && bat ./样", "  | sort") as s:
        (s.home / "样 本.txt").touch()
        s.send(NEXT)
        s.line("OPEN", 2, "bat ./样", offer="FILES")
        s.reply("LIST", 2, "files")
        s.expect("FILES", 2, "样 本.txt")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("PICK", 2, 1)
        s.expect("HIDE", 3)
        completed = r"echo 中文 && bat ./样\ 本.txt"
        s.check(completed + "  | sort", cursor=len(completed))

    with at_cursor("echo before; bat -", " || echo after", mode="AUTO") as s:
        s.line("EDIT", 2, "bat -")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.conn.sendall(apply(2, 5, "-language="))
        s.expect("HIDE", 3)
        completed = "echo before; bat --language="
        s.check(completed + " || echo after", cursor=len(completed))

    # A stale result from an identical command in another segment must
    # never win, even while the second menu is waiting for its own result.
    with at_cursor("bat -", " && bat -") as s:
        s.send(NEXT)
        s.line("OPEN", 2, "bat -")
        s.reply("SHOW", 2)
        s.send(b"\x05")  # end-of-line
        s.expect("HIDE", 3)
        s.send(NEXT)
        s.line("OPEN", 4, "bat -")
        s.reply("SHOW", 4)
        s.send(ACCEPT)
        s.expect("ACCEPT", 4)
        s.conn.sendall(apply(2, 5, "stale") + apply(4, 5, "-help"))
        s.expect("HIDE", 5)
        s.check("bat - && bat --help")

    with at_cursor("bat ./missing", " && echo ok", lazy=True) as s:
        s.send(NEXT)
        s.line("OPEN", 2, "bat ./missing", offer="FILES")
        s.reply("CLOSE", 2)
        s.check("bat ./missingZ && echo ok", ["lazy-tab"], cursor=len("bat ./missingZ"))

    for before, after in (("git sw", " main"), ("git --token=hidden", " | sort"),
                          ("bat -", " && echo $(touch BAD)"), ("git --to", "ken=hidden && echo ok")):
        with at_cursor(before, after) as s:
            s.send(NEXT)
            s.check(before + after, ["native-tab"], cursor=len(before))
            assert not (s.home / "BAD").exists()
            assert not select.select([s.conn], [], [], .03)[0]

    for line in ("echo ok & bat -", "echo x | | bat -", "echo x >|bat -",
                 "echo ok && || bat -", "echo ok ; ; bat -", "echo ok && git --token=hidden",
                 "echo ok # | bat -", "echo x | echo 'test|bat -", 'echo "a|bat -',
                 r"echo a\|bat -", "echo $(touch BAD) | bat -", "echo ok | git --token=hidden"):
        with session(mode="TAB") as s:
            s.send(paste(line) + NEXT)
            s.check(line, ["native-tab"])
            assert not (s.home / "BAD").exists()
            assert not select.select([s.conn], [], [], .03)[0]


def aliases():
    # The echoed command remains exactly what the user typed. Only the query
    # into the catalog sees the fixed prefix and its different cursor offset.
    for name, target, arg, suffix in (
        ("g", "git", "sw", "itch"),
        ("gst", "git status", "--sh", "ort"),
        ("my-tool", "docker compose up", "--det", "ach"),
        ("repos", "helm repo update", "--ti", "meout="),
        ("longgit", "git", "sw", "itch"),
        ("ls", "eza --icons -A", "--sort=si", "ze"),
        ("ll", "eza --icons -lA --git --time-style=relative --hyperlink --color-scale=size", "--sort=si", "ze"),
        ("tree", "eza --icons --tree --level=2 -A", "--time mo", "dified"),
        ("cat", "bat --paging=never", "--co", "lor="),
    ):
        with session(mode="TAB", extra=f"; alias {name}='{target}'".encode()) as s:
            text, query = name + " " + arg, re.sub(r"=[^ ]+", "=1", target) + " " + arg
            s.send(paste(text) + NEXT)
            s.line("OPEN", 2, query)
            s.reply("SHOW", 2)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.conn.sendall(apply(2, len(text), "wrong") + apply(2, len(query), suffix))
            s.expect("HIDE", 3)
            s.check(text + suffix)

    with session(extra=b"; alias g=git") as s:
        s.send(paste("g switch 中文"))
        s.line("EDIT", 2, "git switch 中文")
        s.reply("SHOW", 2)
        s.send(NEXT)
        s.expect("NEXT", 2)
        s.send(b"x")
        s.line("FILTER", 3, "git switch 中文x", explicit=False)
        s.reply("SHOW", 3)
        s.send(ACCEPT)
        s.expect("ACCEPT", 3)
        s.conn.sendall(apply(3, len("git switch 中文x"), "yz"))
        s.expect("HIDE", 4)
        s.check("g switch 中文xyz")

    with session(mode="TAB", extra=b"; alias ls='eza --icons -A'") as s:
        s.send(paste("ls ./sample") + NEXT)
        s.line("OPEN", 2, "eza --icons -A ./sample", offer="FILES")
        s.reply("CLOSE", 2)
        s.check("ls ./sample", ["native-tab"])
        s.send(CLEAR + paste("ls --unknown") + NEXT)
        s.line("OPEN", 3, "eza --icons -A --unknown")
        s.reply("CLOSE", 3)
        s.check("ls --unknown", ["native-tab", "native-tab"])

    # Each hop inserts its defaults before the outer alias's arguments.
    # Only the literal command path and masked option values go to AIME.
    with session(mode="TAB", extra=b"; alias ls='ls -A' myls='ls -l' "
                 b"base='docker compose' wrapper='base up' custom='wrapper --scale=blue'") as s:
        s.send(paste("myls -") + NEXT)
        s.line("OPEN", 2, "ls -A -l -")
        s.reply("CLOSE", 2)
        s.check("myls -", ["native-tab"])
        s.send(CLEAR + paste("custom --det") + NEXT)
        query = "docker compose up --scale=1 --det"
        s.line("OPEN", 3, query)
        s.reply("SHOW", 3)
        s.send(ACCEPT)
        s.expect("ACCEPT", 3)
        s.conn.sendall(apply(3, len(query), "ach"))
        s.expect("HIDE", 4)
        s.check("custom --detach", ["native-tab"])

    # An edit to an intermediate alias must invalidate an already open menu.
    with session(mode="TAB", extra=b"; alias g=inner inner=git; swap() { alias inner='git status' }; "
                 b"zle -N swap; bindkey '^XR' swap") as s:
        s.send(paste("g sw") + NEXT)
        s.line("OPEN", 2, "git sw")
        s.reply("SHOW", 2)
        s.send(b"\x18R")
        s.expect("HIDE", 3)
        s.conn.sendall(apply(2, 6, "itch"))
        s.check("g sw")

    # Change one alias repeatedly inside a single prompt, without re-sourcing.
    extra = (b"; edit_alias() { case $KEYS in *A) alias mycli='go mod' ;; "
             b"*B) alias mycli='brew' ;; *C) unalias mycli ;; esac }; zle -N edit_alias; "
             b"bindkey '^XA' edit_alias '^XB' edit_alias '^XC' edit_alias")
    with session(mode="TAB", extra=extra) as s:
        s.send(b"\x18A" + paste("mycli ti") + NEXT)
        s.line("OPEN", 2, "go mod ti")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.conn.sendall(apply(2, 9, "dy"))
        s.expect("HIDE", 3)
        s.check("mycli tidy")
        s.send(CLEAR + b"\x18B" + paste("mycli ins") + NEXT)
        s.line("OPEN", 4, "brew ins")
        s.reply("SHOW", 4)
        s.send(ACCEPT)
        s.expect("ACCEPT", 4)
        s.conn.sendall(apply(4, 8, "tall"))
        s.expect("HIDE", 5)
        s.check("mycli install")
        s.send(CLEAR + b"\x18C" + paste("mycli ins") + NEXT)
        s.check("mycli ins", ["native-tab"])
        assert not select.select([s.conn], [], [], .05)[0]

    # No alias code or private fixed arguments may be evaluated or forwarded.
    unsafe = (b"; alias loop=chain chain=loop recursive=recursive "
              b"bad='git $(touch ./unsafe)' pipe='git | cat' redir='git > unsafe' "
              b"private='git -C other' login='curl -u sample' env='git --git-dir=/other' "
              b"quoted='git \"status\"' token='git --token=abc' "
              b"complex='git status ' unknown='aime-not-a-command' hidden='git checkout private' "
              b"c=curl; alias -g globalalias=git")
    with session(mode="TAB", extra=unsafe) as s:
        for name in ("chain", "recursive", "bad", "pipe", "redir", "private", "login",
                     "env", "complex", "unknown", "hidden", "globalalias", "quoted", "token"):
            s.send(paste(name + " --") + NEXT + CLEAR)
            while select.select([s.shell.fd], [], [], .01)[0]:
                os.read(s.shell.fd, 8192)
        s.send(paste("c -u who:sample --") + NEXT)
        s.check("c -u who:sample --", ["native-tab"] * 15)
        assert not (s.home / "unsafe").exists()
        assert not select.select([s.conn], [], [], .05)[0]


def command_names():
    # No compinit, catalog entry or shell restart is needed for a new name.
    # The fake service gets display rows, never the prefix, PWD or alias body.
    extra = (b'; path=("$HOME/tool [bin]" $path); zxfn() { touch BAD }; '
             b'alias zxalias="echo private-value" zxdup="touch BAD"')
    with session(mode="TAB", extra=extra) as s:
        directory = s.home / "tool [bin]"
        directory.mkdir()
        for name in ("bat", "zxdup", "zxapp", "zx with spaces", "zx$(touch BAD)", "zx;bad", "zxnoexec"):
            path = directory / name
            path.write_text('#!/bin/sh\ntouch "$HOME/BAD"\n')
            if name != "zxnoexec":
                path.chmod(0o755)
        (directory / "zxdir").mkdir()
        (directory / "zxlink").symlink_to("zxapp")
        s.send(b"ba")
        s.check("ba")
        assert not select.select([s.conn], [], [], .03)[0]
        s.send(NEXT)
        s.expect("OPEN", 2, 0, "/", "", "BARE", "ZSH")
        s.reply("QUERY", 2, "words")
        assert s.stream.readline().decode().rstrip("\n").split("\t")[:4] == ["ARGS", "2", "bat", "命令"]
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("ARG", 1, 1)
        s.reply("ARG", 2, 99)
        s.conn.sendall(apply(2, 0, "wrong"))
        s.reply("ARG", 2, 1)
        s.expect("HIDE", 3)
        s.check("bat")
        s.send(NEXT)
        s.line("OPEN", 4, "bat ", offer="BARE")
        s.reply("LIST", 4, "files")
        assert s.stream.readline().startswith(b"FILES\t4\t")
        s.reply("SHOW", 4)
        s.send(b"\x1b")
        s.expect("HIDE", 5)

        s.send(CLEAR + b"zx" + NEXT)
        s.expect("OPEN", 6, 0, "/", "", "BARE", "ZSH")
        s.reply("QUERY", 6, "words")
        rows = ("zxfn", "函数", "zxapp", "命令", "zxdup", "别名", "zxlink", "命令", "zxalias", "别名")
        s.expect("ARGS", 6, *rows)
        s.reply("SHOW", 6)
        (directory / "zxapp").unlink()  # Only the next Tab refreshes the snapshot.
        s.send(b"a")
        s.expect("FILTER", 7, 0, "/", "", "BARE", "ZSH")
        s.expect("ARGS", 7, "zxapp", "命令", "zxalias", "别名")
        s.reply("SHOW", 7)
        s.send(b"\x7f")
        s.expect("FILTER", 8, 0, "/", "", "BARE", "ZSH")
        s.expect("ARGS", 8, *rows)
        s.reply("SHOW", 8)
        s.send(ACCEPT)
        s.expect("ACCEPT", 8)
        s.reply("ARG", 8, 3)
        s.expect("HIDE", 9)
        s.check("zxdup")
        assert not (s.home / "BAD").exists()

    with session(mode="AUTO") as s:
        s.send(b"ec")
        s.check("ec")
        assert not select.select([s.conn], [], [], .03)[0]
        s.send(NEXT)
        s.expect("OPEN", 2, 0, "/", "", "BARE", "ZSH")
        s.reply("QUERY", 2, "words")
        assert "echo\t内置命令" in s.stream.readline().decode()
        s.reply("SHOW", 2)
        s.send(b"\x1b")
        s.expect("HIDE", 3)
        s.check("ec")

    with session(mode="TAB", lazy=True) as s:
        s.send(b"zxnomatches" + NEXT)
        s.expect("OPEN", 2, 0, "/", "", "BARE", "ZSH")
        s.reply("QUERY", 2, "words")
        s.expect("ARGS", 2)
        s.reply("CLOSE", 2)
        s.check("zxnomatchesZ", ["lazy-tab"])


def path_pages():
    # Register a function only after sourcing AIME. No invocation, no command
    # or argument text on the wire, and no static catalog entries for it.
    extra = (b"; myfilecommand() { touch BAD }; alias quickfile=myfilecommand; "
             b"typeset -gA _comps=( [myhosttool]=_hosts [ssh]=_ssh ); myhosttool() { touch BAD }")
    with session(mode="TAB", extra=extra) as s:
        (s.home / "example.txt").touch()
        rev = 1
        for arg in ("myfilecommand ex", "quickfile ex", "myhosttool ./ex", "/bin/cat ex"):
            s.send(CLEAR + paste(arg) + NEXT)
            rev += 1
            s.expect("OPEN", rev, 0, "/", "", "FILES")
            s.reply("LIST", rev, "files")
            s.expect("FILES", rev, "example.txt")
            s.reply("SHOW", rev)
            s.send(ACCEPT)
            s.expect("ACCEPT", rev)
            s.reply("PICK", rev, 1)
            rev += 1
            s.expect("HIDE", rev)
            s.check(arg + "ample.txt")
        s.send(CLEAR + paste("myhosttool ex") + NEXT)
        s.check("myhosttool ex", ["native-tab"])
        assert not (s.home / "BAD").exists()
        assert not select.select([s.conn], [], [], .03)[0]

    for line in ("bat", "bat "):
        with session(mode="TAB") as s:
            s.send(paste(line) + NEXT)
            s.line("OPEN", 2, "bat ", offer="BARE" if line == "bat" else "PATHS")
            s.reply("LIST", 2, "files")
            s.expect("FILES", 2, "Library/")
            s.reply("SHOW", 2)
            s.send(b"\x1b[Z")
            s.expect("PAGE", 2)
            s.check(line)
            s.send(ACCEPT)
            s.expect("ACCEPT", 2)
            s.conn.sendall(apply(2, 4, "--language="))
            s.expect("HIDE", 3)
            s.check("bat --language=")


def dynamic_arguments():
    # Load compinit after AIME, as a lazy plugin would. Keep the native Tab
    # spy in main, with a compadd wrapper that must survive each query.
    extra = (
        b"; autoload -Uz compinit; compinit -D; bindkey '^I' native-tab; "
        b"compadd() { print replaced >> $HOME/leaked; builtin compadd \"$@\" }; "
        b"livecli() { touch BAD }; alias quickcli=livecli; "
        b"_livecli() { print call >> $HOME/count; "
        b"_arguments '--dynamic-color[Color]' '--dynamic-view[View]' '--mode=[Mode]:mode:(blue green)' }; "
        b"compdef _livecli livecli; "
        b"_actioncli() { local -a cmds=('publish:Publish project' 'pull:Pull changes'); "
        b"_describe -t commands command cmds }; compdef _actioncli actioncli; "
        b"_modecli() { _arguments '1:command:(publish inspect)' '--mode=[Mode]:mode:(blue green)' }; "
        b"compdef _modecli modecli; alias livepublish='modecli publish'; "
        b"_hostcli() { if [[ $PREFIX == -* ]]; then compadd -- --help; "
        b"else local curtag=hosts; compadd -- localmachine; fi }; compdef _hostcli hostcli; "
        b"_rawcli() { compadd -- '--bad;word' '--bad|name' '--literal$(touch BAD)' --good }; "
        b"compdef _rawcli rawcli; _slowcli() { sleep 3; compadd -- --late }; compdef _slowcli slowcli"
    )
    with at_cursor("echo 中文 && livecli --dy", "view file.txt || echo ok", extra=extra) as s:
        s.send(NEXT)
        s.expect("OPEN", 2, 0, "/", "", "PATHS", "ZSH")
        s.reply("QUERY", 2, "words")
        s.expect("ARGS", 2, "--dynamic-view", "View")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("ARG", 2, 1)
        s.expect("HIDE", 3)
        completed = "echo 中文 && livecli --dynamic-view"
        s.check(completed + " file.txt || echo ok", cursor=len(completed))

    with session(mode="TAB", extra=extra) as s:
        current = "quickcli --dy"
        s.send(paste(current))
        s.check(current)
        s.send(NEXT)
        s.expect("OPEN", 2, 0, "/", "", "PATHS", "ZSH")
        assert not (s.home / "count").exists()
        s.reply("QUERY", 2, "words")
        s.expect("ARGS", 2, "--dynamic-color", "Color", "--dynamic-view", "View")
        s.reply("SHOW", 2)
        s.send(paste("namic-v"))
        s.expect("FILTER", 3, 0, "/", "", "PATHS", "ZSH")
        s.expect("ARGS", 3, "--dynamic-view", "View")
        s.reply("SHOW", 3)
        s.send(b"\x7f")
        s.expect("FILTER", 4, 0, "/", "", "PATHS", "ZSH")
        s.expect("ARGS", 4, "--dynamic-color", "Color", "--dynamic-view", "View")
        assert (s.home / "count").read_text().splitlines() == ["call"]
        s.reply("SHOW", 4)
        s.send(ACCEPT)
        s.expect("ACCEPT", 4)
        s.conn.sendall(frame("ARG", 3, 1) + frame("ARG", 4, 3) + apply(4, 0, "wrong") + frame("ARG", 4, 2))
        s.expect("HIDE", 5)
        s.check("quickcli --dynamic-view")
        rev = 5
        for prompt, value, label, expected in [
            ("livecli --mo", "--mode=", "Mode", "livecli --mode="),
            ("livecli --mode=bl", "blue", "", "livecli --mode=blue"),
            ("livecli --mode gr", "green", "", "livecli --mode green"),
            ("actioncli pub", "publish", "Publish project", "actioncli publish"),
            ("modecli pu", "publish", "", "modecli publish"),
            ("livepublish --mode=g", "green", "", "livepublish --mode=green"),
            ("hostcli --h", "--help", "", "hostcli --help"),
            ("rawcli --", "--good", "", "rawcli --good"),
        ]:
            s.send(CLEAR + paste(prompt) + NEXT)
            rev += 1
            s.expect("OPEN", rev, 0, "/", "", "PATHS", "ZSH")
            s.reply("QUERY", rev, "words")
            s.expect("ARGS", rev, value, label)
            s.reply("SHOW", rev)
            s.send(ACCEPT)
            s.expect("ACCEPT", rev)
            s.reply("ARG", rev, 1)
            rev += 1
            s.expect("HIDE", rev)
            s.check(expected)
            while select.select([s.shell.fd], [], [], .01)[0]:
                os.read(s.shell.fd, 8192)
        for i, prompt in enumerate(["livecli --missing", "slowcli --", "hostcli "], 1):
            s.send(CLEAR + paste(prompt) + NEXT)
            rev += 1
            s.expect("OPEN", rev, 0, "/", "", "PATHS", "ZSH")
            s.reply("QUERY", rev, "words")
            s.expect("ARGS", rev)
            s.reply("CLOSE", rev)
            s.check(prompt, ["native-tab"] * i)
        s.send(CLEAR + paste("livecli --token=private --dy") + NEXT)
        s.check("livecli --token=private --dy", ["native-tab"] * 4)
        assert not select.select([s.conn], [], [], .03)[0]
        assert not (s.home / "BAD").exists() and not (s.home / "leaked").exists()

    # Auto-mode edits and an unsolicited QUERY must never invoke compdef.
    with session(extra=extra + b"; compdef _livecli bat") as s:
        s.send(paste("bat --dy"))
        s.line("EDIT", 2, "bat --dy")
        s.reply("QUERY", 2, "words")
        s.check("bat --dy")
        assert not (s.home / "count").exists()
        assert not select.select([s.conn], [], [], .03)[0]


def paths():
    # Only the shell may choose insertion text. A stale/out-of-range pick or
    # a generic APPLY cannot replace the locally quoted suffix.
    with session(mode="TAB", extra=b"; alias view='bat -n'") as s:
        directory = s.home / "example dir"
        directory.mkdir()
        (directory / "中文 文件.txt").touch()
        (directory / "bad\tname").touch()
        s.send(paste("view ex") + NEXT)
        s.line("OPEN", 2, "bat -n ex")
        s.reply("LIST", 2, "files")
        s.expect("FILES", 2, "example dir/")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("PICK", 1, 1)
        s.reply("PICK", 2, 99)
        s.conn.sendall(apply(2, len("bat -n ex"), "wrong"))
        s.reply("PICK", 2, 1)
        s.line("FILTER", 3, "bat -n example_dir/")
        s.reply("LIST", 3, "files")
        s.expect("FILES", 3, "中文 文件.txt")
        s.reply("SHOW", 3)
        s.send(ACCEPT)
        s.expect("ACCEPT", 3)
        s.reply("PICK", 3, 1)
        s.expect("HIDE", 4)
        s.check(r"view example\ dir/中文\ 文件.txt")

    with session(mode="TAB", lazy=True) as s:
        (s.home / "fixture").mkdir()
        (s.home / "fixture.txt").touch()
        s.send(paste("cd ~/fix") + NEXT)
        s.line("OPEN", 2, "cd ./fix", offer="FILES")
        s.reply("LIST", 2, "directories")
        s.expect("FILES", 2, "fixture/")
        s.reply("SHOW", 2)
        s.send(b"\x1b")
        s.expect("HIDE", 3)
        s.check("cd ~/fix")
        s.send(CLEAR + paste("bat ./missing") + NEXT)
        s.line("OPEN", 4, "bat ./missing", offer="FILES")
        s.reply("LIST", 4, "files")
        s.expect("FILES", 4)
        s.reply("CLOSE", 4)
        s.check("bat ./missingZ", ["lazy-tab"])

    with session(mode="TAB") as s:
        (s.home / "lit$(touch BAD);x").touch()
        s.send(paste("bat lit") + NEXT)
        s.line("OPEN", 2, "bat lit")
        s.reply("LIST", 2, "files")
        s.expect("FILES", 2, "lit$(touch BAD);x")
        s.reply("SHOW", 2)
        s.send(ACCEPT)
        s.expect("ACCEPT", 2)
        s.reply("PICK", 2, 1)
        s.expect("HIDE", 3)
        s.check(r"bat lit\$\(touch\ BAD\)\;x")
        assert not (s.home / "BAD").exists()

    # Never enumerate just because an automatic preview was already open.
    with session() as s:
        s.send(paste("bat -"))
        s.line("EDIT", 2, "bat -")
        s.reply("SHOW", 2)
        s.send(DOWN)
        s.expect("NEXT", 2)
        s.send(b"\x7f")
        s.line("FILTER", 3, "bat ", explicit=False)
        s.reply("LIST", 3, "files")
        s.reply("CLOSE", 3)
        s.check("bat ")
        assert not select.select([s.conn], [], [], .03)[0]
        s.send(NEXT)
        s.line("OPEN", 4, "bat ")
        s.reply("LIST", 4, "files")
        assert s.stream.readline().startswith(b"FILES\t4\t")
        s.reply("CLOSE", 4)
        s.check("bat ", ["native-tab"])


def fallback():
    # Tab can arrive while a typed character is still filtering the list.
    # A missing or late result must go back to the user's original Tab once.
    for reply in (True, False):
        with session() as s:
            s.open()
            s.send(b"x")
            s.line("FILTER", 4, "git stax")
            s.send(NEXT)
            if reply:
                time.sleep(.02)
                s.reply("CLOSE", 4)
            s.check("git stax", ["native-tab"])

    with session() as s:
        s.send(paste("git sw"))
        s.line("EDIT", 2, "git sw")
        s.send(ACCEPT + UP + DOWN)
        s.check("git sw", ["native-enter", "native-up", "native-down"])

    with session() as s:
        s.open()
        s.check("git sta")
        s.reply("CLOSE", 3)
        time.sleep(.05)
        s.send(ACCEPT)
        s.check("git sta", ["native-enter"])

    for lazy in (False, True):
        with session(lazy=lazy) as s:
            if lazy:
                assert "native-tab" in (s.home / "original").read_text()
            text = "git xyz"
            s.send(paste(text))
            s.line("EDIT", 2, text)
            s.send(NEXT)
            s.line("OPEN", 3, text)
            s.reply("CLOSE", 3)
            if lazy:
                text += "Z"
                s.line("EDIT", 4, text)
            s.send(UP + DOWN + ACCEPT)
            s.check(text, ["lazy-tab" if lazy else "native-tab", "native-up", "native-down", "native-enter"])

    with session() as s:
        s.send(paste("git sta"))
        s.line("EDIT", 2, "git sta")
        s.send(NEXT)
        s.line("OPEN", 3, "git sta")
        s.expect("HIDE", 4)  # No service response.
        s.check("git sta", ["native-tab"])
        s.reply("SHOW", 3)  # Stale response cannot reclaim the keyboard.
        s.send(ACCEPT)
        s.check("git sta", ["native-tab", "native-enter"])

    with session() as s:
        s.open()
        s.send(ACCEPT)
        s.expect("ACCEPT", 3)
        s.expect("HIDE", 4)
        s.check("git sta")  # A timeout must never submit the line.
        s.conn.sendall(apply(3, 7, "tus"))
        s.check("git sta")

    with session() as s:
        s.open()
        s.check("git sta")
        s.conn.shutdown(socket.SHUT_RDWR)
        time.sleep(.05)
        s.send(NEXT + UP + DOWN + ACCEPT)
        s.check("git sta", ["native-tab", "native-up", "native-down", "native-enter"])


def integrity():
    with session(mode="TAB", extra=b"; _aime_commands[mysql]=1; _aime_commands[redis-cli]=1; "
                 b"alias db=mysql cache=redis-cli") as s:
        for text in ("mysql -ptest --", "db -h local -p test --", "cache -a local --", "redis-cli -n 1 -a test --"):
            s.send(paste(text) + NEXT + CLEAR)
        s.send(paste("db --port=3306 --") + NEXT)
        s.line("OPEN", 2, "mysql --port=3306 --")
        s.reply("CLOSE", 2)
        s.check("db --port=3306 --", ["native-tab"] * 5)

    with session() as s:
        s.send(paste("git 中文x"))
        s.line("EDIT", 2, "git 中文x")
        s.conn.sendall(apply(2, 7, "bad"))  # Unsolicited.
        s.send(LEFT)
        s.line("EDIT", 3, "git 中文x", 6)
        s.reply("SHOW", 2)
        s.send(b"b")
        s.line("EDIT", 4, "git 中文bx", 7)
        s.check("git 中文bx", cursor=7)

    for suffix in ("a;b", "$(date)", "a b", "a  ", "x\ty", "x\r", "x\\", "'x'", "x" * 257):
        with session() as s:
            s.open()
            s.send(ACCEPT)
            s.expect("ACCEPT", 3)
            s.conn.sendall(apply(3, 7, suffix))
            s.check("git sta")

    with session() as s:
        for private in ("echo hello", "FOO=x git status", "git --ToKen=hidden", "git private_key",
                        "curl -u local:sample --", "curl --silent -H sample", "curl --data payload",
                        "http -a local:sample", "wget --post-data=sample", "helm --set name=value",
                        "terraform -var=a=b", "python -c example", "python3 -c example", "node -e example",
                        "docker login -p hidden", "docker exec -e FOO=x", "git -c user.name=x",
                        "git config user.name", "kubectl config set-cluster", "git " + "0a" * 16,
                        "git https://example.com", "git user@host", "git status & cat", "git a\nb",
                        "git $HOME", "git \"quoted\"", "git " + "字字/" * 320):
            s.send(paste(private) + NEXT + CLEAR)
            while select.select([s.shell.fd], [], [], .02)[0]:
                os.read(s.shell.fd, 8192)
        s.send(paste("kubectl get "))
        s.line("EDIT", 2, "kubectl get ")
        s.send(CLEAR)
        s.expect("HIDE", 3)


if __name__ == "__main__":
    entry_points()
    reload_integration()
    selection()
    redraws()
    manual()
    inside_word()
    quoted_paths()
    split_escaped_space()
    split_escaped_symbols()
    directory_components()
    empty_directory_component()
    command_segments()
    aliases()
    command_names()
    path_pages()
    dynamic_arguments()
    paths()
    fallback()
    integrity()
    print("Terminal completion ZLE selection, native fallback and editing checks passed")
