# Source once at the end of an interactive .zshrc, after key bindings.
# The two legacy entry points request just their original integration.
[[ -o interactive && -o zle && -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] || return 0

# Report focus only while ZLE owns the terminal. A background prompt's
# READY does not imply focus. A busy focus binding must not disable completion.
() {
    emulate -L zsh
    [[ $1 != --aime-completion-only ]] || return 0
    # A previously sourced version already registered this widget. Refresh
    # its function without taking over bindings installed by other plugins.
    _aime_focus_key() {
        emulate -L zsh
        if (( ${+functions[_aime_edit_focus]} )); then _aime_edit_focus "$KEYS"; fi
        (( _aime_focus_fd >= 0 )) || return 0
        case $KEYS in
            $'\e[I') _aime_focus_send IN  || _aime_focus_finish ;;
            $'\e[O') _aime_focus_send OUT || _aime_focus_finish ;;
        esac
        return 0
    }
    (( ! ${+functions[_aime_focus_start]} )) || return 0
    zmodload zsh/net/socket zsh/system zsh/zselect 2>/dev/null || return 0
    (( ${+functions[add-zle-hook-widget]} )) || autoload -Uz +X add-zle-hook-widget || return 0

    # Never replace another integration's focus widgets or switch editing modes.
    local map seq
    for map in main emacs viins vicmd; do
        for seq in $'\e[I' $'\e[O'; do
            [[ $(bindkey -M "$map" "$seq") == *' undefined-key' ]] || return 0
        done
    done

    typeset -gi _aime_focus_fd=-1

    _aime_focus_send() {
        emulate -L zsh
        setopt localtraps
        trap '' PIPE
        local -a reply
        # Never wait for a busy receiver or send the command line.
        [[ $1 == (READY|IN|OUT|END) ]] &&
            zselect -t 0 -w $_aime_focus_fd &&
            syswrite -o $_aime_focus_fd -- "$1"$'\n' 2>/dev/null
    }

    _aime_focus_finish() {
        emulate -L zsh
        if (( _aime_focus_fd >= 0 )); then
            print -rn -- $'\e[?1004l' > /dev/tty
            _aime_focus_send END
            exec {_aime_focus_fd}>&-
            _aime_focus_fd=-1
        fi
        return 0
    }

    _aime_focus_start() {
        emulate -L zsh
        _aime_focus_finish
        local dir="$HOME/Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell"
        local sock="$dir/focus.sock" REPLY
        unsetopt multibyte
        (( ${#sock} <= 103 )) || return 0
        [[ -O $dir && ! -L $dir && -S $sock && -O $sock && ! -L $sock ]] || return 0
        zsocket "$sock" 2>/dev/null || return 0
        # zsocket's original descriptor would be inherited by commands launched
        # from other widgets (e.g. completions). Keep only a close-on-exec copy.
        sysopen -w -o cloexec,nonblock -u _aime_focus_fd "/dev/fd/$REPLY" 2>/dev/null
        exec {REPLY}>&-
        (( _aime_focus_fd >= 0 )) || return 0
        if _aime_focus_send READY; then
            print -rn -- $'\e[?1004h' > /dev/tty || _aime_focus_finish
        else
            exec {_aime_focus_fd}>&-
            _aime_focus_fd=-1
        fi
        return 0
    }

    zle -N _aime_focus_key
    for map in main emacs viins vicmd; do
        bindkey -M "$map" $'\e[I' _aime_focus_key $'\e[O' _aime_focus_key
    done
    add-zle-hook-widget line-finish _aime_focus_finish
    add-zle-hook-widget line-init _aime_focus_start
    # An earlier line-finish widget returning nonzero short-circuits ZLE hooks.
    # Don't leave focus reporting enabled while a command owns the PTY.
    autoload -Uz add-zsh-hook
    add-zsh-hook preexec _aime_focus_finish
    add-zsh-hook zshexit _aime_focus_finish
} "${1-}"

# Explicit text actions use their own per-prompt connection. Redraws only
# advertise a revision. Never send terminal output, history or a directory.
() {
    emulate -L zsh
    [[ $1 != --aime-(focus|completion)-only && -o multibyte ]] || return 0
    (( ! ${+functions[_aime_edit_start]} )) || return 0
    zmodload zsh/net/socket zsh/system zsh/zselect zsh/langinfo zsh/datetime 2>/dev/null || return 0
    [[ ${langinfo[CODESET]:u} == UTF-8 ]] || return 0
    (( ${+functions[add-zle-hook-widget]} )) || autoload -Uz +X add-zle-hook-widget || return 0
    autoload -Uz add-zsh-hook
    typeset -g _aime_edit_socket="$HOME/Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/edit.sock"
    typeset -gi _aime_edit_fd=-1 _aime_edit_rev=0 _aime_edit_cursor=0 _aime_edit_focused=1
    typeset -gi _aime_edit_live=0 _aime_edit_writable=0
    typeset -g _aime_edit_buffer='' _aime_edit_rx=''
    typeset -gF _aime_edit_retry=0

    _aime_edit_finish() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) || return 0
        if (( _aime_edit_fd >= 0 )); then
            zle -F $_aime_edit_fd 2>/dev/null
            exec {_aime_edit_fd}>&-
            _aime_edit_fd=-1
        fi
        _aime_edit_buffer='' _aime_edit_rx='' _aime_edit_cursor=0
        _aime_edit_rev=0 _aime_edit_live=0 _aime_edit_writable=0
        return 0
    }

    _aime_edit_send() {
        emulate -L zsh
        unsetopt multibyte
        setopt localtraps
        trap '' PIPE
        local -a reply
        local frame="$1"$'\n' written
        if ! { zselect -t 0 -w $_aime_edit_fd &&
               syswrite -o $_aime_edit_fd -c written -- "$frame" 2>/dev/null &&
               (( written == ${#frame} )); }; then
            _aime_edit_finish
        fi
        return 0
    }

    _aime_edit_focus() {
        case $1 in
            $'\e[O')
                _aime_edit_focused=0 _aime_edit_live=0 _aime_edit_writable=0 _aime_edit_buffer=''
                (( _aime_edit_fd < 0 )) || _aime_edit_send OUT ;;
            $'\e[I')
                if (( ! _aime_edit_focused )); then
                    _aime_edit_buffer=$BUFFER _aime_edit_cursor=$CURSOR _aime_edit_focused=1
                fi ;;
        esac
    }

    _aime_edit_connect() {
        emulate -L zsh
        local dir=${_aime_edit_socket:h} sock=$_aime_edit_socket REPLY
        unsetopt multibyte
        (( ${#sock} <= 103 )) || return 0
        [[ -O $dir && ! -L $dir && -S $sock && -O $sock && ! -L $sock ]] || return 0
        (( _aime_edit_retry = EPOCHREALTIME + 0.5 ))
        zsocket "$sock" 2>/dev/null || return 0
        sysopen -rw -o cloexec,nonblock -u _aime_edit_fd "/dev/fd/$REPLY" 2>/dev/null
        exec {REPLY}>&-
        (( _aime_edit_fd >= 0 )) || return 0
        # AIME may have been selected after line-init. Restore focus events
        # for this prompt too, without taking over another plugin's bindings.
        if (( ${+functions[_aime_focus_start]} )); then
            # The focus socket is send-only. Readability means the previous
            # listener closed while AIME was not the selected input source.
            local -a reply
            if (( _aime_focus_fd < 0 )) || zselect -t 0 -r $_aime_focus_fd; then
                _aime_focus_start
            fi
        fi
        zle -F -w $_aime_edit_fd zle-aime-edit-read || _aime_edit_finish
        return 0
    }

    _aime_edit_changed() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) || return 0
        # A focus-out during a listener restart can disable reporting before
        # the matching focus-in. A fresh prompt connection still requires
        # a new host key before the input method can use it.
        if (( ! _aime_edit_focused )); then
            (( _aime_edit_fd < 0 && _aime_focus_fd < 0 )) || return 0
            _aime_edit_focused=1
        fi
        [[ $CONTEXT == start ]] || return 0
        if (( _aime_edit_fd < 0 )); then
            (( EPOCHREALTIME >= _aime_edit_retry )) || return 0
            [[ -S $_aime_edit_socket ]] || return 0
            _aime_edit_connect
            (( _aime_edit_fd >= 0 )) || return 0
        fi
        [[ $BUFFER == "$_aime_edit_buffer" && $CURSOR == "$_aime_edit_cursor" ]] && return 0
        _aime_edit_buffer=$BUFFER _aime_edit_cursor=$CURSOR _aime_edit_live=1 _aime_edit_writable=0
        _aime_edit_send $'EDIT\t'"$((++_aime_edit_rev))"
    }

    _aime_edit_start() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) || return 0
        _aime_edit_finish
        _aime_edit_focused=1 _aime_edit_retry=0
        _aime_edit_changed
    }

    # Match both sides of the caret together before sending a line. Mirror
    # TerminalEditLine's size limit and allow ZWJ in emoji sequences.
    _aime_edit_safe() {
        setopt localoptions
        unsetopt multibyte
        (( ${#1} <= 1960 )) || return 1
        setopt multibyte
        local raw=${1//$'\u200d'/}
        local text=" ${raw:l} "
        [[ -n ${raw//[[:space:]]/} && $raw != *[[:cntrl:][:INVALID:][:INCOMPLETE:]$'\u2028\u2029']* &&
           $text != *(password|passwd|passphrase|token|secret|credential|authorization|bearer|cookie|sshpass)* &&
           $text != *((api|private|access)[-_\ ]#key|session[-_\ ]#id|密钥|密码|口令|令牌|凭据|私钥|验证码)* &&
           $text != *' '(sudo|su|ssh|mysql[a-z]#|mariadb|mongo|mongosh|redis-cli|valkey-cli|sqlcmd|curl|wget|login|auth|security|export|env|config|configure)' '* &&
           $text != *[-\ /].(env|ssh)* && $text != *[=@]* && $text != *:[^\ ]* &&
           $text != *' '-[puh]* &&
           $text != *' '--(auth|env|env-file|from-literal|user|username|header|pass|set|key|config|cert)[\ \"\']* &&
           $text != *(sk-|gh[pousr]_|github_pat_|xox[baprs]-|akia|asia|aiza|eyj)[a-z0-9_-](#c8,)* &&
           $text != *[a-z0-9_+/-](#c32,)* && $text != *[a-f0-9](#c16,)* && $text != *[0-9](#c8,)* ]]
    }

    _aime_edit_request() {
        local rev=$2 id=$3
        (( _aime_edit_focused && _aime_edit_live )) || return 1
        [[ $rev == "$_aime_edit_rev" && $BUFFER == "$_aime_edit_buffer" && $CURSOR == "$_aime_edit_cursor" &&
           $CONTEXT == start && -z $PREBUFFER && ${langinfo[CODESET]:u} == UTF-8 &&
           $KEYMAP == (main|emacs|viins|zle-aime-tab|zle-aime-menu) && ${_aime_menu:-0} == 0 &&
           ${REGION_ACTIVE:-0} == 0 && ${#BUFFER} -lt 2048 ]] || return 1
        if [[ $1 == READ && $# == 3 ]]; then
            _aime_edit_safe "$BUFFER" || return 1
            local text=$'TEXT\t'"$rev"$'\t'"$id"$'\t'"$LBUFFER"$'\t'"$RBUFFER"
            unsetopt multibyte
            (( ${#text} < 2048 )) || return 1
            _aime_edit_writable=1
            _aime_edit_send "$text"
            return 0
        fi
        # Numeric fields are untrusted. Never use them in an arithmetic
        # expression or array offset until after validating every digit.
        [[ $1 == WRITE && $# == 7 && $_aime_edit_writable == 1 &&
           $4 == (0|[1-9][0-9]#) && $5 == [1-9][0-9]# && ${#4} -le 4 && ${#5} -le 4 &&
           $7 == [1-9][0-9](#c12) && -n $6 ]] || return 1
        local -i start=$4 end=$(( $4 + $5 ))
        (( end <= ${#BUFFER} )) || return 1
        local updated=${BUFFER:0:$start}$6${BUFFER:$end}
        _aime_edit_safe "$updated" || return 1
        local -i position=$(( start + ${#6} ))
        # Do not replay a queued write when a busy ZLE widget finally returns.
        (( EPOCHREALTIME * 1000 < $7 )) || return 1
        BUFFER=$updated CURSOR=$position
        _aime_edit_buffer=$BUFFER _aime_edit_cursor=$CURSOR
        _aime_edit_send $'DONE\t'"$((++_aime_edit_rev))"$'\t'"$id"
        zle -R
        return 0
    }

    _aime_edit_reply() {
        emulate -L zsh
        setopt extendedglob multibyte
        local -a fields=("${(@ps:\t:)1}")
        [[ $fields[3] == [1-9][0-9]# && ${#fields[3]} -le 10 ]] || return 0
        _aime_edit_request "${fields[@]}" || _aime_edit_send $'DENY\t'"$fields[3]"
    }

    _aime_edit_read() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) && [[ $1 == "$_aime_edit_fd" ]] || return 0
        local chunk frame
        unsetopt multibyte
        if ! sysread -i "$1" -s 2048 -t 0 chunk 2>/dev/null; then
            _aime_edit_finish
            return 0
        fi
        _aime_edit_rx+=$chunk
        while [[ $_aime_edit_rx == *$'\n'* ]]; do
            frame=${_aime_edit_rx%%$'\n'*}
            _aime_edit_rx=${_aime_edit_rx#*$'\n'}
            (( ${#frame} < 2048 )) || { _aime_edit_finish; return 0; }
            _aime_edit_reply "$frame"
        done
        (( ${#_aime_edit_rx} < 2048 )) || _aime_edit_finish
        return 0
    }

    local action
    for action in read start changed finish; do
        zle -N "zle-aime-edit-$action" "_aime_edit_$action"
    done
    add-zle-hook-widget line-init zle-aime-edit-start
    add-zle-hook-widget line-pre-redraw zle-aime-edit-changed
    add-zle-hook-widget line-finish zle-aime-edit-finish
    add-zsh-hook preexec _aime_edit_finish
    add-zsh-hook zshexit _aime_edit_finish
} "${1-}"

# AIME sees simple, supported command lines only while listening locally.
[[ ${1-} != --aime-focus-only && -o multibyte ]] || return 0

() {
    emulate -L zsh
    # Bump when the shell integration or its catalog changes. Older scripts
    # had no revision and used the mere presence of a widget as a guard.
    local revision=12
    [[ ${_aime_completion_revision-} == "$revision" && ${+functions[_aime_completion_start]} == 1 ]] && return 0
    zmodload zsh/net/socket zsh/system zsh/parameter zsh/zselect zsh/langinfo zsh/datetime 2>/dev/null || return 0
    [[ ${langinfo[CODESET]:u} == UTF-8 ]] || return 0
    (( ${+functions[add-zle-hook-widget]} )) || autoload -Uz +X add-zle-hook-widget || return 0
    local catalog=${${(%):-%x}:A:h}/TerminalCatalog/commands.txt
    [[ -r $catalog && -s $catalog ]] || return 0
    # Validate the plain-text catalog in bulk. Only space-free command names
    # are turned into alternating name / 1 entries for the lookup table.
    setopt extendedglob
    local -a catalog_names=( "${(@f)$(<"$catalog")}" )
    catalog_names=( "${(@M)catalog_names:#[a-zA-Z0-9_.+-]##}" )
    (( ${#catalog_names} )) || return 0
    # Retire only the old completion socket and temporary keymap. Leave the
    # focus integration, native Tab binding and other plugins' hooks intact.
    if (( ${+functions[_aime_completion_finish]} )); then
        _aime_completion_finish
    fi
    typeset -gi _aime_completion_fd=-1 _aime_revision=0 _aime_cursor=-1 _aime_skip=0 _aime_menu=0
    typeset -gi _aime_request_cursor=-1 _aime_insertable=0
    typeset -g _aime_listing=none
    typeset -ga _aime_path_suffixes=() _aime_argument_suffixes=() _aime_dynamic_rows=()
    typeset -g _aime_dynamic_base='' _aime_query=''
    typeset -g _aime_alias='' _aime_segment='' _aime_word_tail=''
    typeset -gA _aime_literal=()
    typeset -gF _aime_retry_after=0
    typeset -g _aime_socket="$HOME/Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/completion.sock"
    typeset -g _aime_mode=UNKNOWN _aime_pwd='' _aime_buffer='' _aime_rx='' _aime_waiting='' _aime_original=''
    typeset -gA _aime_commands=( "${(@s: :)${(@)catalog_names/%/ 1}}" )
    typeset -g _aime_paths_file=${catalog:h}/alias-paths.txt _aime_paths='' _aime_valid_path=''

    # Never change main: plugins can inspect it even after line-init. A copy
    # keeps the original widget, macro, history and escape bindings intact.
    _aime_completion_restore() {
        if [[ $KEYMAP == zle-aime-(tab|menu) ]]; then
            zle -K "${_aime_original:-main}" 2>/dev/null
        fi
        _aime_original='' _aime_menu=0
    }

    _aime_completion_gate() {
        local map=zle-aime-menu
        [[ $1 == TAB ]] && map=zle-aime-tab
        [[ $KEYMAP == "$map" ]] && return 0
        if [[ $KEYMAP == (main|emacs|viins) ]]; then
            _aime_original=$KEYMAP
        elif [[ $KEYMAP != zle-aime-(tab|menu) || -z $_aime_original ]]; then
            return 1
        fi
        bindkey -N "$map" "$_aime_original" && bindkey -M "$map" '^I' zle-aime-key || return 1
        # Arm before ZLE reads another key. Switching maps from an async
        # fd handler can otherwise let the first Return execute the line.
        if [[ $map == zle-aime-menu ]]; then
            bindkey -M "$map" '^[[A' zle-aime-key '^[OA' zle-aime-key \
                '^[[B' zle-aime-key '^[OB' zle-aime-key '^M' zle-aime-key \
                '^J' zle-aime-key '^[[Z' zle-aime-key '^[' zle-aime-key || return 1
        fi
        zle -K "$map"
    }

    # Consult the running shell, including functions and executables installed
    # after this script was sourced. Never invoke a command to discover its type.
    _aime_completion_command() {
        if [[ $1 == */* ]]; then
            [[ -f $1 && -x $1 ]]
        else
            (( ${+_aime_commands[$1]} || ${+functions[$1]} || ${+commands[$1]} || ${+builtins[$1]} ||
               (${+functions[compdef]} && ${+_comps[$1]}) ))
        fi
    }

    # In dir/|/ the right slash belongs to the existing path even without
    # a child name. Keep that boundary while typing into the open menu.
    # A normal partial name with a trailing slash still opens its children.
    _aime_completion_component() {
        local left=$1 right=$2
        if [[ $right == /* && ( $left == */ ||
                ( $_aime_menu == 1 && $_aime_literal[empty_slot] == 1 && $word_tail == "$_aime_word_tail" ) ) ]]; then
            literal[empty_slot]=1
        elif [[ $right != */?* ]]; then
            return 0
        fi
        literal[tail]=${right%%/*}
        literal[component_end]=${3:-${#literal[tail]}}
    }

    # Decode mixed quoting and escapes into _aime_completion_literal's locals.
    _aime_completion_decode() {
        local char quote='' decoded=''
        local -i i=1
        # Zsh string subscripts rescan a multibyte prefix on each lookup.
        # Split once and keep indexing in ZLE characters, not UTF-8 bytes.
        local -a chars=( "${(@s::)raw}" )
        local -i length=${#chars}
        while (( i <= length )); do
            if (( i == cut + 1 )); then
                at_cursor=$quote left=$decoded decoded=''
            fi
            char=$chars[i]
            # Count raw ZLE characters to the next path separator, including
            # any quotes and escapes in the rest of the directory name.
            if (( i > cut && !slash )) && [[ $char == / || ( -z $quote && $char == \\ && $chars[i+1] == / ) ]]; then
                slash=$(( i - cut ))
            fi
            if [[ -n $quote && $char == "$quote" ]]; then
                if (( i == length )); then
                    (( i > cut )) || return 1
                    closing=1
                fi
                quote=''
            elif [[ -z $quote && ( $char == '"' || $char == "'" ) ]]; then
                quote=$char
            elif [[ $quote != "'" && $char == \\ &&
                    ( -z $quote || $chars[i+1] == [\\\"\$\`] ) ]]; then
                (( i < length )) || return 1
                if (( i == cut )); then
                    # Keep the escape pair intact. Its literal character
                    # must occur between the two matched ends of the name.
                    escaped=$chars[i+1]
                    [[ $escaped != / ]] || return 1
                    at_cursor=$quote left=$decoded decoded=''
                    (( i += 2 ))
                    continue
                fi
                (( ++i ))
                decoded+=$chars[i]
            elif [[ $quote != "'" && ( $char == '$' || $char == '`' ) ]]; then
                return 1
            elif [[ -z $quote && $char == [[:ascii:]] && $char != [[:alnum:]._/:+=,~-] && $char != ']' ]]; then
                return 1
            else
                decoded+=$char
            fi
            (( ++i ))
        done
        if (( cut == length )); then
            at_cursor=$quote left=$decoded
        else
            right=$decoded
        fi
    }

    # Decode a path without evaluating it. The completion widget's PREFIX
    # can be re-quoted by ZLE, particularly for paths like dir/"my file".
    # Keep raw offsets for editing and literal text for filename matching.
    _aime_completion_literal() {
        local raw=$1 at_cursor='' left='' right='' escaped=''
        local outer=$raw[1] body=$raw[2,-1]
        local -i cut=$2 closing=0 slash=0
        # A single quoted span needs only two slices, even on a long path.
        # A closing quote at the caret still belongs to the original suffix.
        if [[ ( $outer == "'" || $outer == '"' ) && ${body%"$outer"} != *"$outer"* &&
              ( $outer == "'" || $body != *[\\\$\`]* ) ]]; then
            if [[ $body == *"$outer" ]]; then
                (( cut < ${#raw} )) || return 1
                body=${body%"$outer"}
                closing=1
            fi
            at_cursor=$outer
            if (( cut < 0 )); then
                left=$body
            else
                left=${body:0:$(( cut - 1 ))}
                right=${body:$(( cut - 1 ))}
                [[ $right != */* ]] || slash=$(( ${#${right%%/*}} + 1 ))
            fi
        else
            _aime_completion_decode || return 1
        fi
        # Only offer literal path arguments. Never expand a quoted tilde.
        local full=$left$escaped$right
        [[ $full != -* && $full != *://* && $left$right != *=* && $full != *[[:alnum:]_](#c32,)* &&
           ${full:l} != *(token|key|pass|credential|secret|auth|header|bearer|cookie|login|logout)* ]] || return 1
        (( cut < 0 )) && return 0  # Validation only for earlier operands.
        if [[ $raw == '~/'* ]]; then
            [[ $left == '~/'* ]] || return 1
            left=$HOME/${left#\~/}
        elif [[ $raw == '~'* ]]; then
            return 1
        fi
        literal=(raw "${raw:0:$cut}" prefix "$left" tail "$right" quote "$at_cursor"
                 closing "$closing" escaped "$escaped")
        _aime_completion_component "$left" "$right" $(( slash - 1 ))
    }

    # Quote just the new characters in the caret's quoting context. Quoting
    # an empty string with (q) would insert two unwanted single quotes.
    _aime_quote_path_gap() {
        case $_aime_literal[quote] in
            "'") REPLY=${(qq)1}; REPLY=${REPLY[2,-2]} ;;
            '"') REPLY=${(qqq)1}; REPLY=${REPLY[2,-2]} ;;
            *) REPLY=${1:+${(q)1}} ;;
        esac
    }

    # Mask earlier quoted operands as individual words (e.g. cp "old file"
    # "new f..."). Keep the command, subcommands and flags for the catalog.
    _aime_completion_path_request() {
        local prior=${request%"$literal[raw]"} context operand
        if [[ $prior == *[\"\'\\]* ]]; then
            context=''
            for operand in "${(@Z+c+)prior}"; do
                if [[ $operand == *[\"\'\\]* ]]; then
                    _aime_completion_literal "$operand" -1 || return 1
                    operand=_
                fi
                context+="$operand "
            done
        else
            context=$prior
        fi
        [[ $literal[prefix] == (./*|../*|/*) ]] && context+=./
        request=${context}_
    }

    # Walk literal Zsh tokens so an operator in a quote or an escape stays
    # part of its word. Offset zero is the start of BUFFER, as for CURSOR.
    # Keep the original bytes, including spacing, on both sides of the edit.
    _aime_completion_segment() {
        [[ ${#BUFFER} -lt 2048 && $BUFFER != *[[:cntrl:]]* ]] || return 1
        local word padding
        local -i pos=0 start=0 separated=0 has_word=0 boundary=0 active=0
        for word in "${(@Z+c+)BUFFER}"; do
            if [[ $BUFFER[pos+1] == ' ' ]]; then
                (( ++pos ))
                if [[ $BUFFER[pos+1] == ' ' ]]; then
                    padding=${${BUFFER:$pos}%%[^\ ]*}
                    (( pos += ${#padding} ))
                fi
            fi
            # Decline syntax that the lexer normalized or could not finish.
            [[ ${BUFFER:$pos:${#word}} == "$word" ]] || return 1
            case $word in
                '|'|'|&'|'&&'|'||'|';')
                    (( has_word )) || return 1
                    if (( pos < CURSOR )); then
                        start=$(( pos + ${#word} ))
                        (( start <= CURSOR )) || return 1
                    elif (( pos == CURSOR )); then
                        boundary=1
                    fi
                    separated=1 has_word=0 ;;
                '&'*|';'*|'#'*|'('*|')'|'{'|'}'|'[['|']]'|'<'*|'>'*|[0-9]('<'|'>')*)
                    return 1 ;;
                *)
                    active=$(( pos < CURSOR && CURSOR <= pos + ${#word} ))
                    if (( active )); then
                        word_tail=${word:$(( CURSOR - pos ))}
                    fi
                    # Keep quoted, escaped and non-catalog path characters local.
                    if (( active )) && [[ $word == *[\"\']* || ${LBUFFER:$start} == *[\"\']* ||
                            ( -n $word_tail && $word == *\\* ) ||
                            ( $word_tail == */?* && $word == *[^[:ascii:][:alnum:]]* ) ]]; then
                        (( has_word )) || return 1
                        # A literal never starts an automatic preview. Defer
                        # decoding and validation until an explicit request.
                        if [[ $1 == EDIT ]]; then
                            literal[pending]=1
                        else
                            _aime_completion_literal "$word" $(( CURSOR - pos )) || return 1
                        fi
                    elif [[ $word == *'$('* || $word == *'`'* ]]; then
                        return 1
                    elif (( active )) && [[ -n $word_tail ]]; then
                        [[ ${word#\~/} == [[:alnum:]._/:+=,-]## ]] || return 1
                        # Keep the full word for non-path consumers (e.g. Git
                        # branches). Only LIST/PICK use the component boundary.
                        _aime_completion_component "$LBUFFER" "$word_tail"
                    fi
                    has_word=1 ;;
            esac
            (( pos += ${#word} ))
        done
        [[ ${BUFFER:$pos} == ' '# ]] || return 1
        [[ -n $word_tail || -n $literal[raw] || -n $literal[pending] ||
            ( $separated == 1 && ( -z $RBUFFER || $RBUFFER == ' '* || $boundary == 1 ) ) ]] || return 1
        REPLY=${LBUFFER:$start}
        REPLY=${REPLY##' '#}
        [[ -n $REPLY ]]
    }

    # Resolve only the first word via this session's alias table. Treat every
    # definition as data, and never change the user's editing buffer.
    _aime_completion_supported() {
        [[ $CONTEXT == start && ${#BUFFER} -lt 2048 ]] || return 1
        local root=${1%% *}
        [[ -n $root && $root != *[^a-zA-Z0-9_./+-]* && ${+galiases[$root]} -eq 0 ]] || return 1
        # A complete, supported command takes precedence over longer names.
        [[ $root != "$1" || -n ${_aime_commands[$root]-} ||
           ( ${+functions[compdef]} == 1 && -n ${_comps[$root]-} &&
             ( ${+commands[$root]} == 1 || ${+builtins[$root]} == 1 || ${+functions[$root]} == 1 ) ) ]] || return 1
        REPLY=''
        if (( ! ${+aliases[$root]} )); then
            _aime_completion_command "$root"
            return
        fi
        (( CURSOR >= ${#root} )) || return 1
        local target=$root body head
        local -A visited
        while (( ${+aliases[$target]} )); do
            (( ! ${+visited[$target]} && ${#visited} < 16 )) || return 1
            visited[$target]=1
            body=${aliases[$target]}
            # A trailing space asks Zsh to expand a subsequent word too.
            [[ -n $body && $body != *' ' && ${#body}+${#REPLY} -le 256 ]] || return 1
            head=${body%% *}
            [[ -n $head && $head != *[^a-zA-Z0-9_./+-]* && ${+galiases[$head]} -eq 0 ]] || return 1
            REPLY=${body#"$head"}$REPLY
            # A command can add default flags to its own name.
            [[ $head == "$target" ]] && break
            target=$head
        done
        _aime_completion_command "$target" || return 1
        REPLY=$target$REPLY
        [[ $REPLY == "$target" ]] && return 0
        local word prefix=$target definition=$REPLY
        REPLY=$target
        for word in ${(s: :)${definition#* }}; do
            case $word in
                --[a-zA-Z0-9][a-zA-Z0-9_.-]#=[a-zA-Z0-9_.,+-]##)
                    # Preserve the consumed option without disclosing its value.
                    word=${word%%=*}=1 ;;
                --[a-zA-Z0-9][a-zA-Z0-9_.-]#|-[a-zA-Z0-9]##) ;;
                [a-zA-Z0-9][a-zA-Z0-9_.+-]#) prefix+=" $word" ;;
                *) return 1 ;;
            esac
            REPLY+=" $word"
        done
        # Cache only a validated path, never an alias definition or argument.
        if [[ $prefix != "$target" && $prefix != "$_aime_valid_path" ]]; then
            # A local-only completer can interpret its own fixed subcommand.
            # No part of this alias or its path is included in the request.
            if [[ -z ${_aime_commands[$target]-} && ${+functions[compdef]} == 1 &&
                  -n ${_comps[$target]-} ]]; then return 0; fi
            if [[ -z $_aime_paths ]]; then
                [[ -r $_aime_paths_file ]] || return 1
                _aime_paths=$'\n'"$(<"$_aime_paths_file")"$'\n'
            fi
            [[ $_aime_paths == *$'\n'"$prefix"$'\n'* ]] || return 1
            _aime_valid_path=$prefix
        fi
        return 0
    }

    # Merely arm Tab while typing. Keep command discovery out of redraws.
    _aime_completion_name_prefix() {
        [[ $CONTEXT == start && ${#1} -lt 96 &&
           $1 == [a-zA-Z0-9_][a-zA-Z0-9_.+-]# && ${+galiases[$1]} == 0 ]]
    }

    # Run inside the same time-limited child as dynamic arguments. Read
    # names only, never expand aliases or call a candidate to identify it.
    _aime_command_names() {
        local prefix=$1 dir exe name key kind
        local -aU dirs=( "${path[@]}" ) names
        local -a rank
        names=( "${(@Mk)aliases:#${prefix}?*}" "${(@Mk)functions:#${prefix}?*}"
                "${(@Mk)builtins:#${prefix}?*}" )
        for dir in "${dirs[@]}"; do
            # Follow symlinks to executable files and check effective access.
            for exe in "${dir:-.}/$prefix"?*(N-*Y256); do
                [[ -x $exe ]] && names+=( "${exe:t}" )
            done
            (( ${#names} < 2048 )) || break
        done
        for name in "${names[@]}"; do
            [[ ${#name} -le 96 && $name == "$prefix"[a-zA-Z0-9_.+-]## ]] || continue
            [[ $name == "$prefix"?*"$_aime_word_tail" ]] || continue
            rank+=( "${#name}:$name" )
        done
        # Shortest completion first, then sort by name.
        for key in "${(@on)rank[@]}"; do
            name=${key#*:}
            if (( ${+aliases[$name]} )); then kind=别名
            elif (( ${+functions[$name]} )); then kind=函数
            elif (( ${+builtins[$name]} )); then kind=内置命令
            else kind=命令
            fi
            _ad_rows+=( "$name"$'\t'"$kind" )
            (( ${#_ad_rows} < 64 )) || break
        done
        return 0
    }

    # This private completion widget never wraps compadd, calls the user's
    # completer or inserts text. Prefixes are literal, including glob syntax.
    _aime_completion_collect() {
        emulate -L zsh
        setopt multibyte
        compstate[insert]=''
        compstate[list]=''
        local prefix=${(Q)PREFIX} tail=$_aime_word_tail escaped=$_aime_literal[escaped] file name suffix
        if [[ -n $_aime_literal[raw] ]]; then
            prefix=$_aime_literal[prefix] tail=$_aime_literal[tail]
        elif [[ $SUFFIX != "$_aime_word_tail" || $PREFIX == -* ]]; then
            return 0
        elif [[ $CURRENT == 1 && "$_aime_segment" == "$PREFIX" ]]; then
            prefix=''
        elif [[ $CURRENT -le 1 || $_aime_segment != *" $PREFIX" ]]; then
            return 0
        elif [[ $PREFIX == '~/'* ]]; then
            prefix=$HOME/${prefix#\~/}
        elif [[ $PREFIX == '~'* ]]; then
            return 0
        fi
        local -a entries matches
        if [[ -n $_aime_literal[component_end] ]]; then
            tail=$_aime_literal[tail]
        fi
        if [[ $path_kind == directories || -n $_aime_literal[component_end] ]]; then
            entries=( "$prefix"*(N-/Y128) )
        else
            entries=( "$prefix"*(NY128) )
        fi
        (( ${#entries} )) || return 0
        builtin compadd -U -Q -O matches -- "${entries[@]}"
        for file in "${(@o)matches}"; do
            [[ $file == "$prefix"* && $file != *[[:cntrl:]]* ]] || continue
            name=${file:t}
            suffix=${file#"$prefix"}
            if [[ -d $file ]]; then
                name+=/
                # The display name still marks a directory. If a child path
                # follows, leave its slash in place and finish this menu.
                [[ -n $_aime_literal[component_end] ]] || suffix+=/
            fi
            [[ $suffix == ?*"$tail"(|/) && $name != -* ]] || continue
            if [[ -n $escaped ]]; then
                # The escaped character is data, even for [, *, ? and \.
                [[ $suffix == (*"$escaped"?*|?*"$escaped"*)"$tail"(|/) ]] || continue
            fi
            # Only the selected gap is quoted, after the literal tail is removed.
            unsetopt multibyte
            (( ${#path_frame} + ${#name} + 2 < 2048 )) || break
            setopt multibyte
            path_frame+=$'\t'$name
            _aime_path_suffixes+=("$suffix")
            (( ${#_aime_path_suffixes} < 64 )) || break
        done
        return 0
    }

    # This compadd hook exists only inside the private completion PTY.
    _aime_dynamic_compadd() {
        local -A _ad_disp _ad_mode _ad_suffix
        local -a _ad_file _ad_other _ad_hits _ad_details
        zparseopts -a _ad_other d:=_ad_disp O:=_ad_mode A:=_ad_mode D:=_ad_mode \
            f=_ad_file S:=_ad_suffix P: p: X+: i: s: I: x: r: R: W: F: M+: E: q e Q n U C \
            J: V: a l k o:: 1 2
        # Internal matching requests are needed by _arguments and _describe.
        if (( ${#_ad_mode} )); then builtin compadd "$@"; return; fi
        (( ${#_ad_file} || ${#_ad_rows} >= 128 )) && return 1
        case $curtag in
            *host*|users|*user-name*|*address*|*account*|*branch*|*heads|*remote*)
                _ad_special=1
                return 1 ;;
            *file*|*director*|*path*) return 1 ;;
        esac
        if (( ${#_ad_disp} )); then _ad_details=( "${(@P)${(v)_ad_disp}}" ); fi
        builtin compadd -O _ad_hits -D _ad_details "$@"
        local _ad_rc=$? _ad_name _ad_label
        local -i _ad_n=0
        for _ad_name in "${_ad_hits[@]}"; do
            (( ++_ad_n ))
            (( ${#_ad_rows} < 128 )) || break
            [[ -n $_ad_name && ${#_ad_name} -le 96 && $_ad_name == "$_ad_typed"* ]] || continue
            if [[ $_ad_name == -* ]]; then
                [[ $_ad_name == -(|-)[A-Za-z0-9][A-Za-z0-9._-]#(|=) ]] || continue
            else
                # _arguments can also try an option's values when probing
                # the empty first word. They only belong in a value slot.
                [[ $curtag != option-* || $_ad_value == 1 ]] || continue
                [[ $curtag == (|*commands|verbs|actions|values|argument-<->|option-*) &&
                    $_ad_name == [A-Za-z0-9][A-Za-z0-9._+-]# ]] || continue
            fi
            _ad_label=${_ad_details[_ad_n]-}
            _ad_label=${_ad_label##"$_ad_name"[[:blank:]]##--[[:blank:]]#}
            [[ $_ad_label != "$_ad_name" && $_ad_label != *[[:cntrl:]]* ]] || _ad_label=''
            [[ $_ad_name == --* && $_ad_name != *= && ${_ad_suffix[-S]-} == '=' ]] && _ad_name+='='
            (( ${+_ad_seen[$_ad_name]} )) && continue
            _ad_seen[$_ad_name]=1
            _ad_rows+=( "$_ad_name"$'\t'"${_ad_label[1,96]}" )
        done
        return $_ad_rc
    }

    _aime_dynamic_words() {
        local -A _ad_seen
        local COLUMNS=256
        # Limit the private completer to the same prefix as the catalog.
        # Later arguments and commands stay in the editor, untouched.
        if (( CURRENT < ${#words} )); then words=( "${(@)words[1,CURRENT]}" ); fi
        if [[ -n $_aime_word_tail ]]; then
            words[CURRENT]=$PREFIX
            SUFFIX=''
        fi
        if (( CURRENT == 1 )); then
            words+=('')
            CURRENT=2
            PREFIX=''
        fi
        local _ad_typed=${PREFIX##*=} _ad_value=0 _ad_special=0
        [[ $PREFIX == -*=* || ( $CURRENT -gt 2 && $words[CURRENT-1] == -* ) ]] && _ad_value=1
        functions[compadd]=$functions[_aime_dynamic_compadd]
        unfunction _main_complete 2>/dev/null
        autoload -Uz _main_complete
        if [[ $_aime_dynamic_kind != options ]]; then
            _main_complete _complete >/dev/null
        fi
        # Do not displace a host, account or branch picker with flags just
        # because the next word is empty. A typed '-' still requests flags.
        if [[ $_aime_dynamic_kind == options || ( -z $PREFIX && $_ad_special == 0 ) ]]; then
            PREFIX='-'
            words[CURRENT]='-'
            _ad_typed='-'
            _main_complete _complete >/dev/null
        fi
    }

    _aime_dynamic_inner() {
        # The private PTY isolates compadd, aliases and compstate. Discard all
        # completer output; only return the rows explicitly collected above.
        exec </dev/null 2>/dev/null
        unfunction zshexit 2>/dev/null
        exec {_aime_completion_fd}>&-
        local -a _ad_rows
        if [[ $_aime_listing == names ]]; then
            _aime_command_names "$_aime_segment"
        else
            _aime_dynamic_words
        fi
        print -r -- "$_ad_marker"
        (( ${#_ad_rows} )) && print -rl -- "${_ad_rows[@]}"
        print -r -- '.'
        return 0
    }

    _aime_dynamic_collect() {
        emulate -L zsh
        setopt extendedglob
        compstate[insert]=''
        compstate[list]=''
        (( ${+_comps} && CURRENT >= 1 && CURRENT <= ${#words} )) || return 0
        [[ $SUFFIX == "$_aime_word_tail" && $PREFIX != *[^A-Za-z0-9_.+=-]* &&
            -n $words[1] && $words[1] != *[^A-Za-z0-9_.+-]* &&
            -n ${_comps[$words[1]]-} ]] || return 0
        _aime_dynamic_run
    }

    _aime_dynamic_run() {
        zmodload zsh/zpty zsh/system zsh/datetime zsh/zselect || return 0
        local _ad_output='' _ad_block REPLY _ad_marker="aime-$$-$RANDOM-$RANDOM"
        # On timeout zpty sends HUP. Never run the interactive session's
        # shutdown hooks (e.g. prompt workers or history sync) in this child.
        local -a reply zshexit_functions=()
        local -i _ad_fd _ad_ticks
        local -F _ad_until=$(( EPOCHREALTIME + 0.08 ))
        zpty -b "$_ad_marker" _aime_dynamic_inner 2>/dev/null || return 0
        _ad_fd=$REPLY
        unsetopt multibyte
        {
            while (( (_ad_ticks = 1 + 100 * (_ad_until - EPOCHREALTIME)) > 0 )); do
                zselect -t $_ad_ticks -r $_ad_fd || break
                sysread -i $_ad_fd -s 4096 -t 0 _ad_block || break
                _ad_output+=${_ad_block//$'\r'/}
                if [[ $_ad_output == *$'\n.\n' ]]; then
                    [[ $_ad_output == "$_ad_marker"$'\n'* ]] || break
                    _ad_output=${_ad_output#*$'\n'}
                    _ad_output=${_ad_output%$'.\n'}
                    _ad_output=${_ad_output%$'\n'}
                    [[ -z $_ad_output ]] || _aime_dynamic_rows=( "${(@f)_ad_output}" )
                    break
                fi
                (( ${#_ad_output} < 65536 )) || break
            done
        } always {
            zpty -d "$_ad_marker" 2>/dev/null
        }
        return 0
    }

    _aime_completion_reset_lists() {
        _aime_path_suffixes=() _aime_listing=none
        _aime_dynamic_rows=() _aime_dynamic_base='' _aime_argument_suffixes=() _aime_query=''
    }

    # Cache one invocation for the lifetime of a menu. Restrict edits to
    # the same word and retain the exact suffix locally, as for file names.
    _aime_completion_arguments() {
        local _aime_dynamic_kind=$1 row value detail prefix frame=$'ARGS\t'"$_aime_revision"
        local base=${_aime_segment% *}' '
        prefix=${_aime_segment##* }
        if [[ $_aime_listing == names ]]; then
            base=''
        elif [[ $_aime_segment != *' '* ]]; then
            prefix=''
        fi
        if [[ $prefix == -*=* ]]; then
            base+=${prefix%%=*}=
            prefix=${prefix#*=}
        fi
        if [[ $_aime_waiting == OPEN ]]; then
            _aime_dynamic_base=$base
            if [[ $_aime_listing == names ]]; then
                _aime_dynamic_run
            elif [[ $_aime_dynamic_kind != options || -z $prefix ]]; then
                zle zle-aime-arguments 2>/dev/null || true
            fi
        fi
        _aime_query=''
        if [[ $base == "$_aime_dynamic_base" ]]; then
            for row in "${_aime_dynamic_rows[@]}"; do
                value=${row%%$'\t'*}
                detail=${row#*$'\t'}
                [[ $value == "$prefix"?*"$_aime_word_tail"(|=) && $detail != *[[:cntrl:]]* &&
                   $value == (-(|-)[a-zA-Z0-9][a-zA-Z0-9_.-]#(|=)|[a-zA-Z0-9_][a-zA-Z0-9_.+-]#) ]] || continue
                [[ $_aime_dynamic_kind != options || $value == -* ]] || continue
                unsetopt multibyte
                (( ${#frame} + ${#row} + 2 < 2048 )) || break
                setopt multibyte
                frame+=$'\t'$row
                _aime_argument_suffixes+=( "${value#"$prefix"}" )
                (( ${#_aime_argument_suffixes} < 64 )) || break
            done
        fi
        _aime_completion_same && _aime_completion_send "$frame"
    }

    _aime_completion_finish() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 && _aime_completion_fd >= 0 )) || return 0
        _aime_completion_restore
        zle -F $_aime_completion_fd 2>/dev/null
        exec {_aime_completion_fd}>&-
        _aime_completion_fd=-1 _aime_cursor=-1 _aime_skip=0 _aime_menu=0
        _aime_alias='' _aime_segment='' _aime_word_tail='' _aime_request_cursor=-1 _aime_insertable=0
        _aime_literal=()
        _aime_completion_reset_lists
        _aime_pwd='' _aime_buffer='' _aime_rx='' _aime_waiting=''
        return 0
    }

    _aime_completion_send() {
        emulate -L zsh
        unsetopt multibyte
        setopt localtraps
        trap '' PIPE
        local -a reply
        local frame="$1"$'\n' written
        # Drop the session on backpressure or partial writes, never delay typing.
        if ! { zselect -t 0 -w $_aime_completion_fd &&
               syswrite -o $_aime_completion_fd -c written -- "$frame" 2>/dev/null &&
               (( written == ${#frame} )); }; then
            _aime_completion_finish
        fi
        return 0
    }

    _aime_completion_hide() {
        _aime_waiting=''
        _aime_completion_reset_lists
        (( _aime_completion_fd >= 0 )) || return 0
        _aime_menu=0
        _aime_completion_send $'HIDE\t'"$((++_aime_revision))"
    }

    _aime_completion_same() {
        local REPLY
        setopt localoptions extendedglob
        [[ $BUFFER == "$_aime_buffer" && $PWD == "$_aime_pwd" && $CURSOR == "$_aime_cursor" ]] || return 1
        if [[ $_aime_listing == names ]]; then _aime_completion_name_prefix "$_aime_segment"; return; fi
        _aime_completion_supported "$_aime_segment" && [[ $REPLY == "$_aime_alias" ]]
    }

    # No request is in progress for this edit. Invalidate an older preview
    # once, so an out-of-order SHOW cannot take over the next Return.
    _aime_completion_tab_only() {
        [[ -z $_aime_waiting ]] || _aime_completion_hide
        _aime_alias='' _aime_buffer='' _aime_cursor=-1 _aime_pwd=''
        if (( CURSOR > 0 && ${#BUFFER} < 2048 )) && [[ $CONTEXT == start && -z $1 ]]; then
            (( _aime_completion_fd >= 0 )) || _aime_completion_connect
            (( _aime_completion_fd >= 0 )) && _aime_completion_gate TAB
        else
            _aime_completion_restore
        fi
        return 0
    }

    _aime_completion_changed() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) || return 0
        if (( _aime_skip )); then _aime_skip=0; return 0; fi
        if (( _aime_completion_fd < 0 )); then
            (( EPOCHREALTIME >= _aime_retry_after )) || return 0
            [[ -S $_aime_socket ]] || return 0
        fi
        # While the menu is closed in manual mode, only arm Tab. Resolve
        # aliases, tokenize the command and check sensitive operands on OPEN.
        if [[ $1 != OPEN && $_aime_mode == TAB && $_aime_menu == 0 ]]; then
            _aime_completion_tab_only
            return 0
        fi
        local REPLY kind=EDIT
        setopt extendedglob
        if [[ $1 == OPEN ]]; then
            kind=OPEN
        elif [[ $CURSOR == "$_aime_cursor" && $BUFFER == "$_aime_buffer" ]]; then
            # Redraws and menu navigation don't need the lexer. Keep the
            # live directory and alias check even on a byte-identical line.
            if _aime_completion_same; then
                (( _aime_insertable )) && _aime_completion_gate
                return 0
            elif (( _aime_menu )); then
                _aime_completion_hide
                return 0
            fi
        fi
        (( _aime_menu )) && kind=FILTER
        local segment=$BUFFER tail=$RBUFFER word_tail=''
        local -A literal=()
        if [[ $BUFFER == *[\|\&\;\"\']* || ( -n $RBUFFER && ( $RBUFFER != ' '* || $BUFFER == *\\* ) ) ]]; then
            if _aime_completion_segment "$kind"; then
                segment=$REPLY
                tail=''
            else
                segment='' word_tail='' literal=()
            fi
        fi
        # Moving to another command is not a filter, even if both commands
        # happen to have the same text. Forget the old menu and cached rows.
        if (( _aime_menu )) && { [[ -z $segment || -n $tail || $word_tail != "$_aime_word_tail" ]] ||
                (( CURSOR - ${#segment} != _aime_cursor - ${#_aime_segment} )); }; then
            _aime_completion_hide
            kind=EDIT
            if [[ $_aime_mode == TAB ]]; then
                _aime_completion_tab_only
                return 0
            fi
        fi
        # An unparsed right-hand operand may be previewed read-only in
        # automatic mode. Explicit Tab must go to the original widget.
        if [[ -n $literal[pending] || ( $kind == OPEN && -n $tail ) ]]; then
            _aime_completion_tab_only "$tail"
            return 0
        fi
        local frame='' request='' root=${segment%% *} capability='' command_name='' names=0
        if [[ -z $word_tail || $root != "$segment" ]] && _aime_completion_supported "$segment"; then
            request=${REPLY:-$root}${segment:${#root}}
            command_name=${request%% *}
            if [[ $kind == EDIT && ( -n $literal[raw] || $root == "$segment" || -z ${_aime_commands[$command_name]-} ) ]]; then
                _aime_completion_tab_only "$tail"
                return 0
            fi
        elif [[ -z $tail ]] && _aime_completion_name_prefix "$segment"; then
            if [[ $kind == EDIT ]]; then _aime_completion_tab_only; return 0; fi
            if [[ $kind == OPEN || $_aime_listing == names ]]; then
                names=1
                REPLY=''
                request=$segment
            fi
        fi
        _aime_path_suffixes=() _aime_argument_suffixes=() _aime_query=''
        if [[ $kind != FILTER || ( $_aime_listing == names && $names == 0 ) ]]; then
            _aime_completion_reset_lists
        fi
        # Only the shell sees the raw literal. The catalog needs a single
        # positional argument and, if present, an explicit path marker.
        local request_tail=$word_tail
        if [[ -n $literal[raw] && -n $command_name ]]; then
            _aime_completion_path_request || request=''
            request_tail=''
        fi
        # A menu opened automatically must not start enumerating files
        # while the user is still typing. Only Tab starts a path session.
        if (( names )); then
            # Use the existing bare-word protocol with no line or directory.
            # AIME receives display names and can only return a row index.
            _aime_listing=names
            _aime_query=ready
            capability=$'\tBARE\tZSH'
        elif [[ -n $command_name && ( $kind == OPEN || ( $kind == FILTER && $_aime_listing != none ) ) &&
              -z $tail && $request != *[[:cntrl:]]* ]]; then
            capability=$'\tPATHS'
            _aime_listing=ready
            # The matcher needs word boundaries, not expanded paths. Real
            # prefixes (including escaped spaces and ~/) stay with ZLE.
            request=${request//\\?/_}
            local word=${request##* } completer=''
            if (( ${+_comps} )); then completer=${_comps[$command_name]-}; fi
            if [[ $root == "$segment" ]]; then
                request+=' '
                word=''
                capability=$'\tBARE'
            elif [[ $word != -* && $word != *=* ]]; then
                # Keep specialist contexts (hosts, branches, etc.) intact.
                # A literal path is explicit even with a custom completer.
                if [[ $completer == _directories ]]; then
                    capability=$'\tDIRS'
                elif [[ $word == (./*|../*|/*|'~/'*) || $completer == (_files|_path_files|_default) ||
                        ( -z $completer && ( ${+_comps} == 1 || -z ${_aime_commands[$command_name]-} ) ) ]]; then
                    capability=$'\tFILES'
                fi
            fi
            # Declaring support is cheap. Never run compdef functions on an
            # edit, a path prefix, or before the foreground AIME confirms Tab.
            if [[ ${+functions[compdef]} == 1 && -n $completer &&
                  $completer != (_files|_path_files|_default|_directories|_hosts|_nothing) &&
                  $word == ([-a-zA-Z0-9_.+]#|--[a-zA-Z0-9_.-]##=[a-zA-Z0-9_.+-]#) &&
                  -z $literal[raw] && $segment != *\\* && ( $kind == OPEN || ${#_aime_dynamic_rows} -gt 0 ) ]]; then
                _aime_query=ready
                capability+=$'\tZSH'
            fi
            request=${request//\~/.}
        else
            _aime_listing=none
        fi
        # Check the entire word, including sensitive patterns split at the cursor.
        request+=$request_tail
        if [[ $request == [[:alnum:]._/:+=,\ -]## && $request != *://* &&
              ( $request != (echo|env)' '* || $request == (echo|env)' -'[a-zA-Z-]# ) &&
              ${request:l} != *(token|key|pass|credential|secret|auth|header|bearer|cookie|login|logout)* &&
              ${request:l} != *' '(config|--config|--env|--from-literal)* &&
              $request != git*' -c'* && $request != docker*' -e'* &&
              $request != curl*' -'([uUHdbF]|-user|-proxy-user|-data|-form|-json)* &&
              $request != http*' -a'* && $request != wget*' --post-'* &&
              $request != helm*' --set'* && $request != terraform*' -var='* &&
              $request != (python|python3)*' -c'* && $request != node*' -e'* &&
              $request != (mysql|mysqlsh|mysqladmin|mysqldump|mariadb|mariadb-dump|mongo|mongosh|mongodump|mongorestore)' '(*' '|)-p* &&
              $request != (redis-cli|valkey-cli)' '(*' '|)-a* && $request != sqlcmd' '(*' '|)-P* &&
              $request != *[[:alnum:]_](#c32,)* &&
              $PWD != *[[:cntrl:]]* && ${langinfo[CODESET]:u} == UTF-8 ]]; then
            if (( _aime_completion_fd < 0 )); then
                _aime_completion_connect
                (( _aime_completion_fd >= 0 )) || return 0
            fi
            if [[ $_aime_mode == UNKNOWN && $kind == EDIT ]]; then
                [[ -z $tail ]] && _aime_completion_gate
                return 0
            fi
            if [[ $_aime_listing == names || -z ${_aime_commands[$command_name]-} ]]; then
                # No static rules: never transmit arbitrary arguments or PWD.
                if [[ $capability == $'\t'(FILES|DIRS) || $_aime_query == ready ]]; then
                    _aime_request_cursor=0
                    frame="$kind"$'\t'"$((_aime_revision + 1))"$'\t0\t/\t'"$capability"
                fi
            else
                # Offsets are local to the request, excluding the pipeline and expanding aliases.
                _aime_request_cursor=$(( ${#request} - ${#tail} - ${#request_tail} ))
                frame="$kind"$'\t'"$((_aime_revision + 1))"$'\t'"$_aime_request_cursor"$'\t'"$PWD"$'\t'"$request$capability"
            fi
            unsetopt multibyte
            (( ${#frame} < 2048 )) || frame=''
            setopt multibyte
        fi
        if [[ -z $frame ]]; then
            _aime_completion_restore
            (( _aime_completion_fd >= 0 )) || return 0
            (( _aime_revision && _aime_cursor < 0 )) && return 0
            _aime_alias='' _aime_buffer='' _aime_pwd='' _aime_cursor=-1
            _aime_completion_hide
            return 0
        fi
        if [[ -n $tail ]]; then
            _aime_completion_restore
        else
            _aime_completion_gate || return 0
        fi
        _aime_insertable=$(( ${#tail} == 0 ))
        _aime_segment=$segment _aime_word_tail=$word_tail _aime_alias=$REPLY
        _aime_literal=( "${(@kv)literal}" )
        _aime_buffer=$BUFFER _aime_pwd=$PWD _aime_cursor=$CURSOR
        _aime_waiting=$kind
        (( ++_aime_revision ))
        _aime_completion_send "$frame"
        # No round trip or new completer invocation while narrowing the
        # current menu. Send only the matching rows from the original Tab.
        if [[ $kind == FILTER && $_aime_query == ready ]]; then
            _aime_completion_arguments words
        fi
    }

    # Only explicit Tab / menu actions wait for a reply. Ordinary typing and
    # the IMK key callback never block on completion or filesystem work.
    _aime_completion_wait() {
        local -a reply
        local -F end=$(( EPOCHREALTIME + 0.15 ))
        local -i ticks
        while [[ $_aime_waiting == "$1" ]] && (( _aime_completion_fd >= 0 )); do
            (( ticks = (end - EPOCHREALTIME) * 100 + 1 ))
            (( ticks > 0 )) && zselect -t "$ticks" -r $_aime_completion_fd || break
            _aime_completion_read $_aime_completion_fd
        done
    }

    # Replay exactly once through the original keymap, including fzf-tab
    # and bindings defined by the user's line-init hooks.
    _aime_completion_replay() {
        _aime_completion_restore
        _aime_skip=1
        zle -U "$1"
    }

    _aime_completion_key() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) || return 0
        local pressed=$KEYS
        local -a reply
        # ZLE can dispatch a key before the already readable fd callback.
        if (( _aime_completion_fd >= 0 )) && zselect -t 0 -r $_aime_completion_fd; then
            _aime_completion_read $_aime_completion_fd
        fi
        if (( ! _aime_menu )); then
            if [[ $pressed == $'\t' ]]; then
                _aime_completion_changed OPEN
                _aime_completion_wait OPEN
                (( _aime_menu )) && return 0
            fi
            [[ $_aime_waiting == (OPEN|FILTER) ]] && _aime_completion_hide
            _aime_completion_replay "$pressed"
            return 0
        fi
        if [[ $KEYS == $'\e' ]]; then _aime_completion_hide; return 0; fi
        _aime_completion_changed
        _aime_completion_wait FILTER
        if (( ! _aime_menu )) || [[ $_aime_waiting == FILTER ]] || ! _aime_completion_same; then
            _aime_completion_hide
            [[ $pressed == $'\t' ]] && _aime_completion_replay "$pressed"
            return 0
        fi
        case $KEYS in
            $'\e[Z') _aime_completion_send $'PAGE\t'"$_aime_revision" ;;
            $'\e[A'|$'\eOA') _aime_completion_send $'PREV\t'"$_aime_revision" ;;
            $'\r'|$'\n')
                # This Enter belongs to the menu even on timeout. Never replay
                # it, invoke accept-line, or let a late reply edit the buffer.
                _aime_waiting=ACCEPT
                _aime_completion_send $'ACCEPT\t'"$_aime_revision"
                _aime_completion_wait ACCEPT
                [[ $_aime_waiting == ACCEPT ]] && _aime_completion_hide ;;
            *) _aime_completion_send $'NEXT\t'"$_aime_revision" ;;
        esac
        return 0
    }

    _aime_completion_reply() {
        emulate -L zsh
        setopt multibyte extendedglob completeinword
        local frame=$1 rev=$_aime_revision
        if [[ $frame == $'MODE\t'(TAB|AUTO) ]]; then
            local prior=$_aime_mode
            _aime_mode=${frame#*$'\t'}
            # The listener may have started during this very edit. Only an
            # already armed keymap can safely open an asynchronous menu.
            if [[ $prior == UNKNOWN && $_aime_mode == AUTO && $KEYMAP == zle-aime-menu && -z $_aime_waiting ]]; then
                _aime_completion_changed
            fi
            return 0
        fi
        _aime_completion_same || return 0
        if [[ $frame == $'CLOSE\t'"$rev" ]]; then
            _aime_waiting=''
            _aime_menu=0
            _aime_completion_reset_lists
        elif [[ $_aime_query == ready && $_aime_waiting == OPEN && $_aime_insertable == 1 &&
                $frame == $'QUERY\t'"$rev"$'\t'(options|words) ]]; then
            _aime_completion_arguments "${frame##*$'\t'}"
        elif [[ $_aime_listing == ready && $_aime_waiting == (OPEN|FILTER) && $_aime_insertable == 1 &&
                $frame == $'LIST\t'"$rev"$'\t'(files|directories) ]]; then
            _aime_listing=listed
            local path_kind=${frame##*$'\t'} path_frame=$'FILES\t'"$rev"
            zle zle-aime-collect 2>/dev/null || true
            _aime_completion_same && _aime_completion_send "$path_frame"
        elif [[ $frame == $'SHOW\t'"$rev" && $_aime_waiting == (EDIT|OPEN|FILTER) && $_aime_insertable == 1 ]]; then
            if [[ -n $_aime_literal[raw] && $_aime_listing != listed ]]; then
                _aime_completion_hide
                return 0
            fi
            _aime_waiting=''
            if [[ $KEYMAP == zle-aime-menu ]]; then _aime_menu=1; else _aime_completion_hide; fi
        elif [[ $_aime_waiting == ACCEPT && $_aime_menu == 1 && $_aime_insertable == 1 ]]; then
            local prefix=$'APPLY\t'"$rev"$'\t'"$_aime_request_cursor"$'\t'"$_aime_request_cursor"$'\t'
            local suffix remainder=$_aime_word_tail escaped=$_aime_literal[escaped] before_escape='' REPLY
            local -i is_path=0 directory=0 skip=${#_aime_word_tail}
            [[ -z $_aime_literal[raw] || $frame == $'PICK\t'* ]] || return 0
            if [[ $frame == $'ARG\t'"$rev"$'\t'[1-9]([0-9]|) ]]; then
                suffix=${_aime_argument_suffixes[${frame##*$'\t'}]}
                [[ -n $suffix ]] || return 0
            elif [[ $_aime_listing == listed && $frame != "$prefix"* ]]; then
                [[ $frame == $'PICK\t'"$rev"$'\t'[1-9]([0-9]|) ]] || return 0
                suffix=${_aime_path_suffixes[${frame##*$'\t'}]}
                [[ -n $suffix ]] || return 0
                is_path=1
                [[ $suffix == */ ]] && directory=1
                if [[ -n $_aime_literal[component_end] ]]; then
                    skip=$_aime_literal[component_end]
                    remainder=$_aime_literal[tail]
                elif [[ -n $_aime_literal[raw] ]]; then
                    remainder=$_aime_literal[tail]
                fi
            else
                [[ $_aime_request_cursor -gt 0 && $frame == "$prefix"* ]] || return 0
                suffix=${frame#"$prefix"}
                unsetopt multibyte
                (( ${#suffix} <= 256 )) || return 0
                setopt multibyte
                [[ $suffix == [[:alnum:]._/:=+,-]##(|' ') ]] || return 0
                if [[ $_aime_listing == listed ]]; then
                    [[ $_aime_request_cursor -gt 0 && $suffix == -* && ( $_aime_segment == *' ' || $_aime_segment != *' '* ) ]] || return 0
                fi
            fi
            # Check the right side again even for an APPLY reply. Only insert
            # the gap, then move past the existing characters without rewriting them.
            local separator=''
            if [[ -n $remainder ]]; then
                if [[ $suffix == */ && $remainder != */ || $is_path == 0 && $suffix == *= && $remainder != *= ]]; then
                    separator=${suffix[-1]}
                fi
                [[ $suffix == ?*"$remainder$separator" ]] || return 0
                suffix=${suffix%"$remainder$separator"}
            fi
            if (( is_path )); then
                if [[ -n $escaped ]]; then
                    [[ $suffix == *"$escaped"* && $suffix != "$escaped" ]] || return 0
                    _aime_quote_path_gap "${suffix%%"$escaped"*}"
                    before_escape=$REPLY
                    suffix=${suffix#*"$escaped"}
                fi
                _aime_quote_path_gap "$suffix"
                suffix=$REPLY
                # Continue a directory inside the closing quote. For a file
                # advance over the original quote as well as the literal tail.
                if (( directory && _aime_literal[closing] )); then (( --skip )); fi
            fi
            # Clear the old ghost text and its highlight before appending.
            if [[ -n $POSTDISPLAY && -n ${widgets[autosuggest-clear]-} ]]; then
                zle autosuggest-clear
                _aime_completion_same || return 0
            fi
            [[ $_aime_listing == names || $_aime_segment == *' '* ]] || LBUFFER+=' '
            if [[ -n $escaped ]]; then
                # Step around the original escape pair without rewriting it.
                if [[ -n $before_escape ]]; then
                    (( --CURSOR ))
                    LBUFFER+=$before_escape
                    (( ++CURSOR ))
                fi
                (( ++CURSOR ))
            fi
            LBUFFER+=$suffix
            (( skip > ${#escaped} )) && (( CURSOR += skip - ${#escaped} ))
            [[ -n $separator ]] && LBUFFER+=$separator
            if (( directory )); then
                _aime_word_tail=${_aime_word_tail:$skip}
                _aime_completion_changed
                zle -R
                return 0
            fi
            _aime_buffer=$BUFFER _aime_cursor=$CURSOR
            _aime_completion_hide
            zle -R
        fi
        return 0
    }

    _aime_completion_read() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) || return 0
        [[ $1 == "$_aime_completion_fd" ]] || return 0
        local chunk frame
        unsetopt multibyte
        if ! sysread -i "$1" -s 2048 -t 0 chunk 2>/dev/null; then
            _aime_completion_finish
            return 0
        fi
        _aime_rx+=$chunk
        while [[ $_aime_rx == *$'\n'* ]]; do
            frame=${_aime_rx%%$'\n'*}
            _aime_rx=${_aime_rx#*$'\n'}
            (( ${#frame} < 2048 )) && _aime_completion_reply "$frame"
        done
        (( ${#_aime_rx} < 2048 )) || _aime_completion_finish
        return 0
    }

    _aime_completion_start() {
        emulate -L zsh
        (( ZSH_SUBSHELL == 0 )) || return 0
        _aime_completion_finish
        [[ $CONTEXT == start ]] || return 0
        _aime_retry_after=0
        _aime_completion_connect
        (( _aime_completion_fd >= 0 )) && _aime_completion_changed
        return 0
    }

    _aime_completion_connect() {
        emulate -L zsh
        local dir=${_aime_socket:h} sock=$_aime_socket REPLY
        unsetopt multibyte
        (( ${#sock} <= 103 )) || return 0
        [[ -O $dir && ! -L $dir && -S $sock && -O $sock && ! -L $sock ]] || return 0
        (( _aime_retry_after = EPOCHREALTIME + 0.5 ))
        zsocket "$sock" 2>/dev/null || return 0
        sysopen -rw -o cloexec,nonblock -u _aime_completion_fd "/dev/fd/$REPLY" 2>/dev/null
        exec {REPLY}>&-
        (( _aime_completion_fd >= 0 )) || return 0
        _aime_revision=0 _aime_mode=UNKNOWN
        zle -F -w $_aime_completion_fd zle-aime-read || _aime_completion_finish
        return 0
    }

    # Keep hook and fd widgets out of zsh-autosuggestions' editor wrappers.
    zle -C zle-aime-arguments .complete-word _aime_dynamic_collect
    zle -C zle-aime-collect .complete-word _aime_completion_collect
    local action
    for action in key read start changed finish; do
        zle -N "zle-aime-$action" "_aime_completion_$action"
    done
    # Both hook helpers retain the position of an already registered name.
    add-zle-hook-widget line-init zle-aime-start
    add-zle-hook-widget line-pre-redraw zle-aime-changed
    add-zle-hook-widget line-finish zle-aime-finish
    autoload -Uz add-zsh-hook
    add-zsh-hook preexec _aime_completion_finish
    add-zsh-hook zshexit _aime_completion_finish
    typeset -g _aime_completion_revision=$revision
}
