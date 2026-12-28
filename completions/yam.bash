# Bash programmable completion for yam.
# Install by sourcing this file from ~/.bashrc, or install it into the
# bash-completion completions directory; see README.md.
# The completion sources emit fixed words or IDs with no spaces or glob
# characters. Splitting them this way also works in macOS's Bash 3.2.
# shellcheck disable=SC2207

_yam_complete() {
    local cur prev words cword
    _init_completion -n : 2>/dev/null || {
        cur=${COMP_WORDS[COMP_CWORD]}
        prev=${COMP_WORDS[COMP_CWORD-1]}
        words=("${COMP_WORDS[@]}")
        cword=$COMP_CWORD
    }

    local session='' window=''
    local i command action command_mode=0
    command=${words[1]}
    if (( cword == 1 )); then
        COMPREPLY=( $(compgen -W 'attach sessions session config events window pane whoami skills request --help --version' -- "$cur") )
        return
    fi

    if [[ $command == request ]]; then
        if (( cword < 4 )); then
            COMPREPLY=()
            return
        elif (( cword == 4 )); then
            COMPREPLY=( $(compgen -W 'window pane' -- "$cur") )
            return
        fi
        # Strip the durable envelope and reuse ordinary mutation completion.
        words=("${words[0]}" "${words[@]:4}")
        cword=$((cword - 3))
        command=${words[1]}
        prev=${words[cword-1]}
    fi

    # Find selectors already supplied before the cursor. Stop at `--`, where
    # the remaining words are a pane command and belong to the user's shell.
    for ((i = 2; i < cword; i++)); do
        case ${words[i]} in
            --) command_mode=1; break ;;
            --session)
                ((i + 1 < cword)) && session=${words[i+1]}
                ((i++))
                ;;
            --window)
                ((i + 1 < cword)) && window=${words[i+1]}
                ((i++))
                ;;
        esac
    done

    if [[ $command == pane && ${words[2]} == split && $command_mode == 1 ]]; then
        COMPREPLY=()
        return
    fi

    case $command in
        skills)
            if (( cword == 2 )); then
                COMPREPLY=( $(compgen -W 'list show install --help' -- "$cur") )
            elif [[ ${words[2]} == install ]]; then
                if (( cword == 3 )); then
                    COMPREPLY=( $(compgen -W 'pi codex claude' -- "$cur") )
                else
                    COMPREPLY=( $(compgen -W '--project --dry-run' -- "$cur") )
                fi
            fi
            ;;
        whoami)
            if (( cword == 2 )); then
                COMPREPLY=( $(compgen -W '--json --help' -- "$cur") )
            fi
            ;;
        attach)
            if (( cword == 2 )); then _yam_complete_sessions "$cur"; fi
            return
            ;;
        sessions)
            COMPREPLY=( $(compgen -W 'list' -- "$cur") )
            return
            ;;
        session)
            if (( cword == 2 )); then
                COMPREPLY=( $(compgen -W 'create attach restore delete inspect detach' -- "$cur") )
            elif [[ $prev == --session ]]; then
                _yam_complete_sessions "$cur"
            elif [[ $cur == -* ]]; then
                COMPREPLY=( $(compgen -W '--session' -- "$cur") )
            else
                case ${words[2]} in
                    attach|restore|delete) _yam_complete_sessions "$cur" ;;
                esac
            fi
            return
            ;;
        config)
            COMPREPLY=( $(compgen -W 'init list' -- "$cur") )
            return
            ;;
        events)
            if [[ $prev == --since ]]; then
                COMPREPLY=()
            elif [[ $cur == -* ]]; then
                COMPREPLY=( $(compgen -W '--since --follow' -- "$cur") )
            else
                _yam_complete_sessions "$cur"
            fi
            return
            ;;
        window)
            action=${words[2]}
            if (( cword == 2 )); then
                COMPREPLY=( $(compgen -W 'list create run report reports focus rename close' -- "$cur") )
                return
            fi
            if [[ $action == report || $action == reports ]]; then
                if [[ $action == report ]] && (( cword == 3 )); then
                    COMPREPLY=( $(compgen -W 'result blocked' -- "$cur") )
                fi
                return
            fi
            if [[ $action == run ]]; then
                if (( command_mode || cword == 3 )); then return; fi
                case $prev in
                    --session) _yam_complete_sessions "$cur" ;;
                    --from|--cwd) ;;
                    *) COMPREPLY=( $(compgen -W '--cwd --session --from --' -- "$cur") ) ;;
                esac
                return
            fi
            case $prev in
                --session) _yam_complete_sessions "$cur"; return ;;
                --window) _yam_complete_windows "$session" "$cur"; return ;;
            esac
            if [[ $cur == -* ]]; then
                if [[ $action == list || $action == rename || $action == close ]]; then
                    COMPREPLY=( $(compgen -W '--session --window' -- "$cur") )
                else
                    COMPREPLY=( $(compgen -W '--session' -- "$cur") )
                fi
                return
            fi
            case $action in
                focus) _yam_complete_windows "$session" "$cur" ;;
                create|rename) COMPREPLY=() ;;
                list|close) COMPREPLY=() ;;
            esac
            return
            ;;
        pane)
            action=${words[2]}
            if (( cword == 2 )); then
                COMPREPLY=( $(compgen -W 'list split run wait capture reap focus close resize send-keys' -- "$cur") )
                return
            fi
            if [[ $action == wait || $action == capture || $action == reap ]]; then
                if [[ $prev != --timeout-ms && $prev != --lines && $prev != --session ]]; then
                    local option=
                    [[ $action == wait ]] && option=--timeout-ms
                    [[ $action == capture ]] && option=--lines
                    COMPREPLY=( $(compgen -W "--session $option" -- "$cur") )
                fi
                return
            fi
            if [[ $action == run ]]; then
                if (( !command_mode )) && [[ $prev != --beside && $prev != --cwd && $prev != --session ]]; then
                    COMPREPLY=( $(compgen -W '-v -h --cwd --session --beside --' -- "$cur") )
                fi
                return
            fi
            case $prev in
                --session) _yam_complete_sessions "$cur"; return ;;
                --window) _yam_complete_windows "$session" "$cur"; return ;;
                --pane) _yam_complete_panes "$session" "$window" "$cur"; return ;;
                resize) COMPREPLY=( $(compgen -W 'left right up down' -- "$cur") ); return ;;
            esac
            if [[ $cur == -* ]]; then
                COMPREPLY=( $(compgen -W '--session --window --pane --cwd --vertical --horizontal' -- "$cur") )
                return
            fi
            case $action in
                focus|close)
                    if [[ $cur =~ ^[0-9]*$ ]]; then
                        _yam_complete_panes "$session" "$window" "$cur"
                    fi
                    ;;
                split)
                    if (( command_mode )); then COMPREPLY=(); return; fi
                    COMPREPLY=( $(compgen -W '-v -h --vertical --horizontal --cwd --session --window --pane --' -- "$cur") )
                    ;;
                resize)
                    COMPREPLY=( $(compgen -W 'left right up down' -- "$cur") )
                    ;;
                list|send-keys) ;;
            esac
            return
            ;;
        *) return ;;
    esac
}

_yam_complete_sessions() {
    local cur=$1
    local output
    output=$(yam sessions list 2>/dev/null) || return 0
    # The stable ID is the first column in yam's current sessions-list table.
    COMPREPLY=( $(printf '%s\n' "$output" | awk -v prefix="$cur" 'NR > 1 && $1 ~ /^[0-9a-f-]+$/ && index($1, prefix) == 1 { print $1 }') )
}

_yam_complete_windows() {
    local session=$1 cur=$2 output
    local -a args=(window list)
    [[ -n $session ]] && args+=(--session "$session")
    output=$(yam "${args[@]}" 2>/dev/null) || return 0
    COMPREPLY=( $(printf '%s\n' "$output" | awk -F '[=[:space:]]+' '$1 == "window_id" { print $2 }' | while IFS= read -r id; do [[ $id == "$cur"* ]] && printf '%s\n' "$id"; done) )
}

_yam_complete_panes() {
    local session=$1 window=$2 cur=$3 output
    local -a args=(pane list)
    [[ -n $session ]] && args+=(--session "$session")
    [[ -n $window ]] && args+=(--window "$window")
    output=$(yam "${args[@]}" 2>/dev/null) || return 0
    COMPREPLY=( $(printf '%s\n' "$output" | awk -F '[=[:space:]]+' '$1 == "pane_id" { print $2 }' | while IFS= read -r id; do [[ $id == "$cur"* ]] && printf '%s\n' "$id"; done) )
}

complete -F _yam_complete yam
