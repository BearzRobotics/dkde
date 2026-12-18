# SPDX-License-Identifier: GPL-2.0-or-later
# dkde-term's shell integration for bash, read instead of ~/.bashrc (bash
# --rcfile). It reads the usual startup files first, then:
#  - marks where each prompt and command starts and ends (OSC 133), so
#    Ctrl+Shift+Up/Down jump between prompts;
#  - tells the terminal the current folder (OSC 7), for new tabs and splits;
#  - when a command ran for 10 seconds or more, asks for a desktop
#    notification (OSC 777), which dkde-term shows only if you are looking
#    at another window or tab.
# Turn it off with shell-integration = false in the profile (term.toml).

# A bash built to read the system-wide file itself (Debian's and Ubuntu's are)
# has read it already, --rcfile or not; such a bash holds the file's name.
if [ -f /etc/bash.bashrc ] && ! command grep -qa '/etc/bash\.bashrc' "$BASH" 2>/dev/null; then
    . /etc/bash.bashrc
fi
[ -f "$HOME/.bashrc" ] && . "$HOME/.bashrc"

# Only once, and only in an interactive shell.
if [[ $- == *i* && -z ${__dkde_integrated-} ]]; then
    __dkde_integrated=1

    __dkde_urlencode() {
        local LC_ALL=C s=$1 out= c i
        for ((i = 0; i < ${#s}; i++)); do
            c=${s:i:1}
            case $c in
                [a-zA-Z0-9/._~-]) out+=$c ;;
                *) printf -v c '%%%02X' "'$c"; out+=$c ;;
            esac
        done
        printf '%s' "$out"
    }

    # The number of the last command in the history.
    __dkde_histnum() {
        local line
        line=$(HISTTIMEFORMAT= builtin history 1)
        [[ $line =~ ^\ *([0-9]+) ]] && printf '%s' "${BASH_REMATCH[1]}"
    }

    __dkde_prompt() {
        local status=$?
        if [[ -n ${__dkde_t0-} ]]; then
            printf '\e]133;D;%s\a' "$status"
            local took=$((SECONDS - __dkde_t0))
            if ((took >= 10)); then
                # The history may not have taken the command (a leading space,
                # a repeat): then it is not named, rather than the one before.
                local cmd='A command'
                if [[ $(__dkde_histnum) != "$__dkde_hist" ]]; then
                    cmd=$(HISTTIMEFORMAT= builtin history 1)
                    cmd=${cmd#*[0-9]  }
                fi
                # No control characters: they would end the sequence, or start one.
                printf '\e]777;notify;Command finished;%s (%ss, exit %s)\a' "${cmd//[[:cntrl:]]/ }" "$took" "$status"
            fi
            unset __dkde_t0
        fi
        printf '\e]7;file://%s%s\a' "$HOSTNAME" "$(__dkde_urlencode "$PWD")"
        # Prompt marks around whatever prompt the user's setup made.
        if [[ $PS1 != *'133;A'* ]]; then
            PS1='\[\e]133;A\a\]'"$PS1"'\[\e]133;B\a\]'
        fi
        __dkde_hist=$(__dkde_histnum)
        return $status
    }

    # PS0 is expanded just before a command runs; the arithmetic records the
    # start time in this shell (a command substitution would run elsewhere).
    # bash works out the offset only for a variable that is set.
    __dkde_unused=
    PS0='${__dkde_unused:$((__dkde_t0 = SECONDS)):0}\e]133;C\a'"${PS0-}"
    if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == "declare -a"* ]]; then
        PROMPT_COMMAND=(__dkde_prompt "${PROMPT_COMMAND[@]}")
    else
        PROMPT_COMMAND="__dkde_prompt${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
    fi
fi
