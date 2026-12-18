# dkde-term's shell integration for zsh. dkde-term points ZDOTDIR here; this
# puts the user's ZDOTDIR back, reads their .zshrc, then:
#  - marks where each prompt and command starts and ends (OSC 133), so
#    Ctrl+Shift+Up/Down jump between prompts;
#  - tells the terminal the current folder (OSC 7);
#  - when a command ran for 10 seconds or more, asks for a desktop
#    notification (OSC 777), shown only if you are looking elsewhere.
# Turn it off with shell-integration = false in the profile (term.toml).

if [[ -n ${DKDE_USER_ZDOTDIR-} ]]; then
    ZDOTDIR=$DKDE_USER_ZDOTDIR
else
    unset ZDOTDIR
fi
unset DKDE_USER_ZDOTDIR
[[ -f ${ZDOTDIR:-$HOME}/.zshrc ]] && source ${ZDOTDIR:-$HOME}/.zshrc
# The completion the system would have set up (see .zshenv).
if [[ -n ${__dkde_compinit-} ]]; then
    if (( ! $+functions[compdef] )); then
        autoload -Uz compinit && compinit
    fi
    unset __dkde_compinit skip_global_compinit
fi

if [[ -o interactive && -z ${__dkde_integrated-} ]]; then
    __dkde_integrated=1
    autoload -Uz add-zsh-hook

    # Every byte but the plain ones as %XX: "#" and "?" would cut the address
    # short, and a control character would end it.
    __dkde_urlencode() {
        emulate -L zsh
        setopt no_multibyte
        local LC_ALL=C s=$1 out= c i
        for (( i = 1; i <= ${#s}; i++ )); do
            c=$s[i]
            case $c in
                ([a-zA-Z0-9/._~-]) out+=$c ;;
                (*) out+=$(printf '%%%02X' $(( #c & 255 ))) ;;
            esac
        done
        print -rn -- $out
    }

    __dkde_preexec() {
        __dkde_t0=$SECONDS
        # No control characters: they would end the sequence, or start one.
        __dkde_cmd=${1//[[:cntrl:]]/ }
        print -n '\e]133;C\a'
    }

    __dkde_precmd() {
        local st=$?
        if [[ -n ${__dkde_t0-} ]]; then
            printf '\e]133;D;%s\a' $st
            local took=$(( SECONDS - __dkde_t0 ))
            (( took >= 10 )) && printf '\e]777;notify;Command finished;%s (%ss, exit %s)\a' "$__dkde_cmd" $took $st
            unset __dkde_t0
        fi
        printf '\e]7;file://%s%s\a' "$HOST" "$(__dkde_urlencode "$PWD")"
        if [[ $PS1 != *'133;A'* ]]; then
            PS1=$'%{\e]133;A\a%}'$PS1$'%{\e]133;B\a%}'
        fi
    }

    add-zsh-hook preexec __dkde_preexec
    add-zsh-hook precmd __dkde_precmd
fi
