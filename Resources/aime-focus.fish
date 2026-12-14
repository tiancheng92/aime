# Optional fish 4+ integration. Source this file from the installed AIME bundle.
status is-interactive; or return 0
test -t 0; and test -t 1; and test "$TERM" != dumb; or return 0
string match -qr '^[0-3]\.' -- "$version"; and return 0
functions -q __aime_focus_start; and return 0

set -l helper (path dirname -- (path resolve -- (status filename)))/../Helpers/aime-focus
test -x "$helper"; or return 0

# fish translates CSI I/O into native events, so no key bindings need to change.
# Leave reporting to fish under tmux and in 4.3.0/4.3.1, which enabled it everywhere.
function __aime_focus_start --on-event fish_prompt --inherit-variable helper
    set -q __aime_focus_armed; and return
    test -x "$helper"; or return
    test -S "$HOME/Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/focus.sock"; or return
    if set -q TMUX; or string match -qr '^4\.3\.[01]($|[-.])' -- "$version"
        set -g __aime_focus_armed native
    else
        printf '\e[?1004h' >/dev/tty 2>/dev/null; or return
        set -g __aime_focus_armed requested
    end
end

function __aime_focus_stop --on-event fish_preexec --on-event fish_exit
    set -q __aime_focus_armed; or return
    if test "$__aime_focus_armed" = requested
        printf '\e[?1004l' >/dev/tty 2>/dev/null
    end
    set -eg __aime_focus_armed
end

# Keep the two nonblocking sends ordered. Never forward event arguments or shell text.
function __aime_focus_in --on-event fish_focus_in --inherit-variable helper
    set -q __aime_focus_armed; and test -x "$helper"; and command "$helper" IN </dev/null >/dev/null 2>&1
end
function __aime_focus_out --on-event fish_focus_out --inherit-variable helper
    set -q __aime_focus_armed; and test -x "$helper"; and command "$helper" OUT </dev/null >/dev/null 2>&1
end
