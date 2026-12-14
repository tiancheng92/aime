# Optional. Source at the end of ~/.bashrc, after configuring Readline.
# The helper receives one literal event. No command text or open pipe is shared.
[[ $- == *i* && -o emacs && -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] || return 0
declare -F __aime_bash_prompt >/dev/null && return 0

__aime_bash_install() {
    local dir helper legacy=0 bindings key prompt action count=0 LC_ALL=C
    dir=${BASH_SOURCE[0]%/*}
    [[ $dir != "${BASH_SOURCE[0]}" ]] || dir=.
    helper=$(CDPATH= cd -P -- "$dir/../Helpers" && printf '%s/aime-focus' "$PWD") || return 0
    [[ -x $helper && -z $(trap -p EXIT) ]] || return 0
    prompt=$(declare -p PROMPT_COMMAND 2>/dev/null) || prompt=
    case $prompt in 'declare -r'*|'declare -A'*|'declare -ar'*) return 0 ;; esac
    if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
        legacy=1
    else
        shopt -q promptvars || return 0
        [[ $(declare -p PS0 2>/dev/null) != 'declare -r'* ]] || return 0
    fi

    bindings=$(bind -p && bind -s) || return 0
    if (( !legacy )); then
        bindings+=$'\n'$(bind -X) || return 0
    fi
    # Check each binding separately. Old Readline prints ESC prefixes as \M-.
    while IFS=' ' read -r key action; do
        case $key in
            '"\e[I'*|'"\e[O'*|'"\M-[I'*|'"\M-[O'*) return 0 ;;
        esac
        (( legacy )) || continue
        case $key in
            '"\C-x\C-]'*|'"\C-x\C-^'*|'"\C-x\C-_'*|'"\C-x\C-a'*|'"\C-x\C-b'*|'"\C-x\C-n'*) return 0 ;;
        esac
        case "$key $action" in
            '"\C-m": accept-line'|'"\C-j": accept-line'|'"\C-o": operate-and-get-next'|\
            '"\C-x\C-e": edit-and-execute-command') count=$((count+1)) ;;
            *'": accept-line'|*'": operate-and-get-next'|*'": edit-and-execute-command') return 0 ;;
        esac
    done <<< "$bindings"
    (( !legacy || count == 4 )) || return 0

    __aime_bash_helper=$helper
    __aime_bash_legacy=$legacy
    __aime_bash_stop=
    __aime_bash_wrapped=0
    __aime_bash_off() {
        if [[ -n $__aime_bash_stop ]]; then
            printf '%s' "$__aime_bash_stop" > /dev/tty
            __aime_bash_stop=
        fi
    }
    # Bash 3.2 has no PS0. Run the stop widget before each stock way to
    # submit a line, including subshells which bypass a DEBUG trap. Restore
    # the original keys while offline, leaving any later user changes alone.
    __aime_bash_accept_keys() {
        local key target action mapping current
        if [[ $1 == on ]]; then
            current=$(bind -m emacs-standard -p)
        else
            current=$(bind -m emacs-standard -s)
        fi
        for key in '\C-m' '\C-j' '\C-o' '\C-x\C-e'; do
            case $key in
                '\C-o') target=b; action=operate-and-get-next ;;
                '\C-x\C-e') target=n; action=edit-and-execute-command ;;
                *) target=a; action=accept-line ;;
            esac
            mapping="\"$key\": \"\\C-x\\C-_\\C-x\\C-$target\""
            if [[ $1 == on ]]; then
                [[ $current == *"\"$key\": $action"* ]] || return 1
                bind -m emacs-standard "$mapping" || return 1
            elif [[ $current == *"$mapping"* ]]; then
                bind -m emacs-standard "\"$key\": $action"
            fi
        done
    }
    __aime_bash_reset() {
        local status=$?
        # Ctrl-C and blank lines can bypass the normal command hook.
        __aime_bash_off
        return "$status"
    }
    __aime_bash_prompt() {
        if [[ -o emacs && -x $__aime_bash_helper &&
              -S $HOME/Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/focus.sock ]]; then
            if (( __aime_bash_legacy && !__aime_bash_wrapped )); then
                if ! __aime_bash_accept_keys on; then
                    __aime_bash_accept_keys off
                    return 0
                fi
                __aime_bash_wrapped=1
            fi
            __aime_bash_stop=$'\e[?1004l'
            printf '\e[?1004h' > /dev/tty
        elif (( __aime_bash_wrapped )); then
            __aime_bash_accept_keys off
            __aime_bash_wrapped=0
        fi
    }
    __aime_bash_event() {
        # 3.2 emits a newline before every bind -x call. Return to the prompt
        # row for Readline's automatic redraw.
        if (( __aime_bash_legacy )); then printf '\e[A' > /dev/tty; fi
        case $1 in
            IN|OUT)
                if [[ -n $__aime_bash_stop ]]; then
                    "$__aime_bash_helper" "$1" </dev/null >/dev/null 2>&1 || __aime_bash_off
                fi ;;
            STOP) __aime_bash_off ;;
        esac
    }
    if (( legacy )); then
        bind -x '"\C-x\C-]":__aime_bash_event IN'
        bind -x '"\C-x\C-^":__aime_bash_event OUT'
        bind -x '"\C-x\C-_":__aime_bash_event STOP'
        bind '"\e[I":"\C-x\C-]"'
        bind '"\e[O":"\C-x\C-^"'
        bind '"\C-x\C-a":accept-line'
        bind '"\C-x\C-b":operate-and-get-next'
        bind '"\C-x\C-n":edit-and-execute-command'
    else
        bind -x '"\e[I":__aime_bash_event IN'
        bind -x '"\e[O":__aime_bash_event OUT'
        PS0='${__aime_bash_stop-}'"${PS0-}"
    fi
    trap '__aime_bash_off' EXIT
    if [[ $prompt == 'declare -a '* ]]; then
        PROMPT_COMMAND=(__aime_bash_reset "${PROMPT_COMMAND[@]}" __aime_bash_prompt)
    else
        PROMPT_COMMAND=$'__aime_bash_reset\n'"${PROMPT_COMMAND-}"$'\n''__aime_bash_prompt'
    fi
}
__aime_bash_install 2>/dev/null
unset -f __aime_bash_install
